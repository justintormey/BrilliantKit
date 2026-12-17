import Foundation
@preconcurrency import CoreBluetooth

/// CoreBluetooth link to Frame or Halo.
@MainActor
final class BluetoothTransport: NSObject, GlassesTransport {
    var onEvent: ((GlassesTransportEvent) -> Void)?
    var onLog: ((String) -> Void)?

    /// Set when the app has the bluetooth-central background mode, so iOS can
    /// relaunch it for the glasses. iOS raises an exception without that mode.
    private let restoreIdentifier: String?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var speaker: CBCharacteristic?
    private var linked = false

    // Halo's MCUmgr SMP channel, opened for firmware updates.
    private var smp: CBCharacteristic?
    private var smpWaiter: CheckedContinuation<Void, Error>?
    private var onSMPData: ((Data) -> Void)?

    // What to do once Bluetooth is on.
    private var wantsDiscovery = false
    private var wantedID: UUID?

    private var writeInFlight: CheckedContinuation<Void, Error>?
    var onSpeakerRoom: (() -> Void)?
    private var pairingAttempts = 0
    private let maxPairingAttempts = 5

    init(restoreIdentifier: String?) {
        self.restoreIdentifier = restoreIdentifier
        super.init()
    }

    private func log(_ message: String) { onLog?(message) }

    private func activate() {
        guard central == nil else {
            resume()
            return
        }
        var options: [String: Any] = [:]
        if let restoreIdentifier {
            options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier
        }
        central = CBCentralManager(delegate: self, queue: .main, options: options)
    }

    /// Carries out whatever was asked for, if Bluetooth is ready for it.
    private func resume() {
        guard let central, central.state == .poweredOn else {
            if let central { report(central.state) }
            return
        }
        if let id = wantedID {
            if let held = peripheral, held.identifier == id, held.state == .connected {
                // Restored by iOS, or asked twice.
                if !linked { held.discoverServices([BrilliantUUIDs.service]) }
                return
            }
            guard let known = central.retrievePeripherals(withIdentifiers: [id]).first else {
                wantedID = nil
                onEvent?(.unknownGlasses(id))
                return
            }
            peripheral = known
            known.delegate = self
            central.connect(known)
        } else if wantsDiscovery {
            // iOS may already hold a bonded Halo for notifications. It stops
            // advertising then, so a scan alone never finds it.
            for held in central.retrieveConnectedPeripherals(withServices: [BrilliantUUIDs.service]) {
                announce(held, advertisedName: nil)
            }
            central.scanForPeripherals(withServices: [BrilliantUUIDs.service])
        }
    }

    private func announce(_ found: CBPeripheral, advertisedName: String?) {
        let name = advertisedName ?? found.name ?? "Brilliant glasses"
        onEvent?(.discovered(DiscoveredGlasses(id: found.identifier, name: name)))
    }

    private func report(_ state: CBManagerState) {
        switch state {
        case .poweredOff: onEvent?(.unavailable("Bluetooth is off. Turn it on to use the glasses."))
        case .unauthorized: onEvent?(.unavailable("Bluetooth is not allowed for this app. Turn it on in Settings > Privacy & Security > Bluetooth."))
        case .unsupported: onEvent?(.unavailable("This device has no Bluetooth."))
        default: break
        }
    }

    func startDiscovery() {
        wantsDiscovery = true
        wantedID = nil
        activate()
    }

    func stopDiscovery() {
        wantsDiscovery = false
        if central?.state == .poweredOn { central?.stopScan() }
    }

    func connect(to id: UUID) {
        stopDiscovery()
        pairingAttempts = 0
        wantedID = id
        activate()
    }

    func disconnect() {
        stopDiscovery()
        wantedID = nil
        let old = peripheral
        dropLink()
        if let old, central?.state == .poweredOn { central?.cancelPeripheralConnection(old) }
    }

    private func dropLink() {
        linked = false
        peripheral = nil
        tx = nil
        rx = nil
        speaker = nil
        smp = nil
        onSMPData = nil
        finishSMP(.failure(BrilliantError.notConnected))
        finishWrite(.failure(BrilliantError.notConnected))
    }

    // MARK: Writing

    var maxWriteLength: Int {
        guard linked, let peripheral else { return 0 }
        // The with-response maximum is 512 whatever the link allows, and both
        // devices refuse the long writes that would need.
        return min(peripheral.maximumWriteValueLength(for: .withoutResponse), 512)
    }

    func write(_ data: Data, acknowledged: Bool) async throws {
        guard linked, let peripheral, let tx else { throw BrilliantError.notConnected }
        guard data.count <= maxWriteLength else { throw BrilliantError.payloadTooLarge }

        if acknowledged, tx.properties.contains(.write) {
            guard writeInFlight == nil else { throw BrilliantError.busy }
            try await withCheckedThrowingContinuation { continuation in
                writeInFlight = continuation
                peripheral.writeValue(data, for: tx, type: .withResponse)
            }
        } else {
            try await waitForRoom(on: peripheral)
            peripheral.writeValue(data, for: tx, type: .withoutResponse)
        }
    }

    func writeSpeaker(_ data: Data) async throws {
        guard linked, let peripheral else { throw BrilliantError.notConnected }
        guard let speaker else { return }
        try await waitForRoom(on: peripheral)
        peripheral.writeValue(data, for: speaker, type: .withoutResponse)
    }

    var canWriteSpeaker: Bool {
        guard linked, speaker != nil, let peripheral else { return false }
        return peripheral.canSendWriteWithoutResponse
    }

    func writeSpeakerNow(_ data: Data) {
        guard linked, let peripheral, let speaker else { return }
        peripheral.writeValue(data, for: speaker, type: .withoutResponse)
    }

    // MARK: SMP

    func openSMP(onData: @escaping (Data) -> Void) async throws {
        guard linked, let peripheral else { throw BrilliantError.notConnected }
        guard smpWaiter == nil else { throw BrilliantError.busy }
        onSMPData = onData
        if let smp, smp.isNotifying { return }
        try await withCheckedThrowingContinuation { continuation in
            smpWaiter = continuation
            peripheral.discoverServices([BrilliantUUIDs.service, CBUUID(string: SMP.serviceUUID)])
            Task {
                try? await Task.sleep(for: .seconds(5))
                finishSMP(.failure(BrilliantError.timeout))
            }
        }
    }

    func writeSMP(_ data: Data) async throws {
        guard linked, let peripheral, let smp else { throw BrilliantError.notConnected }
        try await waitForRoom(on: peripheral)
        peripheral.writeValue(data, for: smp, type: .withoutResponse)
    }

    func closeSMP() {
        onSMPData = nil
        if let smp, let peripheral, linked { peripheral.setNotifyValue(false, for: smp) }
    }

    private func finishSMP(_ result: Result<Void, Error>) {
        let waiting = smpWaiter
        smpWaiter = nil
        waiting?.resume(with: result)
    }

    private func waitForRoom(on peripheral: CBPeripheral) async throws {
        for _ in 0..<400 {
            if peripheral.canSendWriteWithoutResponse { return }
            try await Task.sleep(for: .milliseconds(5))
            guard linked else { throw BrilliantError.notConnected }
        }
        throw BrilliantError.timeout
    }

    private func finishWrite(_ result: Result<Void, Error>) {
        let waiting = writeInFlight
        writeInFlight = nil
        waiting?.resume(with: result)
    }

    private func linkIfReady() {
        guard !linked, tx != nil, rx?.isNotifying == true else { return }
        linked = true
        pairingAttempts = 0
        onEvent?(.linked(speaker == nil ? .frame : .halo))
    }

    /// Why a link failed, in words the user can act on.
    static func explain(_ error: Error?) -> String? {
        guard let error = error as NSError? else { return nil }
        if error.domain == CBErrorDomain,
           [CBError.Code.peerRemovedPairingInformation.rawValue, CBError.Code.encryptionTimedOut.rawValue].contains(error.code) {
            return BrilliantManager.pairingHelp
        }
        return error.localizedDescription
    }
}

extension BluetoothTransport: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            resume()
        } else {
            // iOS drops every link and forgets pending connections here.
            let wasLinked = peripheral != nil
            dropLink()
            if wasLinked { onEvent?(.unlinked(nil)) }
            report(central.state)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let held = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first else { return }
        log("iOS restored \(held.name ?? "the glasses")")
        peripheral = held
        held.delegate = self
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover found: CBPeripheral,
        advertisementData: [String: Any], rssi: NSNumber
    ) {
        announce(found, advertisedName: advertisementData[CBAdvertisementDataLocalNameKey] as? String)
    }

    func centralManager(_ central: CBCentralManager, didConnect connected: CBPeripheral) {
        guard connected.identifier == wantedID else {
            central.cancelPeripheralConnection(connected)
            return
        }
        peripheral = connected
        connected.discoverServices([BrilliantUUIDs.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect failed: CBPeripheral, error: Error?) {
        guard failed.identifier == peripheral?.identifier else { return }
        dropLink()
        onEvent?(.unlinked(Self.explain(error)))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral gone: CBPeripheral, error: Error?) {
        guard gone.identifier == peripheral?.identifier else { return }
        dropLink()
        onEvent?(.unlinked(Self.explain(error)))
    }
}

extension BluetoothTransport: @preconcurrency CBPeripheralDelegate {
    private func giveUp(_ peripheral: CBPeripheral, _ reason: String) {
        log(reason)
        dropLink()
        central?.cancelPeripheralConnection(peripheral)
        onEvent?(.unlinked(reason))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if smpWaiter != nil {
            // Asked for by openSMP, on a link that is already up.
            guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: SMP.serviceUUID) }) else {
                return finishSMP(.failure(BrilliantError.notSupported))
            }
            return peripheral.discoverCharacteristics([CBUUID(string: SMP.characteristicUUID)], for: service)
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == BrilliantUUIDs.service }) else {
            giveUp(peripheral, Self.explain(error) ?? "The glasses did not offer their app service.")
            return
        }
        peripheral.discoverCharacteristics(
            [BrilliantUUIDs.txCharacteristic, BrilliantUUIDs.rxCharacteristic, BrilliantUUIDs.audioTxCharacteristic],
            for: service
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if service.uuid == CBUUID(string: SMP.serviceUUID) {
            guard let found = service.characteristics?.first(where: { $0.uuid == CBUUID(string: SMP.characteristicUUID) }) else {
                return finishSMP(.failure(BrilliantError.notSupported))
            }
            smp = found
            peripheral.setNotifyValue(true, for: found)
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case BrilliantUUIDs.txCharacteristic: tx = characteristic
            case BrilliantUUIDs.rxCharacteristic: rx = characteristic
            case BrilliantUUIDs.audioTxCharacteristic: speaker = characteristic
            default: break
            }
        }
        guard tx != nil, let rx else {
            giveUp(peripheral, Self.explain(error) ?? "The glasses did not offer their app channel.")
            return
        }
        // Subscribing needs encryption, which is what makes iOS ask to pair.
        peripheral.setNotifyValue(true, for: rx)
        linkIfReady()
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        if characteristic.uuid == CBUUID(string: SMP.characteristicUUID) {
            if characteristic.isNotifying || error != nil { finishSMP(error.map { .failure($0) } ?? .success(())) }
            return
        }
        guard characteristic.uuid == BrilliantUUIDs.rxCharacteristic else { return }
        guard let error = error as NSError? else {
            linkIfReady()
            return
        }
        let needsPairing = error.domain == CBATTErrorDomain
            && [CBATTError.Code.insufficientEncryption.rawValue, CBATTError.Code.insufficientAuthentication.rawValue]
                .contains(error.code)
        pairingAttempts += 1
        guard needsPairing, pairingAttempts <= maxPairingAttempts else {
            giveUp(peripheral, needsPairing ? BrilliantManager.pairingHelp : error.localizedDescription)
            return
        }
        log("Waiting for pairing (\(pairingAttempts))")
        Task {
            try? await Task.sleep(for: .seconds(1))
            if self.peripheral === peripheral, !linked { peripheral.setNotifyValue(true, for: characteristic) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        if characteristic.uuid == CBUUID(string: SMP.characteristicUUID) {
            onSMPData?(data)
            return
        }
        onEvent?(.received(data))
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        onSpeakerRoom?()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        finishWrite(error.map { .failure(Self.writeError($0)) } ?? .success(()))
    }

    /// ATT 0x11, Insufficient Resources: the glasses' queue is full for now, so the write can be tried again.
    nonisolated static func writeError(_ error: Error) -> Error {
        let error = error as NSError
        if error.domain == CBATTErrorDomain, error.code == CBATTError.Code.insufficientResources.rawValue {
            return BrilliantError.glassesQueueFull
        }
        return error
    }
}
