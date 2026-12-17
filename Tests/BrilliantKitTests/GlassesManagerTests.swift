import XCTest
@testable import BrilliantKit

/// Plays the glasses. Answers the command line the way Halo does.
@MainActor
final class FakeTransport: GlassesTransport {
    var onEvent: ((GlassesTransportEvent) -> Void)?
    var inRange: [DiscoveredGlasses] = []
    var connected: [UUID] = []
    var written: [Data] = []
    var sendsReady = true
    var answersCommands = true
    var links = true
    var storedStamp: String?
    var linked = false
    var ready: [UInt8] = [0x01, 0x90, kitProtocolVersion, 0x00] + Array("0.8.33".utf8)
    /// data.lua's answer to each message packet: 0 taken, 1 failed, nil none.
    var ackStatus: UInt8? = 0
    /// Errors for the next writes, in order; nil lets that write through.
    /// A failed write is still recorded in `written`.
    var writeErrors: [Error?] = []
    /// Called with every command write, before it is answered.
    var onWrite: ((Data) -> Void)?

    func startDiscovery() { inRange.forEach { onEvent?(.discovered($0)) } }
    func stopDiscovery() {}
    func connect(to id: UUID) {
        connected.append(id)
        guard links, inRange.contains(where: { $0.id == id }) else { return }
        linked = true
        onEvent?(.linked(.halo))
    }
    func disconnect() { linked = false }
    func drop() {
        linked = false
        onEvent?(.unlinked(nil))
    }
    var maxWriteLength: Int { 182 }
    func writeSpeaker(_ data: Data) async throws {}
    var speakerWritten: [Data] = []
    var speakerRoom = true
    var canWriteSpeaker: Bool { linked && speakerRoom }
    var onSpeakerRoom: (() -> Void)?
    func writeSpeakerNow(_ data: Data) {
        XCTAssertTrue(canWriteSpeaker)
        XCTAssertLessThanOrEqual(data.count, maxWriteLength)
        speakerWritten.append(data)
    }

    func write(_ data: Data, acknowledged: Bool) async throws {
        guard linked else { throw BrilliantError.notConnected }
        XCTAssertLessThanOrEqual(data.count, maxWriteLength)
        written.append(data)
        onWrite?(data)
        if !writeErrors.isEmpty, let error = writeErrors.removeFirst() { throw error }
        if data[0] == 1, let ackStatus { reply([1, 1, 0, ackStatus]) }   // data.lua's acknowledgement
        guard data[0] >= 0x20 else { return }
        let command = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(command.contains("\n"))
        if command.hasPrefix("require(") {
            if sendsReady { reply(ready) }
        } else if answersCommands {
            if command.hasSuffix("print(1)") { return reply(Array("1\n".utf8)) }
            if command.hasSuffix("print(nil)") { return reply(Array("nil\n".utf8)) }
            let mismatch = command.contains("print(s==") && !(storedStamp.map(command.contains) ?? false)
            reply(Array((mismatch ? "1\n" : "0\n").utf8))
        }
    }

    func reply(_ bytes: [UInt8]) { onEvent?(.received(Data(bytes))) }
    func count(of type: UInt8) -> Int { written.filter { $0.count > 1 && $0[0] == 1 && $0[1] == type }.count }
    /// Writes that are part of a message (0x01 first), oldest first.
    var messages: [Data] { written.filter { $0.first == 1 } }
    func payloads(of type: UInt8) -> [[UInt8]] {
        written.filter { $0.count > 3 && $0[0] == 1 && $0[1] == type }.map { Array($0.dropFirst(4)) }
    }
}

@MainActor
final class GlassesManagerTests: XCTestCase {
    private let a = DiscoveredGlasses(id: UUID(), name: "Halo 1A")
    private let b = DiscoveredGlasses(id: UUID(), name: "Halo 2B")
    private var fake: FakeTransport!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        fake = FakeTransport()
        defaults = UserDefaults(suiteName: UUID().uuidString)
    }

    private func manager() -> BrilliantManager {
        let manager = BrilliantManager(defaults: defaults, transport: fake)
        manager.settleTime = .milliseconds(100)
        manager.readyTimeout = .milliseconds(300)
        manager.photoTimeout = .milliseconds(300)
        return manager
    }

    private func until(_ check: () -> Bool, _ what: String = "timed out", file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !check() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(check(), what, file: file, line: line)
    }

    func testTwoPairsWaitForAChoiceThenOnlyThatOneIsUsed() async {
        fake.inRange = [a, b]
        let first = manager()
        await first.connectAndPrepare()
        XCTAssertEqual(first.connectionState, .choosing)
        XCTAssertEqual(first.nearby, [a, b])
        XCTAssertEqual(fake.connected, [])

        first.choose(b)
        await first.connectAndPrepare()
        XCTAssertEqual(first.connectionState, .ready)
        XCTAssertEqual(first.firmwareVersion, "0.8.33")

        for _ in 0..<3 {
            first.disconnect()
            await first.connectAndPrepare()
            XCTAssertEqual(first.connectionState, .ready)
        }
        first.disconnect()
        let relaunched = manager()
        await relaunched.connectAndPrepare()
        XCTAssertEqual(relaunched.connectionState, .ready)
        XCTAssertEqual(Set(fake.connected), [b.id])
    }

    func testChosenPairAwayNeverConnectsTheOther() async {
        fake.inRange = [a, b]
        let manager = manager()
        manager.choose(b)
        await manager.connectAndPrepare()
        fake.inRange = [a]
        fake.drop()
        await manager.connectAndPrepare(timeout: 0.8)
        XCTAssertEqual(manager.connectionState, .reconnecting)
        XCTAssertEqual(Set(fake.connected), [b.id])
        fake.inRange = [a, b]
        fake.connect(to: b.id)   // it comes back into range
        await until { manager.connectionState == .ready }
    }

    func testReadyNeedsTheProgramToSaySo() async {
        fake.inRange = [a]
        fake.sendsReady = false
        let manager = manager()
        await manager.connectAndPrepare(timeout: 4)
        XCTAssertEqual(manager.connectionState, .connected)
        XCTAssertNotNil(manager.problem)
        fake.sendsReady = true
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.connectionState, .ready)
        XCTAssertNil(manager.problem)
    }

    func testUnchangedProgramIsNotUploadedAgain() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        let uploads = { self.fake.written.filter { String(decoding: $0, as: UTF8.self).contains("f:write(") }.count }
        XCTAssertGreaterThan(uploads(), 10)

        let check = fake.written.map { String(decoding: $0, as: UTF8.self) }.first { $0.contains("print(s==") }!
        fake.storedStamp = String(check.split(separator: "'")[5])
        fake.written = []
        fake.drop()
        await until { manager.connectionState == .ready }
        XCTAssertEqual(uploads(), 0)
    }

    func testPhotoFailures() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()

        func photo(_ packets: [[UInt8]]) async -> Result<Data, Error> {
            let before = fake.count(of: 0x0d)
            async let result: Result<Data, Error> = {
                do { return .success(try await manager.takePhoto()) } catch { return .failure(error) }
            }()
            await until { self.fake.count(of: 0x0d) > before }
            packets.forEach(fake.reply)
            return await result
        }
        let start: [UInt8] = [1, 7, 0xFF, 0xD8, 1], end: [UInt8] = [1, 7, 2, 0xFF, 0xD9]

        // camera.lua's end is empty: [0x08].
        let good = await photo([start, end, [1, 8]])
        XCTAssertEqual(try good.get(), Data([0xFF, 0xD8, 1, 2, 0xFF, 0xD9]))
        for bad in [[start, [1, 8]], [[1, 7, 2, 0xFF, 0xD9], [1, 8]], [[1, 0x91, 1, 65]], []] {
            let result = await photo(bad)
            XCTAssertThrowsError(try result.get(), "\(bad)")
        }
        let again = await photo([start, end, [1, 8]])
        XCTAssertNoThrow(try again.get())
    }

    func testEachPressReachesTheAppOnceAndIsAnswered() async {
        fake.inRange = [a]
        let manager = manager()
        var events: [String] = []
        manager.onButtonSingle = { events.append("single") }
        manager.onButtonDouble = { events.append("double") }
        manager.onTap = { events.append("tap") }
        await manager.connectAndPrepare()
        // RxClick's [0x0B][1 single, 2 double]; tap.lua's [0x09][1 single, 2 double]; a click type that is not one.
        for message: [UInt8] in [[1, 0x0B, 1], [1, 0x0B, 2], [1, 0x09, 1], [1, 0x09, 2], [1, 0x0B, 9]] { fake.reply(message) }
        XCTAssertEqual(events, ["single", "double", "tap"])
        await until { self.fake.count(of: 0x81) == 2 }
    }

    func testCrashedProgramIsRestartedButNotForEver() async {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        for _ in 0..<3 {
            fake.reply([1, 0x91, 3] + Array("boom".utf8))
            XCTAssertNotEqual(manager.connectionState, .ready)
            await until { manager.connectionState == .ready }
        }
        fake.reply([1, 0x91, 3] + Array("boom".utf8))
        try? await Task.sleep(for: .seconds(1))
        XCTAssertEqual(manager.connectionState, .connected)
    }

    func testPacketsSplitAndRejoinLikeSendMessage() throws {
        let payload = Data((0..<1000).map { UInt8($0 % 251) })
        let packets = try BrilliantBle.messagePackets(0x0b, payload, packetSize: 181)
        XCTAssertTrue(packets.allSatisfy { $0.count <= 181 && $0.first == 0x0b })
        XCTAssertEqual(Array(packets[0][1..<3]), [3, 0xE8])
        XCTAssertEqual(packets[0].dropFirst(3) + packets.dropFirst().flatMap { $0.dropFirst(1) }, payload)
        XCTAssertEqual(try BrilliantBle.messagePackets(0x81, Data(), packetSize: 181), [Data([0x81, 0, 0])])
    }

    func testCapabilitiesComeWithTheProgram() async {
        fake.inRange = [a]
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x3F] + Array("0.8.35".utf8)
        let manager = manager()
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.connectionState, .ready)
        XCTAssertEqual(manager.firmwareVersion, "0.8.35")
        XCTAssertEqual(manager.capabilities, [.speaker, .echoCancelling, .soundWake, .standby, .displayPan, .chargingReport])
        fake.drop()
        XCTAssertEqual(manager.capabilities, [])

        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x02] + Array("0.8.34".utf8)
        await until { manager.connectionState == .ready }
        XCTAssertEqual(manager.capabilities, .echoCancelling)
        XCTAssertEqual(manager.firmwareVersion, "0.8.34")
    }

    func testMicrophoneMessageCarriesTheCodec() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()

        // Defaults: the two-byte PCM message, byte for byte what older apps sent.
        try await manager.setMicrophoneEnabled(true)
        manager.haloMicrophoneRate = 16000
        try await manager.setMicrophoneEnabled(false)
        XCTAssertEqual(manager.microphoneRate, 16000)

        manager.haloMicrophoneRate = 8000
        manager.haloMicrophoneCodec = .lc3
        manager.haloMicrophoneEchoCancelling = true
        XCTAssertEqual(manager.microphoneRate, 16000, "LC3 is always 16 kHz")
        try await manager.setMicrophoneEnabled(true)
        manager.haloMicrophoneQuiet = true
        try await manager.setMicrophoneEnabled(true)
        manager.haloMicrophoneEchoCancelling = false
        manager.haloMicrophoneQuiet = false
        try await manager.setMicrophoneEnabled(true)
        manager.haloMicrophoneCodec = .pcm
        manager.haloMicrophoneQuiet = true
        try await manager.setMicrophoneEnabled(true)

        XCTAssertEqual(fake.payloads(of: 0x83), [
            [1, 8], [0, 16],
            [1, 16, 1, 0b011], [1, 16, 1, 0b111], [1, 16, 1, 0],
            [1, 8, 0, 0b100],
        ])
    }

    func testLC3MicrophonePacketsReachTheAppAsPCM() async throws {
        fake.inRange = [a]
        let manager = manager()
        var heard: [Data] = []
        manager.onAudioData = { heard.append($0) }
        await manager.connectAndPrepare()
        manager.haloMicrophoneCodec = .lc3
        try await manager.setMicrophoneEnabled(true)

        let encoder = try LC3Encoder()
        let frame = Data(try encoder.encode([Int16](repeating: 0, count: 160)))
        fake.reply([1, 0x96, 1, 16])   // LC3 at 16 kHz follows
        fake.reply([1, 0x05] + Array(frame))
        fake.reply([1, 0x05] + Array(frame + frame + frame))
        XCTAssertEqual(heard.map(\.count), [320, 960])
        // The glasses could not send 3 frames: they are concealed ahead of the next.
        fake.reply([1, 0x95, 3])
        fake.reply([1, 0x05] + Array(frame))
        XCTAssertEqual(heard.suffix(2).map(\.count), [3 * 320, 320])

        // The microphone stops; a PCM stream passes straight through.
        fake.reply([1, 0x06])
        fake.reply([1, 0x96, 0, 16])
        fake.reply([1, 0x05, 1, 2, 3, 4])
        XCTAssertEqual(heard.last, Data([1, 2, 3, 4]))
        fake.reply([1, 0x95, 3])   // a gap means nothing in PCM
        XCTAssertEqual(heard.last, Data([1, 2, 3, 4]))
    }

    // MARK: Firmware and a stale program

    func testCurrentFirmwareGivesNoAdvice() async {
        fake.inRange = [a]
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x3F] + Array("0.8.35".utf8)
        let manager = manager()
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.connectionState, .ready)
        XCTAssertEqual(manager.capabilities.rawValue, 0x3F)
        XCTAssertFalse(manager.programIsStale)
        XCTAssertFalse(manager.firmwareNeedsUpdate)
        XCTAssertNil(manager.firmwareAdvice)
    }

    func testOldFirmwareGivesAdvice() async {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.firmwareVersion, "0.8.33")
        XCTAssertTrue(manager.firmwareNeedsUpdate)
        XCTAssertEqual(manager.firmwareAdvice?.contains("0.8.33"), true)
        XCTAssertEqual(manager.firmwareAdvice?.contains("0.8.35"), true)
    }

    func testStaleProgramIsUploadedAgainOnce() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()   // first connect uploads and learns the stamp
        let check = fake.written.map { String(decoding: $0, as: UTF8.self) }.first { $0.contains("print(s==") }!
        fake.storedStamp = String(check.split(separator: "'")[5])

        // The stamp matches, but an older program answers (protocol 1).
        fake.ready = [0x01, 0x0a, 1] + Array("0.8.33".utf8)
        fake.written = []
        fake.drop()
        await until { manager.connectionState == .ready }
        let commands = fake.written.map { String(decoding: $0, as: UTF8.self) }
        let stampRemovals = commands.filter { $0.contains("frame.file.remove, \"\(HaloProgram.stampFilename)\"") }
        let programOpens = commands.filter { $0.contains("f=frame.file.open('halo_app.lua','w')") }
        XCTAssertEqual(commands.filter { $0.hasPrefix("require(") }.count, 2, "started, then started again after one upload")
        XCTAssertEqual(stampRemovals.count, 1, "removed before the upload")
        XCTAssertEqual(programOpens.count, 1, "uploaded once, not for ever")
        XCTAssertTrue(manager.programIsStale)
        XCTAssertEqual(manager.capabilities, [])
    }

    // MARK: Busy glasses

    func testQueueFullIsRetried() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        fake.written = []
        fake.writeErrors = [BrilliantError.glassesQueueFull, BrilliantError.glassesQueueFull]
        let start = ContinuousClock.now
        try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "HI")])
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(450))
        XCTAssertEqual(fake.count(of: 0x80), 3)

        fake.writeErrors = Array(repeating: BrilliantError.glassesQueueFull, count: 4)
        do {
            try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "NO")])
            XCTFail("4 refusals in a row are not retried for ever")
        } catch BrilliantError.glassesQueueFull {}
        XCTAssertEqual(fake.count(of: 0x80), 7)

        fake.writeErrors = [BrilliantError.busy, BrilliantError.busy]
        try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "OK")])
        XCTAssertEqual(fake.count(of: 0x80), 10)

        fake.writeErrors = [BrilliantError.timeout]
        do {
            try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "NO")])
            XCTFail("other errors are not retried")
        } catch BrilliantError.timeout {}
        XCTAssertEqual(fake.count(of: 0x80), 11)
    }

    // MARK: Messages in more than one write

    private func longRows() -> [LensRow] {
        [32, 60, 84, 108, 132, 156, 180].map { LensRow(x: 10, y: $0, color: .white, text: "ROW \($0) " + String(repeating: "x", count: 30)) }
    }

    func testLongLensMessageGoesInTwoWrites() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        fake.written = []
        let rows = longRows()
        let payload = LensLayout.payload(rows)
        XCTAssertGreaterThan(payload.count, 181 - 3)
        XCTAssertLessThanOrEqual(payload.count, 2 * 181 - 4)
        try await manager.show(rows)
        let sent = fake.messages
        XCTAssertEqual(sent.count, 2)
        // send_message's framing: the first packet has the size, the rest only the code.
        XCTAssertEqual(Array(sent[0].prefix(4)), [1, 0x80, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        XCTAssertEqual(Array(sent[1].prefix(2)), [1, 0x80])
        XCTAssertEqual(sent[0].dropFirst(4) + sent[1].dropFirst(2), payload)
    }

    func testConcurrentMessagesNeverInterleave() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        fake.written = []
        let rows = longRows()
        // Three tasks that each start a message before the last one has finished.
        let first = Task { try await manager.show(rows) }
        let second = Task { try await manager.setMicrophoneEnabled(true) }
        let third = Task { try await manager.show(rows.reversed()) }
        try await first.value
        try await second.value
        try await third.value
        XCTAssertEqual(fake.messages.map { $0[1] }, [0x80, 0x80, 0x83, 0x80, 0x80])
    }

    func testHaloKeepsNoMorePacketsUnacknowledgedThanItsQueueHolds() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        fake.ackStatus = nil   // the glasses fall behind
        manager.ble.receiveBufferSize = 3 * (181 + 2)   // room for 3 packets
        fake.written = []
        let sending = Task { try await manager.ble.sendMessage(0x80, Data(count: 10 * 180)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fake.messages.count, 3, "the fourth packet waits for an acknowledgement")
        fake.reply([1, 1, 0, 0])
        await until { self.fake.messages.count == 4 }
        fake.ackStatus = 0
        for _ in 0..<3 { fake.reply([1, 1, 0, 0]) }
        try await sending.value
        try await manager.ble.waitForAcks()
        XCTAssertEqual(fake.messages.count, 11)
    }

    func testFailedPacketIsReportedByTheNextCall() async throws {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        fake.ackStatus = 1   // data.lua could not take it
        fake.reply(Array("Error in data accumulator: boom\n".utf8))
        try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "HI")])
        do {
            try await manager.ble.waitForAcks()
            XCTFail("a failed packet is reported")
        } catch BrilliantError.messageFailed(let printed) {
            XCTAssertEqual(printed, "Error in data accumulator: boom")
        }
    }

    // MARK: Lens

    func testLensThatDidNotWakeIsShownAgainAtMostThreeTimes() async throws {
        fake.inRange = [a]
        let manager = manager()
        manager.lensRetryDelay = .milliseconds(20)
        await manager.connectAndPrepare()
        try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "HI")])
        let screen = fake.messages.last!
        XCTAssertEqual(fake.count(of: 0x80), 1)
        for retry in 1...5 {
            fake.reply([1, 0x91, 5] + Array("lens did not wake".utf8))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fake.count(of: 0x80), 1 + min(retry, 3))
        }
        XCTAssertEqual(fake.messages.last, screen)

        // A new screen starts the count again; a blank lens is never retried.
        try await manager.show([LensRow(x: 100, y: 60, color: .white, text: "AGAIN")])
        fake.reply([1, 0x91, 5])
        await until { self.fake.count(of: 0x80) == 6 }
        try await manager.show([])
        fake.reply([1, 0x91, 5])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.count(of: 0x80), 7)
    }

    // MARK: Speaker

    /// 24 kHz 16-bit PCM, as Gemini sends it.
    private func reply(seconds: Double) -> Data {
        let count = Int(24_000 * seconds)
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let value = Int16(sin(2 * .pi * 440 * Double(i) / 24_000) * 8_000)
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func armed() async throws -> BrilliantManager {
        fake.inRange = [a]
        let manager = manager()
        manager.speaker.armSettle = .milliseconds(20)
        await manager.connectAndPrepare()
        try await manager.speaker.arm(.init())
        return manager
    }

    private let statsReply: [UInt8] = [1, 0x92] + [0, 0, 0x1f, 0x40] + [0, 0, 0, 0] + [0, 0, 0, 200] + [0, 0, 0, 2] + [0, 0, 0, 0]

    func testArmStartsTheSpeakerThenWritesSilence() async throws {
        let manager = try await armed()
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x84, 0x00, 0x04, 0x01, 0x3C, 0x03, 0x32]))
        XCTAssertTrue(manager.speaker.isArmed)
        let silence = Data(Array(repeating: LC3Encoder.silenceFrame, count: 4).joined())
        XCTAssertEqual(fake.speakerWritten, Array(repeating: silence, count: 5))   // 20 frames, 800 B
    }

    func testRepliesAreEncodedAndPaced() async throws {
        let manager = try await armed()
        fake.speakerWritten = []
        manager.speaker.play(reply(seconds: 1))
        XCTAssertTrue(manager.speaker.isSpeaking)
        try await Task.sleep(for: .milliseconds(500))
        // 20 frames of lead-in plus 100 of speech; about 60 played in 500 ms, never far ahead.
        let frames = fake.speakerWritten.reduce(0) { $0 + $1.count } / 40
        XCTAssertTrue(fake.speakerWritten.allSatisfy { $0.count % 40 == 0 && $0.count <= 160 })
        XCTAssertGreaterThan(frames, 40)
        XCTAssertLessThan(frames, 90)
        var drained = false
        manager.speaker.onDrained = { drained = true }
        await until({ drained }, "the reply never finished")
        XCTAssertFalse(manager.speaker.isSpeaking)
    }

    func testFlushWaitsForTheGlassesBeforeTheNextReply() async throws {
        let manager = try await armed()
        manager.speaker.play(reply(seconds: 2))
        await until { self.fake.speakerWritten.count > 10 }
        await manager.speaker.flush()
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x84, 0x00, 0x01, 0x02]))
        XCTAssertFalse(manager.speaker.isSpeaking)
        let before = fake.speakerWritten.count
        manager.speaker.playCue(.listening)   // would go out at once if not held
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fake.speakerWritten.count, before)
        fake.reply(statsReply)
        await until { self.fake.speakerWritten.count > before }

        // No answer: the hold ends by itself after 300 ms.
        await manager.speaker.flush()
        let held = fake.speakerWritten.count
        manager.speaker.playCue(.photo)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fake.speakerWritten.count, held)
        await until { self.fake.speakerWritten.count > held }
    }

    func testDisarmStopsTheSpeaker() async throws {
        let manager = try await armed()
        await manager.speaker.disarm()
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x84, 0x00, 0x01, 0x00]))
        XCTAssertFalse(manager.speaker.isArmed)
        manager.speaker.play(reply(seconds: 0.5))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.speakerWritten.count, 5)   // only arm's silence
    }

    @available(*, deprecated)
    func testRawSpeakerBytesAreRefusedWhileArmed() async throws {
        let manager = try await armed()
        do {
            try await manager.sendSpeakerAudio(Data(count: 320))
            XCTFail("raw bytes went into the LC3 stream")
        } catch BrilliantError.busy {}
        await manager.speaker.disarm()
        try await manager.sendSpeakerAudio(Data(count: 320))
    }

    func testSpeakerStatsAreRead() async throws {
        let manager = try await armed()
        let fake = self.fake!
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            fake.reply(self.statsReply)
        }
        let stats = try await manager.speaker.stats()
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x84, 0x00, 0x01, 0x03]))
        XCTAssertEqual(stats.bleBytes, 8000)
        XCTAssertEqual(stats.bleRejectedBytes, 0)
        XCTAssertEqual(stats.framesDecoded, 200)
        XCTAssertEqual(stats.framesPLC, 2)
        XCTAssertEqual(stats.bytesMisaligned, 0)
    }

    func testSpeakerFailureIsReported() async throws {
        let manager = try await armed()
        var failure: String?
        manager.speaker.onFailed = { failure = $0 }
        manager.speaker.play(reply(seconds: 1))
        fake.reply([1, 0x91, 4] + Array("speaker is busy".utf8))
        await until { failure == "speaker is busy" }
        XCTAssertFalse(manager.speaker.isArmed)
        XCTAssertFalse(manager.speaker.isSpeaking)

        // Failing while arming throws instead.
        manager.speaker.armSettle = .milliseconds(200)
        let fake = self.fake!
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            fake.reply([1, 0x91, 4, 0x6e, 0x6f])
        }
        do {
            try await manager.speaker.arm(.init())
            XCTFail("arm should have failed")
        } catch BrilliantError.speakerFailed(let text) {
            XCTAssertEqual(text, "no")
        }
        XCTAssertFalse(manager.speaker.isArmed)
    }

    func testLinkThatStopsTakingSoundFailsOver() async throws {
        let manager = try await armed()
        var failure: String?
        manager.speaker.onFailed = { failure = $0 }
        fake.speakerRoom = false
        manager.speaker.playCue(.listening)
        await until { failure != nil }   // 60 busy ticks
        XCTAssertFalse(manager.speaker.isArmed)
    }

    func testALinkDropDisarmsWithoutWriting() async throws {
        let manager = try await armed()
        manager.speaker.play(reply(seconds: 1))
        fake.drop()
        XCTAssertFalse(manager.speaker.isArmed)
        XCTAssertFalse(manager.speaker.isSpeaking)
        let count = fake.messages.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.messages.count, count)
    }

    func testALinkDropMidReplyHandsTheRestToThePhone() async throws {
        let manager = try await armed()
        var failure: String?
        manager.speaker.onFailed = { failure = $0 }
        manager.speaker.play(reply(seconds: 3))
        await until { self.fake.speakerWritten.count > 10 }
        fake.drop()
        XCTAssertNotNil(failure, "nobody heard that the reply was cut short")
        let rest = manager.speaker.takeUnplayed()
        // Nearly all of the 3 s (24 kHz, 2 bytes a sample) was still queued.
        XCTAssertGreaterThan(rest.count, 2 * 48_000)
        XCTAssertLessThanOrEqual(rest.count, 3 * 48_000 + 1_000)
        XCTAssertEqual(manager.speaker.takeUnplayed(), Data())

        // Not speaking: a drop says nothing.
        failure = nil
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x00] + Array("0.8.33".utf8)
        await until { manager.connectionState == .ready }
        try await manager.speaker.arm(.init())
        fake.drop()
        XCTAssertNil(failure)
    }

    func testAProgramRestartClosesTheSpeaker() async throws {
        let manager = try await armed()
        fake.reply([1, 0x91, 3] + Array("boom".utf8))
        XCTAssertFalse(manager.speaker.isArmed, "reply audio would go into a stream that is gone")
        await until { manager.connectionState == .ready }
        try await manager.speaker.arm(.init())
        fake.reply(fake.ready)   // a READY with no restart notice
        XCTAssertFalse(manager.speaker.isArmed)
    }

    func testTheFlushHoldWaitsForTheLatestFlushAnswer() async throws {
        let manager = try await armed()
        manager.speaker.flushHoldLimit = .seconds(2)
        manager.speaker.play(reply(seconds: 2))
        await until { self.fake.speakerWritten.count > 10 }
        let flushes = fake.count(of: 0x84)
        manager.speaker.interrupt()
        manager.speaker.interrupt()
        await until { self.fake.count(of: 0x84) == flushes + 2 }
        let before = fake.speakerWritten.count
        manager.speaker.playCue(.listening)
        fake.reply(statsReply)   // the first flush's answer
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fake.speakerWritten.count, before, "sound went out before the second flush was answered")
        fake.reply(statsReply)
        await until { self.fake.speakerWritten.count > before }
    }

    func testArmTakesNoReplyAudioUntilItIsDone() async throws {
        fake.inRange = [a]
        let manager = manager()
        manager.speaker.armSettle = .milliseconds(300)
        await manager.connectAndPrepare()
        let arming = Task { try await manager.speaker.arm(.init()) }
        await until { self.fake.speakerWritten.count == 5 }
        XCTAssertFalse(manager.speaker.isArmed)
        manager.speaker.play(reply(seconds: 1))   // goes to the iPhone instead
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.speakerWritten.count, 5, "reply audio mixed with arm's silence")
        try await arming.value
        XCTAssertTrue(manager.speaker.isArmed)

        // A drop while it settles: it throws rather than reporting the speaker on.
        await manager.speaker.disarm()
        let again = Task { try await manager.speaker.arm(.init()) }
        await until { self.fake.speakerWritten.count == 10 }
        fake.drop()
        do {
            try await again.value
            XCTFail("arm finished though the link dropped")
        } catch BrilliantError.notConnected {}
        XCTAssertFalse(manager.speaker.isArmed)
    }

    func testAPartFrameWaitsForTheEndOfTheReply() async throws {
        let manager = try await armed()
        fake.speakerWritten = []
        // Gemini slower than real time: the queue here runs dry between chunks,
        // and every chunk leaves part of a frame over.
        var samples = 0
        let first = reply(seconds: 0.6), later = reply(seconds: 0.0137)
        manager.speaker.play(first)
        samples += first.count / 2
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(30))
            manager.speaker.play(later)
            samples += later.count / 2
        }
        await until { manager.speaker.carriedSamples == 0 && manager.speaker.queuedFrames == 0 }
        let silence = Data(LC3Encoder.silenceFrame)
        let speech = fake.speakerWritten.flatMap { write in
            stride(from: 0, to: write.count, by: 40).map { write.subdata(in: write.startIndex + $0..<write.startIndex + $0 + 40) }
        }.filter { $0 != silence }.count
        // 16 kHz is two thirds of 24 kHz; one padded frame at the very end.
        let whole = Int((Double(samples) * 2 / 3 / 160).rounded(.up))
        XCTAssertLessThanOrEqual(speech, whole + 1, "part frames were padded mid-reply")
        XCTAssertGreaterThanOrEqual(speech, whole - 2)
    }

    // MARK: Writes while the speaker plays

    /// When the photo request reached the glasses, and whether speech was playing then.
    private func photoTimes(_ manager: BrilliantManager) -> () -> (at: ContinuousClock.Instant, speaking: Bool)? {
        var seen: (at: ContinuousClock.Instant, speaking: Bool)?
        fake.onWrite = { data in
            if data.count > 1, data[0] == 1, data[1] == 0x0d, seen == nil {
                seen = (.now, manager.speaker.isSpeaking)
            }
        }
        return { seen }
    }

    func testModelPhotoWaitsAtMost2_5sForSpeech() async throws {
        let manager = try await armed()
        let seen = photoTimes(manager)
        manager.speaker.play(reply(seconds: 4))   // still speaking 2.5 s from now
        let start = ContinuousClock.now
        Task { _ = try? await manager.takePhoto(waitForSpeechGap: true) }
        await until({ seen() != nil }, "no photo request")
        let waited = try XCTUnwrap(seen()).at - start
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(2480))
        XCTAssertLessThan(waited, .milliseconds(3000))
        XCTAssertEqual(seen()?.speaking, true, "it gave up waiting while speech went on")
    }

    func testModelPhotoGoesJustAfterSpeechStops() async throws {
        let manager = try await armed()
        let seen = photoTimes(manager)
        manager.speaker.play(reply(seconds: 0.5))
        let start = ContinuousClock.now
        var stopped: ContinuousClock.Instant?
        Task { _ = try? await manager.takePhoto(waitForSpeechGap: true) }
        while seen() == nil, ContinuousClock.now - start < .seconds(4) {
            if stopped == nil, !manager.speaker.isSpeaking { stopped = .now }
            try await Task.sleep(for: .milliseconds(2))
        }
        let photo = try XCTUnwrap(seen(), "no photo request")
        let quiet = try XCTUnwrap(stopped)
        XCTAssertFalse(photo.speaking)
        XCTAssertLessThan(photo.at - start, .milliseconds(2000), "it waited the whole 2.5 s")
        XCTAssertLessThan(photo.at - quiet, .milliseconds(80), "the photo should follow the pause")
    }

    func testUserPhotoDoesNotWaitForSpeech() async throws {
        let manager = try await armed()
        let seen = photoTimes(manager)
        manager.speaker.play(reply(seconds: 4))
        let start = ContinuousClock.now
        Task { _ = try? await manager.takePhoto() }
        await until({ seen() != nil }, "no photo request")
        XCTAssertLessThan(try XCTUnwrap(seen()).at - start, .milliseconds(200))
        XCTAssertEqual(seen()?.speaking, true)

        // No speaker stream at all: no wait either.
        await manager.speaker.disarm()
        try await Task.sleep(for: .milliseconds(400))   // the first photo times out
        let again = photoTimes(manager)
        let second = ContinuousClock.now
        Task { _ = try? await manager.takePhoto(waitForSpeechGap: true) }
        await until({ again() != nil }, "no second photo request")
        XCTAssertLessThan(try XCTUnwrap(again()).at - second, .milliseconds(200))
    }

    func testPhotoPlaysItsCueThroughTheSpeaker() async throws {
        let manager = try await armed()
        fake.speakerWritten = []
        Task { _ = try? await manager.takePhoto() }
        await until({ self.fake.count(of: 0x0d) == 1 }, "no photo request")
        await until({ self.fake.speakerWritten.count > 0 }, "the photo cue never went out")
    }

    func testNoPhotoCueBehindAReply() async throws {
        let manager = try await armed()
        manager.speaker.play(reply(seconds: 4))
        try await Task.sleep(for: .milliseconds(300))   // past the opening burst: one frame per tick
        XCTAssertTrue(manager.speaker.isSpeaking)
        // The cue (8 frames) would join the end of the queue and play seconds after the photo.
        let before = manager.speaker.queuedFrames
        Task { _ = try? await manager.takePhoto() }
        await until({ self.fake.count(of: 0x0d) == 1 }, "no photo request")
        XCTAssertLessThanOrEqual(manager.speaker.queuedFrames, before, "a photo cue was queued behind the reply")
    }

    func testLensWaitsForASoundWriteAndOnlyTheLatestScreenIsDrawn() async throws {
        let manager = try await armed()
        manager.speaker.play(reply(seconds: 2))
        await until { self.fake.speakerWritten.count > 10 }
        var soundWritesBeforeLens: [Int] = []
        fake.onWrite = { data in
            if data.count > 1, data[0] == 1, data[1] == 0x80 { soundWritesBeforeLens.append(self.fake.speakerWritten.count) }
        }
        let lens = fake.count(of: 0x80)
        let asked = fake.speakerWritten.count
        let first = Task { try await manager.show(LensLayout.message("FIRST")) }
        let second = Task { try await manager.show(LensLayout.message("SECOND")) }
        try await first.value
        try await second.value
        XCTAssertEqual(fake.count(of: 0x80), lens + 1, "a screen replaced while waiting was drawn anyway")
        XCTAssertEqual(fake.messages.last, try XCTUnwrap(
            try BrilliantBle.messagePackets(0x80, LensLayout.payload(LensLayout.message("SECOND")), packetSize: 181).first
        ).map { Data([1]) + $0 })
        XCTAssertGreaterThan(try XCTUnwrap(soundWritesBeforeLens.first), asked, "the lens did not let a sound write go first")

        // Without sound, every screen goes out, at once.
        await manager.speaker.disarm()
        try await manager.show(LensLayout.message("ONE"))
        try await manager.show(LensLayout.message("TWO"))
        XCTAssertEqual(fake.count(of: 0x80), lens + 3)
    }

    // MARK: Power

    /// Glasses that can sleep, with echo cancelling (caps 0x3F).
    private func sleepy() async -> BrilliantManager {
        fake.inRange = [a]
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x3F] + Array("0.8.35".utf8)
        let manager = manager()
        manager.standbyTimeout = .milliseconds(300)
        manager.wakeTimeout = .milliseconds(150)
        manager.wakeMicrophoneLimit = .milliseconds(200)
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.connectionState, .ready)
        return manager
    }

    private func lc3Frame() throws -> Data {
        Data(try LC3Encoder().encode([Int16](repeating: 0, count: 160)))
    }

    func testBatteryTwoAndThreeBytesAndZeroKeepsTheLast() async {
        let manager = await sleepy()
        var reports: [String] = []
        manager.onBatteryChanged = { reports.append("\($0.map(String.init) ?? "nil") \($1.map(String.init) ?? "nil")") }
        fake.reply([1, 0x0c, 80])   // an older program: no charging byte
        XCTAssertEqual(manager.batteryLevel, 80)
        XCTAssertNil(manager.isCharging)
        XCTAssertNotNil(manager.batteryUpdatedAt)
        fake.reply([1, 0x0c, 0, 1])   // level unknown: the last one stays
        XCTAssertEqual(manager.batteryLevel, 80)
        XCTAssertEqual(manager.isCharging, true)
        fake.reply([1, 0x0c, 55, 0])
        XCTAssertEqual(manager.batteryLevel, 55)
        XCTAssertEqual(manager.isCharging, false)
        XCTAssertEqual(reports, ["80 nil", "80 true", "55 false"])
        fake.drop()
        XCTAssertNil(manager.isCharging)
        XCTAssertNil(manager.batteryLevel)
    }

    func testNoChargingStateFromFirmwareThatCannotTell() async {
        fake.inRange = [a]
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x1F] + Array("0.8.34".utf8)   // no charging report
        let manager = manager()
        await manager.connectAndPrepare()
        fake.reply([1, 0x0c, 55, 0])
        XCTAssertEqual(manager.batteryLevel, 55)
        XCTAssertNil(manager.isCharging)
        fake.reply([1, 0x93, 0])   // standby entered
        XCTAssertNil(manager.isCharging)
    }

    func testNoPolicyMessageUnlessAskedFor() async {
        let manager = await sleepy()
        manager.keepsAwake = true
        manager.keepsAwake = false
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fake.count(of: 0x85), 0, "an app that never set a policy sends none")
    }

    /// The clock is set each time the program starts, and notifications that were on come back on.
    func testClockAndNotificationsAfterEachStart() async throws {
        let manager = await sleepy()
        await until { self.fake.count(of: 0x8C) == 1 }
        let clock = try XCTUnwrap(fake.payloads(of: 0x8C).first)
        XCTAssertEqual(clock.count, 9)
        XCTAssertEqual(clock[0], 1)
        let seconds = Int(clock[1]) << 24 | Int(clock[2]) << 16 | Int(clock[3]) << 8 | Int(clock[4])
        XCTAssertLessThan(abs(Double(seconds) - Date().timeIntervalSince1970), 2)

        try await manager.setNotifications(true)
        await until { self.fake.payloads(of: 0x8A) == [[1]] }
        manager.setsClockOnConnect = false
        fake.drop()
        await until { manager.connectionState == .ready }
        await until { self.fake.payloads(of: 0x8A) == [[1], [1]] }
        XCTAssertEqual(fake.count(of: 0x8C), 1)
        XCTAssertTrue(manager.notificationsEnabled)
    }

    func testPolicyMessages() async {
        let manager = await sleepy()
        manager.standbyPolicy = HaloStandbyPolicy()
        await until { self.fake.count(of: 0x85) == 1 }
        // Sound wake and listen, the wake microphone LC3 with echo cancelling, 30 s.
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x85, 0x00, 0x05, 0x03, 0x10, 0x01, 0x03, 0x1E]))
        manager.keepsAwake = true
        await until { self.fake.count(of: 0x85) == 2 }
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x85, 0x00, 0x05, 0x03, 0x10, 0x01, 0x03, 0x00]))
        manager.keepsAwake = false
        await until { self.fake.count(of: 0x85) == 3 }
        XCTAssertEqual(fake.messages.last?.last, 0x1E)

        // A new program (after a drop) gets the policy again.
        fake.drop()
        await until { manager.connectionState == .ready }
        await until { self.fake.count(of: 0x85) == 4 }
        XCTAssertEqual(fake.payloads(of: 0x85).last, [0x03, 0x10, 0x01, 0x03, 0x1E])

        // Clamped to 5-255 s; no echo cancelling means a PCM wake microphone.
        fake.drop()
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x08] + Array("0.8.35".utf8)
        await until { manager.connectionState == .ready }
        manager.standbyPolicy = HaloStandbyPolicy(idleAfter: .seconds(1), soundWake: false, listenOnWake: true)
        await until { self.fake.payloads(of: 0x85).last == [0x02, 16, 0, 0, 5] }
        manager.standbyPolicy = nil   // off
        await until { self.fake.payloads(of: 0x85).last == [0x00, 16, 0, 0, 0] }
    }

    func testEnterStandbyWaitsForTheGlasses() async throws {
        let manager = await sleepy()
        fake.onWrite = { data in
            if data.count > 4, data[1] == 0x85, data[4] & 4 != 0 { self.fake.reply([1, 0x93, 0]) }
        }
        try await manager.enterStandby()
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x85, 0x00, 0x05, 0x07, 0x10, 0x01, 0x03, 0x00]))
        XCTAssertEqual(manager.powerState, .standby)
        XCTAssertEqual(manager.isCharging, false)
        try await manager.enterStandby()   // already asleep: nothing more
        XCTAssertEqual(fake.count(of: 0x85), 1)
    }

    func testEnterStandbyWithoutAnAnswerStaysAwake() async throws {
        let manager = await sleepy()
        do {
            try await manager.enterStandby(soundWake: false, listenOnWake: false)
            XCTFail("no 0x10 came")
        } catch BrilliantError.timeout {}
        XCTAssertEqual(manager.powerState, .awake)
        XCTAssertEqual(fake.payloads(of: 0x85).last, [0x04, 16, 1, 3, 0])

        manager.keepsAwake = true   // a conversation is running
        do {
            try await manager.enterStandby()
            XCTFail("standby during a conversation")
        } catch BrilliantError.busy {}
    }

    func testUnrequestedStandbyAndHeartbeats() async {
        let manager = await sleepy()
        fake.reply([1, 0x93, 1])   // the glasses' own idle policy
        XCTAssertEqual(manager.powerState, .standby)
        XCTAssertEqual(manager.isCharging, true)
        XCTAssertNil(manager.lastKeepalive)
        fake.reply([1, 0x94, 0])
        XCTAssertNotNil(manager.lastKeepalive)
        XCTAssertEqual(manager.powerState, .standby)
    }

    func testButtonWakeReportsAndRedrawsTheLens() async throws {
        let manager = await sleepy()
        var woke: [HaloWakeSource] = []
        manager.onWake = { woke.append($0) }
        try await manager.show(LensLayout.message("STILL HERE"))
        let lens = fake.count(of: 0x80)
        fake.reply([1, 0x93, 0])
        fake.reply([1, 0x94, 2])
        XCTAssertEqual(woke, [.button])
        XCTAssertEqual(manager.powerState, .awake)
        await until { self.fake.count(of: 0x80) == lens + 1 }   // standby blanked it
        XCTAssertFalse(manager.micStartedByGlasses, "no policy asked to listen on wake")
    }

    func testWriteInStandbyWakesTheGlassesFirst() async throws {
        let manager = await sleepy()
        fake.reply([1, 0x93, 0])
        fake.onWrite = { data in
            if data.count > 1, data[1] == 0x86 { self.fake.reply([1, 0x94, 4]) }
        }
        fake.written = []
        try await manager.show(LensLayout.message("HELLO"))
        XCTAssertEqual(fake.messages.map { $0[1] }, [0x86, 0x80])
        XCTAssertEqual(fake.messages.first, Data([0x01, 0x86, 0x00, 0x00]))
        XCTAssertEqual(manager.powerState, .awake)

        // The waking write lost and no keepalive: the message still goes, a little later.
        fake.reply([1, 0x93, 0])
        fake.onWrite = nil
        fake.written = []
        let asked = ContinuousClock.now
        try await manager.show(LensLayout.message("AGAIN"))
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - asked, .milliseconds(140))
        XCTAssertEqual(fake.messages.map { $0[1] }, [0x86, 0x80])
        XCTAssertEqual(manager.powerState, .awake)
    }

    func testWakeAudioWaitsForTheApp() async throws {
        let manager = await sleepy()
        var heard: [Data] = []
        manager.onAudioData = { heard.append($0) }
        manager.standbyPolicy = HaloStandbyPolicy()
        let frame = try lc3Frame()

        fake.reply([1, 0x93, 0])
        fake.reply([1, 0x94, 1])   // a voice woke them, and they started listening
        fake.reply([1, 0x96, 1, 16])
        XCTAssertTrue(manager.micStartedByGlasses)
        fake.reply([1, 0x05] + Array(frame + frame))
        XCTAssertEqual(heard, [], "nobody asked for the microphone yet")
        XCTAssertEqual(manager.takeWakeAudio().count, 640)
        XCTAssertEqual(manager.takeWakeAudio().count, 0)

        // The app takes over: the running stream is kept, still LC3 (no new MIC_STARTED).
        manager.haloMicrophoneCodec = .lc3
        manager.haloMicrophoneEchoCancelling = true
        try await manager.setMicrophoneEnabled(true)
        XCTAssertFalse(manager.micStartedByGlasses)
        fake.reply([1, 0x95, 2])   // two frames the glasses could not send
        fake.reply([1, 0x05] + Array(frame))
        XCTAssertEqual(heard.map(\.count), [2 * 320, 320])
        let mics = fake.count(of: 0x83)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fake.count(of: 0x83), mics, "the app's microphone is not turned off")
    }

    func testUnclaimedWakeMicrophoneIsTurnedOff() async throws {
        let manager = await sleepy()
        manager.standbyPolicy = HaloStandbyPolicy()
        fake.reply([1, 0x93, 0])
        fake.reply([1, 0x94, 2])
        XCTAssertTrue(manager.micStartedByGlasses)
        fake.reply([1, 0x05] + Array(try lc3Frame()))
        await until { self.fake.payloads(of: 0x83).last?.first == 0 }   // off, after 0.2 s here
        XCTAssertFalse(manager.micStartedByGlasses)
        XCTAssertEqual(manager.takeWakeAudio().count, 0, "the unclaimed sound is dropped")
    }

    func testListenOnWakeFollowsWhatPutTheGlassesToSleep() async throws {
        let manager = await sleepy()
        manager.standbyPolicy = HaloStandbyPolicy(soundWake: true, listenOnWake: false)
        await until { self.fake.count(of: 0x85) == 1 }
        fake.onWrite = { data in
            if data.count > 4, data[1] == 0x85, data[4] & 4 != 0 { self.fake.reply([1, 0x93, 0]) }
        }
        // Asked to listen on wake: the glasses start their microphone when a voice wakes them.
        try await manager.enterStandby(soundWake: true, listenOnWake: true)
        fake.reply([1, 0x94, 1])
        XCTAssertTrue(manager.micStartedByGlasses)
        try await manager.setMicrophoneEnabled(false)
        // The idle policy's own standby does not listen, so its wake starts nothing.
        fake.reply([1, 0x93, 0])
        fake.reply([1, 0x94, 2])
        XCTAssertFalse(manager.micStartedByGlasses, "the policy said not to listen on wake")
    }

    func testHeartbeatWhenTheStandbyMessageWasLost() async throws {
        let manager = await sleepy()
        try await manager.show(LensLayout.message("STILL HERE"))
        let lens = fake.count(of: 0x80)
        fake.reply([1, 0x94, 0])   // asleep, though the 0x10 never came
        XCTAssertEqual(manager.powerState, .standby)
        fake.reply([1, 0x94, 2])
        XCTAssertEqual(manager.powerState, .awake)
        await until { self.fake.count(of: 0x80) == lens + 1 }   // the blanked lens is drawn again
    }

    // MARK: Display pan

    func testPanIsClampedToTheFirmwareRange() {
        var pan = HaloPan(x: -80, y: 51)
        XCTAssertEqual(pan, HaloPan(x: -50, y: 50))
        pan.x = 200
        pan.y = -3
        XCTAssertEqual(pan.x, 50)
        XCTAssertEqual(pan.y, -3)
    }

    func testPanIsSentOnceAfterQuickChangesAndAgainAfterReady() async {
        let manager = await sleepy()
        manager.panDebounce = .milliseconds(150)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fake.count(of: 0x82), 0, "nothing until the app sets a pan")

        manager.displayPan = HaloPan(x: 10, y: -5)
        manager.displayPan = HaloPan(x: -60, y: 70)
        manager.displayPan = HaloPan(x: 3, y: 4)
        await until { self.fake.count(of: 0x82) == 1 }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fake.count(of: 0x82), 1, "three quick changes are one write")
        XCTAssertEqual(fake.messages.last, Data([0x01, 0x82, 0x00, 0x02, 53, 54]))

        manager.displayPan = HaloPan(x: -50, y: 50)
        await until { self.fake.count(of: 0x82) == 2 }
        XCTAssertEqual(fake.payloads(of: 0x82).last, [0, 100])

        // A reconnect's new program gets it again, without waiting.
        manager.panDebounce = .seconds(30)
        fake.drop()
        await until { manager.connectionState == .ready }
        await until { self.fake.count(of: 0x82) == 3 }
        XCTAssertEqual(fake.payloads(of: 0x82).last, [0, 100])

        manager.displayPan = nil   // the glasses keep what they have
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.count(of: 0x82), 3)
    }

    func testPanSetBeforeConnectingIsSentAfterReady() async {
        fake.inRange = [a]
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x3F] + Array("0.8.35".utf8)
        let manager = manager()
        manager.panDebounce = .milliseconds(20)
        manager.displayPan = HaloPan(x: -7, y: 12)
        try? await Task.sleep(for: .milliseconds(60))   // the debounce ends before the link exists
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.connectionState, .ready)
        await until { self.fake.count(of: 0x82) == 1 }
        XCTAssertEqual(fake.payloads(of: 0x82), [[43, 62]])
    }

    func testNoPanWithoutTheCapability() async {
        fake.inRange = [a]
        fake.ready = [0x01, 0x90, kitProtocolVersion, 0x2F] + Array("0.8.33".utf8)   // everything but pan
        let manager = manager()
        manager.panDebounce = .milliseconds(20)
        await manager.connectAndPrepare()
        manager.displayPan = HaloPan(x: 5, y: 5)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fake.count(of: 0x82), 0)
    }
}
