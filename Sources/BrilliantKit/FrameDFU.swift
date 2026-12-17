import Foundation
@preconcurrency import CoreBluetooth

/// Frame firmware updates over Nordic Secure DFU, ported from brilliant_sdk's
/// Flutter `BrilliantDfuDevice`. **Untested on a real Frame**: the packet
/// building and the transfer loop are tested against a simulated bootloader only.
///
/// Frame enters its bootloader with the Lua `frame.update()`; it then advertises
/// the DFU service (0xFE59) instead of its app service.
public enum FrameDFU {
    public static let serviceUUID = CBUUID(string: "FE59")
    public static let controlUUID = CBUUID(string: "8EC90001-F315-4F60-9FB8-838830DAEA50")
    public static let packetUUID = CBUUID(string: "8EC90002-F315-4F60-9FB8-838830DAEA50")

    public enum Failure: Error, Equatable, Sendable {
        case notAPackage(String)
        case badResponse(Data)
        case crcMismatch(offset: Int)
    }

    /// A Nordic DFU package (the `.zip` Brilliant ships): the init packet (`.dat`) and image (`.bin`).
    public struct Package: Sendable {
        public let initPacket: Data
        public let image: Data

        public init(initPacket: Data, image: Data) {
            self.initPacket = initPacket
            self.image = image
        }

        /// Reads the package's zip, stored or deflated.
        public init(zip: Data) throws {
            let files = try Zip.entries(zip)
            guard let dat = files.first(where: { $0.key.hasSuffix(".dat") })?.value,
                  let bin = files.first(where: { $0.key.hasSuffix(".bin") })?.value else {
                throw Failure.notAPackage("no .dat and .bin in the zip")
            }
            self.init(initPacket: dat, image: bin)
        }
    }

    // MARK: Packets

    /// Create an object: 1 command (init packet), 2 data (image).
    static func select(_ type: UInt8) -> Data { Data([0x06, type]) }
    static func create(_ type: UInt8, size: Int) -> Data { Data([0x01, type]) + le32(size) }
    static let calculateChecksum = Data([0x03])
    static let execute = Data([0x04])

    static func le32(_ value: Int) -> Data { Data((0 ..< 4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    static func readLE32(_ data: Data, _ at: Int) -> Int {
        let b = [UInt8](data)
        guard b.count >= at + 4 else { return 0 }
        return b[at ..< at + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    /// Sends the init packet, then the image, as `updateFirmware`; `progress` runs 0 to 1 over the image.
    @MainActor
    public static func update(_ package: Package, over channel: FrameDFUChannel,
                              progress: ((Double) -> Void)? = nil) async throws {
        try await transfer(package.initPacket, type: 1, over: channel, progress: nil)
        try await Task.sleep(for: .milliseconds(500))
        try await transfer(package.image, type: 2, over: channel, progress: progress)
        progress?(1)
    }

    @MainActor
    static func transfer(_ file: Data, type: UInt8, over channel: FrameDFUChannel,
                         progress: ((Double) -> Void)?) async throws {
        let selected = try await channel.control(select(type))
        // [0x60][op][result][max size u32][offset u32][crc u32]
        guard selected.count >= 15, selected[selected.startIndex + 2] == 1 else { throw Failure.badResponse(selected) }
        let maxSize = readLE32(selected, 3)
        var offset = readLE32(selected, 7)
        guard maxSize > 0 else { throw Failure.badResponse(selected) }
        while offset < file.count {
            let size = min(maxSize, file.count - offset)
            let expected = CRC32.checksum(file.prefix(offset + size))
            _ = try await channel.control(create(type, size: size))
            var at = offset
            while at < offset + size {
                progress?(Double(offset) / Double(file.count))
                let end = min(at + channel.packetSize, offset + size)
                try await channel.packet(file.subdata(in: at ..< end))
                at = end
            }
            let checked = try await channel.control(calculateChecksum)
            offset = readLE32(checked, 3)
            guard UInt32(truncatingIfNeeded: readLE32(checked, 7)) == expected else { throw Failure.crcMismatch(offset: offset) }
            // The last execute may drop the link as Frame reboots; that is normal.
            _ = try? await channel.control(execute)
        }
    }
}

/// The DFU bootloader's two characteristics.
@MainActor
public protocol FrameDFUChannel: AnyObject {
    /// Writes to the control point and returns its notification.
    func control(_ data: Data) async throws -> Data
    /// Writes image bytes, without response.
    func packet(_ data: Data) async throws
    /// Bytes per `packet` write.
    var packetSize: Int { get }
}

/// CRC-32 (IEEE, as zlib), which the DFU bootloader reports.
enum CRC32 {
    static let table: [UInt32] = (0 ..< 256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0 ..< 8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum<D: DataProtocol>(_ data: D) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Just enough zip to read a DFU package: the central directory, stored and deflated entries.
enum Zip {
    static func entries(_ zip: Data) throws -> [String: Data] {
        let b = [UInt8](zip)
        func u16(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        // The end-of-central-directory record is in the last 64 KB.
        guard b.count >= 22, let end = stride(from: b.count - 22, through: max(0, b.count - 65_557), by: -1)
            .first(where: { u32($0) == 0x0605_4B50 }) else { throw FrameDFU.Failure.notAPackage("not a zip") }
        var at = u32(end + 16)
        var out: [String: Data] = [:]
        for _ in 0 ..< u16(end + 10) {
            guard at + 46 <= b.count, u32(at) == 0x0201_4B50 else { throw FrameDFU.Failure.notAPackage("bad directory") }
            let method = u16(at + 10), size = u32(at + 20), nameLength = u16(at + 28)
            let extra = u16(at + 30), comment = u16(at + 32), local = u32(at + 42)
            let name = String(decoding: b[at + 46 ..< at + 46 + nameLength], as: UTF8.self)
            let dataStart = local + 30 + u16(local + 26) + u16(local + 28)
            guard dataStart + size <= b.count else { throw FrameDFU.Failure.notAPackage("truncated") }
            let raw = Data(b[dataStart ..< dataStart + size])
            switch method {
            case 0: out[name] = raw
            case 8:
                guard let inflated = try? (raw as NSData).decompressed(using: .zlib) as Data else {
                    throw FrameDFU.Failure.notAPackage("cannot inflate \(name)")
                }
                out[name] = inflated
            default: throw FrameDFU.Failure.notAPackage("compression method \(method)")
            }
            at += 46 + nameLength + extra + comment
        }
        return out
    }
}

/// Frame's DFU bootloader over CoreBluetooth. **Untested on a real Frame.**
///
/// After `frame.update()` (for example `BrilliantBle.sendLua("frame.update()")`),
/// Frame restarts into its bootloader. `connect()` finds it by the DFU service,
/// then `FrameDFU.update(_:over:progress:)` sends the package.
@MainActor
public final class BluetoothDFUChannel: NSObject, FrameDFUChannel {
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var controlPoint: CBCharacteristic?
    private var packetPoint: CBCharacteristic?
    private var connectWaiter: CheckedContinuation<Void, Error>?
    private var controlWaiter: CheckedContinuation<Data, Error>?

    public var packetSize: Int {
        guard let peripheral else { return 20 }
        return max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
    }

    /// Scans for a bootloader advertising the DFU service and connects to the first one.
    public static func connect(timeout: Duration = .seconds(20)) async throws -> BluetoothDFUChannel {
        let channel = BluetoothDFUChannel()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            channel.connectWaiter = continuation
            channel.central = CBCentralManager(delegate: channel, queue: .main)
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                channel.finishConnect(.failure(BrilliantError.timeout))
            }
        }
        return channel
    }

    public func disconnect() {
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        finishControl(.failure(BrilliantError.notConnected))
    }

    public func control(_ data: Data) async throws -> Data {
        guard let peripheral, let controlPoint else { throw BrilliantError.notConnected }
        guard controlWaiter == nil else { throw BrilliantError.busy }
        return try await withCheckedThrowingContinuation { continuation in
            controlWaiter = continuation
            peripheral.writeValue(data, for: controlPoint, type: .withResponse)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                finishControl(.failure(BrilliantError.timeout))
            }
        }
    }

    public func packet(_ data: Data) async throws {
        guard let peripheral, let packetPoint else { throw BrilliantError.notConnected }
        for _ in 0 ..< 400 where !peripheral.canSendWriteWithoutResponse {
            try await Task.sleep(for: .milliseconds(5))
        }
        peripheral.writeValue(data, for: packetPoint, type: .withoutResponse)
    }

    private func finishConnect(_ result: Result<Void, Error>) {
        let waiting = connectWaiter
        connectWaiter = nil
        waiting?.resume(with: result)
        if case .failure = result { central?.stopScan() }
    }

    private func finishControl(_ result: Result<Data, Error>) {
        let waiting = controlWaiter
        controlWaiter = nil
        waiting?.resume(with: result)
    }
}

extension BluetoothDFUChannel: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: [FrameDFU.serviceUUID])
        } else if central.state != .unknown, central.state != .resetting {
            finishConnect(.failure(BrilliantError.bluetoothUnavailable))
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover found: CBPeripheral,
                               advertisementData: [String: Any], rssi: NSNumber) {
        guard peripheral == nil else { return }
        central.stopScan()
        peripheral = found
        found.delegate = self
        central.connect(found)
    }

    public func centralManager(_ central: CBCentralManager, didConnect connected: CBPeripheral) {
        connected.discoverServices([FrameDFU.serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect failed: CBPeripheral, error: Error?) {
        finishConnect(.failure(error ?? BrilliantError.notConnected))
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral gone: CBPeripheral, error: Error?) {
        controlPoint = nil
        packetPoint = nil
        finishConnect(.failure(BrilliantError.notConnected))
        finishControl(.failure(BrilliantError.notConnected))
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == FrameDFU.serviceUUID }) else {
            return finishConnect(.failure(error ?? BrilliantError.notSupported))
        }
        peripheral.discoverCharacteristics([FrameDFU.controlUUID, FrameDFU.packetUUID], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == FrameDFU.controlUUID { controlPoint = characteristic }
            if characteristic.uuid == FrameDFU.packetUUID { packetPoint = characteristic }
        }
        guard let controlPoint, packetPoint != nil else {
            return finishConnect(.failure(error ?? BrilliantError.notSupported))
        }
        peripheral.setNotifyValue(true, for: controlPoint)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard characteristic.uuid == FrameDFU.controlUUID else { return }
        finishConnect(error.map { .failure($0) } ?? .success(()))
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == FrameDFU.controlUUID, let value = characteristic.value else { return }
        finishControl(error.map { .failure($0) } ?? .success(value))
    }
}
