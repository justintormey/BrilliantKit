import Network
import XCTest
@testable import BrilliantKit

/// iPhone notifications, sound effects, the clock and system readings with the kit's
/// own program, against the virtual Halo `Tools/halo-emulator/run.sh` starts. Skipped without it.
@MainActor
final class SystemVirtualHaloTests: XCTestCase {
    private var manager: BrilliantManager!

    @discardableResult
    private func control(_ command: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: command) + Data("\n".utf8)
        let link = NWConnection(host: "127.0.0.1", port: 19765, using: .tcp)
        link.start(queue: .global())
        defer { link.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            link.send(content: body, completion: .contentProcessed { $0.map(done.resume(throwing:)) ?? done.resume() })
        }
        var reply = Data()
        while reply.last != 0x0A {
            reply += try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, Error>) in
                link.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let data { done.resume(returning: data) } else { done.resume(throwing: error ?? BrilliantError.timeout) }
                }
            }
        }
        return try JSONSerialization.jsonObject(with: reply) as? [String: Any] ?? [:]
    }

    private func until(_ what: String, seconds: Double = 8, _ check: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Never happened: \(what)")
    }

    /// Asks the bridge until `check` passes on its reply, and returns that reply.
    @discardableResult
    private func poll(_ what: String, _ command: [String: Any], seconds: Double = 8,
                      _ check: ([String: Any]) -> Bool) async throws -> [String: Any] {
        let end = Date().addingTimeInterval(seconds)
        var reply: [String: Any] = [:]
        while Date() < end {
            reply = try await control(command)
            if check(reply) { return reply }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Never happened: \(what), last \(reply)")
        return reply
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIRTUAL_HALO"] != nil, "run Tools/halo-emulator/run.sh")
        manager = BrilliantManager(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                   transport: EmulatorTransport(ports: [18765]))
        manager.settleTime = .milliseconds(200)
        await manager.connectAndPrepare(timeout: 20)
        XCTAssertEqual(manager.connectionState, .ready, manager.problem ?? "")
    }

    override func tearDown() async throws {
        if manager?.connectionState == .ready { try? await manager.setNotifications(false) }
        try? await control(["ancs_available": false])
        manager?.disconnect()
        try await Task.sleep(for: .milliseconds(300))
    }

    /// The new-message scenario: a notification on the iPhone reaches the app with its title and message.
    func testANotificationArrivesWithItsText() async throws {
        try await control(["ancs_available": true])
        var available: [Bool] = []
        var seen: [GlassesNotification] = []
        manager.onNotificationsAvailable = { available.append($0) }
        manager.onNotification = { seen.append($0) }
        try await manager.setNotifications(true)
        try await until("available") { available == [true] }

        let uid = try await control(["ancs": ["title": "Ana", "message": "Lunch at 1?", "category": "social",
                                              "app_identifier": "com.apple.MobileSMS",
                                              "positive_action_label": "Reply"]])["uid"] as? Int
        try await until("the notification") { seen.count == 1 }
        let note = try XCTUnwrap(seen.first)
        XCTAssertEqual(Int(note.uid), uid)
        XCTAssertEqual(note.event, .added)
        XCTAssertEqual(note.category, .social)
        XCTAssertTrue(note.hasPositiveAction)
        XCTAssertFalse(note.hasNegativeAction)

        let text = try await manager.notificationText(note.uid)
        XCTAssertEqual(text.title, "Ana")
        XCTAssertEqual(text.message, "Lunch at 1?")
        XCTAssertEqual(text.appIdentifier, "com.apple.MobileSMS")
        XCTAssertEqual(text.positiveActionLabel, "Reply")

        try await control(["ancs_app_name": ["com.apple.MobileSMS", "Messages"]])
        let name = try await manager.appName(for: "com.apple.MobileSMS")
        XCTAssertEqual(name, "Messages")

        try await manager.perform(.positive, on: note.uid)
        let actions = try await control(["ancs_actions": true])["actions"] as? [[Any]]
        XCTAssertEqual(actions?.first?.last as? String, "positive")

        // A notification the phone no longer has gives the phone's reason.
        do {
            _ = try await manager.notificationText(note.uid + 100)
            XCTFail("read a notification that does not exist")
        } catch BrilliantError.luaError(let reason) {
            XCTAssertEqual(reason, "invalid_parameter")
        }
        // And an action that notification does not offer.
        do {
            try await manager.perform(.negative, on: note.uid)
            XCTFail("performed an action the notification does not have")
        } catch BrilliantError.luaError { }
    }

    /// The preset scenario: "pickup" at volume 50 plays, and an open speaker stream comes back.
    func testASoundEffectPlaysAndTheSpeakerStreamComesBack() async throws {
        try await manager.playSound(.pickup, volume: 50, duration: .milliseconds(300), seed: 7)
        let reply = try await poll("the sound", ["sounds": true]) {
            ($0["played"] as? [[Any]] ?? []).contains { $0.first as? String == "pickup" }
        }
        let pickup = try XCTUnwrap((reply["played"] as? [[Any]])?.last)
        XCTAssertEqual(pickup[1] as? Int, 7)
        XCTAssertEqual(pickup[2] as? Int, 50)
        XCTAssertEqual(pickup[3] as? Int, 300)
    }

    /// The clock scenario: the glasses' clock is within a second of the phone's once the program starts.
    func testTheClockIsSetOnConnect() async throws {
        var clock = try await poll("the clock", ["clock": true]) {
            abs(($0["utc"] as? Double ?? 0) - Date().timeIntervalSince1970) < 1
        }
        let minutes = TimeZone.current.secondsFromGMT() / 60
        let zone = String(format: "%@%02d:%02d", minutes < 0 ? "-" : "+", abs(minutes) / 60, abs(minutes) % 60)
        XCTAssertEqual(clock["zone"] as? String, zone)

        try await manager.setClock(to: Date(timeIntervalSince1970: 1_800_000_000.25),
                                   timeZone: TimeZone(secondsFromGMT: 5 * 3600 + 1800)!)
        clock = try await poll("the new clock", ["clock": true]) {
            abs(($0["utc"] as? Double ?? 0) - 1_800_000_000.25) < 1
        }
        XCTAssertEqual(clock["zone"] as? String, "+05:30")
        XCTAssertEqual(manager.connectionState, .ready)
    }

    func testSystemInfoReadsVoltageAndMemory() async throws {
        let info = try await manager.systemInfo()
        XCTAssert((3.0...4.5).contains(info.batteryVoltage), "\(info.batteryVoltage)")
        XCTAssert(info.memoryTotal > info.memoryFree && info.memoryFree > 0)
        XCTAssert(info.memoryLargestBlock > 0 && info.memoryLargestBlock <= info.memoryFree)
        XCTAssert(info.luaMemory > 0)
    }
}
