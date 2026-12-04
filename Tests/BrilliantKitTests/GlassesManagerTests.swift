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

    func write(_ data: Data, acknowledged: Bool) async throws {
        guard linked else { throw BrilliantError.notConnected }
        XCTAssertLessThanOrEqual(data.count, maxWriteLength)
        written.append(data)
        guard data[0] >= 0x20 else { return }
        let command = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(command.contains("\n"))
        if command.contains("require(") {
            if sendsReady { reply([0x01, 0x0a, 1] + Array("0.8.33".utf8)) }
        } else if answersCommands {
            let mismatch = command.contains("print(s==") && !(storedStamp.map(command.contains) ?? false)
            reply(Array((mismatch ? "1\n" : "0\n").utf8))
        }
    }

    func reply(_ bytes: [UInt8]) { onEvent?(.received(Data(bytes))) }
    func count(of type: UInt8) -> Int { written.filter { $0.count > 1 && $0[0] == 1 && $0[1] == type }.count }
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

        let good = await photo([start, end, [1, 8, 0, 0, 0, 6]])
        XCTAssertEqual(try good.get(), Data([0xFF, 0xD8, 1, 2, 0xFF, 0xD9]))
        for bad in [[start, [1, 8, 0, 0, 0, 6]], [start, end, [1, 8, 0, 0, 0, 9]], [[1, 0x0e, 1, 65]], []] {
            let result = await photo(bad)
            XCTAssertThrowsError(try result.get(), "\(bad)")
        }
        let again = await photo([start, end, [1, 8, 0, 0, 0, 6]])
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
        for code: UInt8 in [1, 2, 4, 5, 9] { fake.reply([1, 9, code]) }
        XCTAssertEqual(events, ["single", "double", "tap"])
        await until { self.fake.count(of: 0x22) == 2 }
    }

    func testCrashedProgramIsRestartedButNotForEver() async {
        fake.inRange = [a]
        let manager = manager()
        await manager.connectAndPrepare()
        for _ in 0..<3 {
            fake.reply([1, 0x0e, 3] + Array("boom".utf8))
            XCTAssertNotEqual(manager.connectionState, .ready)
            await until { manager.connectionState == .ready }
        }
        fake.reply([1, 0x0e, 3] + Array("boom".utf8))
        try? await Task.sleep(for: .seconds(1))
        XCTAssertEqual(manager.connectionState, .connected)
    }

    func testPacketsSplitAndRejoin() throws {
        let payload = Data((0..<1000).map { UInt8($0 % 251) })
        let packets = try BrilliantManager.packets(.textDisplay, payload, maxWrite: 182)
        XCTAssertTrue(packets.allSatisfy { $0.count <= 182 && $0.starts(with: [1, 0x0b]) })
        XCTAssertEqual(Array(packets[0][2..<4]), [3, 0xE8])
        XCTAssertEqual(packets[0].dropFirst(4) + packets.dropFirst().flatMap { $0.dropFirst(2) }, payload)
        XCTAssertEqual(try BrilliantManager.packets(.buttonSeen, Data(), maxWrite: 182), [Data([1, 0x22, 0, 0])])
    }
}
