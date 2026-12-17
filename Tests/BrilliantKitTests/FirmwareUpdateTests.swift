import CryptoKit
import XCTest
@testable import BrilliantKit

/// Halo plus an MCUmgr image manager: two slots, test boot, confirm and reset,
/// enough to run `otaFlashFirmware` end to end.
@MainActor
final class FakeSMPHalo: GlassesTransport {
    var onEvent: ((GlassesTransportEvent) -> Void)?
    let pair = DiscoveredGlasses(id: UUID(), name: "Halo 0A")
    var linked = false
    var hasSMP = true
    var smpOpen = false
    var onSMP: ((Data) -> Void)?
    var requests: [Data] = []
    /// Slot 0 runs; slot 1 receives.
    var running = Data(repeating: 1, count: 32)
    var uploaded = Data()
    var pendingSlot1: (hash: Data, permanent: Bool)?
    var confirmedRunning = true
    var resets = 0
    /// An SMP error code for the next upload write.
    var failUploadWith: Int?
    /// Notifications are split in pieces this big, as a small MTU would.
    var notifySize = 20

    func startDiscovery() { onEvent?(.discovered(pair)) }
    func stopDiscovery() {}
    func connect(to id: UUID) {
        linked = true
        onEvent?(.linked(.halo))
    }
    func disconnect() { linked = false }
    var maxWriteLength: Int { linked ? 182 : 0 }
    func write(_ data: Data, acknowledged: Bool) async throws {}
    func writeSpeaker(_ data: Data) async throws {}

    func openSMP(onData: @escaping (Data) -> Void) async throws {
        guard hasSMP else { throw BrilliantError.notSupported }
        smpOpen = true
        onSMP = onData
    }
    func closeSMP() {
        smpOpen = false
        onSMP = nil
    }

    var slot1Hash: Data { Data(SHA256.hash(data: uploaded)) }

    func writeSMP(_ packet: Data) async throws {
        XCTAssertTrue(smpOpen)
        requests.append(packet)
        let b = [UInt8](packet)
        let group = UInt16(b[4]) << 8 | UInt16(b[5]), seq = b[6], id = b[7]
        let request = try CBOR.decode(packet.dropFirst(8))
        var reply: CBOR = [:]
        switch (group, id, b[0]) {
        case (SMP.groupImage, SMP.idImageState, SMP.Op.read.rawValue):
            var images: [CBOR] = [["slot": 0, "active": true, "confirmed": .bool(confirmedRunning), "hash": .bytes(running)]]
            if let slot1 = pendingSlot1 ?? (uploaded.isEmpty ? nil : (slot1Hash, false)) {
                images.append(["slot": 1, "active": false, "pending": .bool(pendingSlot1 != nil), "hash": .bytes(slot1.hash)])
            }
            reply = ["images": .array(images)]
        case (SMP.groupImage, SMP.idImageUpload, _):
            if let rc = failUploadWith {
                reply = ["rc": CBOR(rc)]
                break
            }
            let off = request["off"]?.int ?? -1
            if off == 0 { uploaded = Data() }
            XCTAssertEqual(off, uploaded.count)
            uploaded.append(request["data"]?.data ?? Data())
            reply = ["rc": 0, "off": CBOR(uploaded.count)]
        case (SMP.groupImage, SMP.idImageState, SMP.Op.write.rawValue):
            if let hash = request["hash"]?.data {
                pendingSlot1 = (hash, request["confirm"]?.boolValue == true)
            } else if request["confirm"]?.boolValue == true {
                confirmedRunning = true
            }
            reply = ["images": []]
        case (SMP.groupOS, SMP.idOSReset, _):
            resets += 1
            reply = [:]
        default:
            reply = ["rc": 8]
        }
        let op: UInt8 = b[0] == SMP.Op.read.rawValue ? 1 : 3
        let response = SMP.packet(op: SMP.Op(rawValue: op)!, group: group, id: id, sequence: seq, body: reply.encoded())
        Task { @MainActor in
            for start in stride(from: 0, to: response.count, by: notifySize) {
                onSMP?(response.subdata(in: start ..< min(start + notifySize, response.count)))
            }
        }
    }

    /// MCUboot at the next boot: a pending image runs, and stays only if it was confirmed.
    func reboot() {
        guard let slot1 = pendingSlot1 else { return }
        running = slot1.hash
        confirmedRunning = slot1.permanent
        pendingSlot1 = nil
    }
}

/// A Nordic Secure DFU bootloader: objects of at most `maxSize`, CRC over all bytes so far.
@MainActor
final class FakeDFUBootloader: FrameDFUChannel {
    let maxSize: Int
    var received: [UInt8: Data] = [1: Data(), 2: Data()]
    var current: UInt8 = 1
    var objectStart = 0
    var executed: [UInt8: Int] = [1: 0, 2: 0]
    var controls: [Data] = []
    var corruptNextPacket = false
    var packetSize: Int { 64 }

    init(maxSize: Int) { self.maxSize = maxSize }

    func control(_ data: Data) async throws -> Data {
        controls.append(data)
        let b = [UInt8](data)
        switch b[0] {
        case 0x06:
            current = b[1]
            return Data([0x60, 0x06, 0x01]) + FrameDFU.le32(maxSize) + FrameDFU.le32(received[current]!.count)
                + FrameDFU.le32(Int(CRC32.checksum(received[current]!)))
        case 0x01:
            let size = FrameDFU.readLE32(data, 2)
            XCTAssertLessThanOrEqual(size, maxSize)
            objectStart = received[current]!.count
            return Data([0x60, 0x01, 0x01])
        case 0x03:
            let all = received[current]!
            return Data([0x60, 0x03, 0x01]) + FrameDFU.le32(all.count) + FrameDFU.le32(Int(CRC32.checksum(all)))
        case 0x04:
            executed[current, default: 0] += 1
            return Data([0x60, 0x04, 0x01])
        default:
            return Data([0x60, b[0], 0x02])
        }
    }

    func packet(_ data: Data) async throws {
        XCTAssertLessThanOrEqual(data.count, packetSize)
        var data = data
        if corruptNextPacket {
            corruptNextPacket = false
            data[data.startIndex] ^= 0xFF
        }
        received[current]!.append(data)
    }
}

@MainActor
final class FirmwareUpdateTests: XCTestCase {
    struct Fixture: Decodable {
        struct Item: Decodable { let encoded: String }
        struct Flash: Decodable { let image: String; let packets: [String] }
        let cbor: [Item]
        let decoded: [Item]
        let flash: Flash
    }

    static func fixture() throws -> (Fixture, Any) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sdk_smp.json")
        let data = try Data(contentsOf: url)
        return (try JSONDecoder().decode(Fixture.self, from: data), try JSONSerialization.jsonObject(with: data))
    }

    /// The fixture's JSON form of a CBOR value: {"bytes": hex}, {"map": [[k, v]]}, lists, numbers, text, bools.
    static func cbor(_ json: Any) -> CBOR {
        switch json {
        case is NSNull: return .null
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): return .bool(n.boolValue)
        case let n as NSNumber: return CBOR(n.intValue)
        case let s as String: return .text(s)
        case let a as [Any]: return .array(a.map(cbor))
        case let d as [String: Any]:
            if let hex = d["bytes"] as? String { return .bytes(Data(hex: hex)) }
            let pairs = (d["map"] as? [[Any]]) ?? []
            return .map(pairs.map { CBOR.Pair(cbor($0[0]), cbor($0[1])) })
        default: return .null
        }
    }

    func testCBOREncodesLikeTheSDK() throws {
        let (fixture, raw) = try Self.fixture()
        let values = ((raw as? [String: Any])?["cbor"] as? [[String: Any]]) ?? []
        XCTAssertEqual(values.count, fixture.cbor.count)
        for (item, json) in zip(fixture.cbor, values) {
            let value = Self.cbor(json["value"]!)
            XCTAssertEqual(value.encoded().hex, item.encoded, "\(value)")
            XCTAssertEqual(try CBOR.decode(Data(hex: item.encoded)), value)
        }
    }

    func testCBORDecodesIndefiniteAndNegativeLikeTheSDK() throws {
        let (fixture, raw) = try Self.fixture()
        let values = ((raw as? [String: Any])?["decoded"] as? [[String: Any]]) ?? []
        for (item, json) in zip(fixture.decoded, values) {
            XCTAssertEqual(try CBOR.decode(Data(hex: item.encoded)), Self.cbor(json["value"]!), item.encoded)
        }
        XCTAssertThrowsError(try CBOR.decode(Data([0x62, 0x61])))   // text cut short
        XCTAssertThrowsError(try CBOR.decode(Data([0xFF])))         // a break alone
    }

    /// Every packet of a flash, byte for byte as the SDK's `ota_flash_firmware` sends them
    /// (with confirm false, against the same answers).
    func testAFlashSendsTheSDKsPackets() async throws {
        let (fixture, _) = try Self.fixture()
        let halo = FakeSMPHalo()
        halo.running = Data(repeating: 1, count: 32)
        let ble = BrilliantBle(transport: halo)
        _ = try await ble.connect()
        // The SDK fixture's device answers slot 1 with 32 bytes of 2.
        halo.pendingSlot1 = (Data(repeating: 2, count: 32), false)
        let image = Data(hex: fixture.flash.image)
        var progress: [Int] = []
        let hash = try await ble.otaFlashFirmware(image, progress: { sent, total in
            XCTAssertEqual(total, 1000)
            progress.append(sent)
        }, confirm: false)
        XCTAssertEqual(hash, Data(repeating: 2, count: 32))
        XCTAssertEqual(progress, [384, 768, 1000])
        XCTAssertEqual(halo.requests.map(\.hex), fixture.flash.packets)
        XCTAssertFalse(halo.smpOpen)
    }

    /// The live test's plan on the simulated bootloader: a test boot reverts without
    /// confirm, a confirmed flash stays.
    func testTestBootRevertsUnlessConfirmed() async throws {
        let halo = FakeSMPHalo()
        let ble = BrilliantBle(transport: halo)
        _ = try await ble.connect()
        let old = halo.running
        let image = Data((0 ..< 5000).map { UInt8($0 & 0xFF) })
        let hash = try await ble.otaFlashFirmware(image, confirm: false)
        XCTAssertEqual(halo.uploaded, image)
        XCTAssertEqual(halo.resets, 1)
        halo.reboot()
        XCTAssertEqual(halo.running, hash)
        XCTAssertFalse(halo.confirmedRunning)
        // Not confirmed: MCUboot goes back on the next boot.
        halo.running = old
        halo.confirmedRunning = true
        let again = try await ble.otaFlashFirmware(image, confirm: false, reboot: false)
        XCTAssertEqual(halo.resets, 1)
        halo.reboot()
        try await ble.otaConfirm()
        XCTAssertEqual(halo.running, again)
        XCTAssertTrue(halo.confirmedRunning)
    }

    func testFailuresSayWhere() async throws {
        let halo = FakeSMPHalo()
        let ble = BrilliantBle(transport: halo)
        _ = try await ble.connect()
        halo.failUploadWith = 6
        do {
            try await ble.otaFlashFirmware(Data(count: 100))
            XCTFail("the upload was refused")
        } catch let error as OTAError {
            XCTAssertEqual(error.message, "Upload failed at offset 0: SMP error rc=6")
        }
        XCTAssertFalse(halo.smpOpen)
        halo.hasSMP = false
        do {
            try await ble.otaConfirm()
            XCTFail("no SMP service")
        } catch let error as OTAError {
            XCTAssertTrue(error.message.hasPrefix("SMP service not found"))
        }
    }

    // MARK: Frame DFU (untested on a real Frame)

    func testCRC32IsZlibs() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
    }

    func testDFUPackets() {
        XCTAssertEqual(FrameDFU.select(1).hex, "0601")
        XCTAssertEqual(FrameDFU.create(2, size: 4096).hex, "0102" + "00100000")
        XCTAssertEqual(FrameDFU.calculateChecksum.hex, "03")
        XCTAssertEqual(FrameDFU.execute.hex, "04")
    }

    func testDFUSendsInitPacketThenImageInObjects() async throws {
        let boot = FakeDFUBootloader(maxSize: 4096)
        let package = FrameDFU.Package(initPacket: Data((0 ..< 141).map { UInt8($0) }),
                                       image: Data((0 ..< 10_000).map { UInt8(($0 * 31) & 0xFF) }))
        var progress: [Double] = []
        try await FrameDFU.update(package, over: boot) { progress.append($0) }
        XCTAssertEqual(boot.received[1], package.initPacket)
        XCTAssertEqual(boot.received[2], package.image)
        XCTAssertEqual(boot.executed[1], 1)
        XCTAssertEqual(boot.executed[2], 3)   // 4096 + 4096 + 1808
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(progress, progress.sorted())
    }

    func testDFUStopsOnACRCMismatch() async throws {
        let boot = FakeDFUBootloader(maxSize: 4096)
        boot.corruptNextPacket = true
        do {
            try await FrameDFU.update(FrameDFU.Package(initPacket: Data(count: 10), image: Data(count: 10)), over: boot)
            XCTFail("a corrupt packet must stop the update")
        } catch FrameDFU.Failure.crcMismatch {}
    }

    /// A DFU package as Brilliant ships it: a zip with a deflated .bin and a stored .dat.
    func testDFUPackageReadsItsZip() throws {
        let image = Data((0 ..< 3000).map { UInt8($0 % 7) })
        let dat = Data([1, 2, 3])
        let zip = try Self.makeZip([("frame.bin", image, true), ("frame.dat", dat, false)])
        let package = try FrameDFU.Package(zip: zip)
        XCTAssertEqual(package.image, image)
        XCTAssertEqual(package.initPacket, dat)
        XCTAssertThrowsError(try FrameDFU.Package(zip: Data("not a zip".utf8)))
    }

    /// Writes a small zip; `deflate` uses Apple's raw DEFLATE.
    static func makeZip(_ files: [(String, Data, Bool)]) throws -> Data {
        func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]) }
        var out = Data(), directory = Data()
        for (name, content, deflate) in files {
            let stored = deflate ? try (content as NSData).compressed(using: .zlib) as Data : content
            let crc = FrameDFU.le32(Int(CRC32.checksum(content)))
            let offset = out.count
            // Built piece by piece: one long + chain is too slow for some compilers to type-check.
            var common = le16(20)
            for part in [le16(0), le16(deflate ? 8 : 0), le16(0), le16(0), crc, FrameDFU.le32(stored.count),
                         FrameDFU.le32(content.count), le16(name.utf8.count), le16(0)] { common.append(part) }
            for part in [FrameDFU.le32(0x0403_4B50), common, Data(name.utf8), stored] { out.append(part) }
            for part in [FrameDFU.le32(0x0201_4B50), le16(20), common, le16(0), le16(0), le16(0),
                         FrameDFU.le32(0), FrameDFU.le32(offset), Data(name.utf8)] { directory.append(part) }
        }
        let start = out.count
        out += directory
        for part in [FrameDFU.le32(0x0605_4B50), le16(0), le16(0), le16(files.count), le16(files.count),
                     FrameDFU.le32(directory.count), FrameDFU.le32(start), le16(0)] { out.append(part) }
        return out
    }
}
