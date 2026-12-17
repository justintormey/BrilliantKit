import Network
import XCTest
@testable import BrilliantKit

/// `BrilliantManager`'s motion, tap and camera-control calls with the kit's own
/// program, against the virtual Halo `Tools/halo-emulator/run.sh` starts. Skipped without it.
@MainActor
final class SensorVirtualHaloTests: XCTestCase {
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

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIRTUAL_HALO"] != nil, "run Tools/halo-emulator/run.sh")
        manager = BrilliantManager(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                   transport: EmulatorTransport(ports: [18765]))
        manager.settleTime = .milliseconds(200)
        await manager.connectAndPrepare(timeout: 20)
        XCTAssertEqual(manager.connectionState, .ready, manager.problem ?? "")
    }

    override func tearDown() async throws {
        if manager?.connectionState == .ready { try? await manager.stopIMU() }
        try? await control(["imu_raw": ["compass": [0, 0, 0], "accel": [0, 0, 1000]]])
        manager?.disconnect()
        try await Task.sleep(for: .milliseconds(300))
    }

    /// The head tilt scenario: the IMU tilted 30° forward reads 30° ± 2°.
    func testAForwardTiltReadsAsPitch() async throws {
        // Halo's accelerometer die: host (x, y, z) = (-z, y, x) / 1000 (imu.lua).
        try await control(["imu_raw": ["compass": [10, 20, 30], "accel": [866, 500, 0]]])
        var readings: [IMUData] = []
        manager.onIMU = { readings.append($0) }
        try await manager.startIMU(interval: 0.05, smoothing: 3)
        try await until("three readings") { readings.count >= 3 }
        let last = try XCTUnwrap(readings.last)
        XCTAssertEqual(last.pitch, 30, accuracy: 2)
        XCTAssertEqual(last.roll, 0, accuracy: 2)
        XCTAssertEqual(last.compass, Vector3(10, 30, -20))
        try await manager.stopIMU()
        try await Task.sleep(for: .milliseconds(200))
        let stopped = readings.count
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(readings.count, stopped)
    }

    /// The triple tap scenario: the triple-tap callback runs once and the single-tap one does not.
    func testTapsGoToTheirOwnCallbacks() async throws {
        var taps: [String] = []
        manager.onTap = { taps.append("single") }
        manager.onDoubleTap = { taps.append("double") }
        manager.onTripleTap = { taps.append("triple") }
        try await control(["tap": "triple"])
        try await until("a triple tap") { !taps.isEmpty }
        try await control(["tap": "double"])
        try await control(["tap": "single"])
        try await until("three gestures") { taps.count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(taps, ["triple", "double", "single"])
    }

    func testPictureControlsAndStats() async throws {
        XCTAssertTrue(manager.capabilities.contains(.pictureControls))
        try await manager.setCameraControl(.redBalance, 1200)
        let stats = try await manager.cameraStats()
        XCTAssertEqual(stats.average, CameraStats.RGB(r: 0, g: 0, b: 0))   // the emulator computes none
    }

    func testExposureControlIsRefusedWhereTheFirmwareHasNone() async throws {
        XCTAssertFalse(manager.capabilities.contains(.exposureControl))
        do {
            try await manager.setManualExposure(TxManualExpSettings())
            XCTFail("Halo's firmware has no exposure control")
        } catch BrilliantError.notSupported {}
        do {
            _ = try await manager.autoExposureStep()
            XCTFail("Halo's firmware has no exposure control")
        } catch BrilliantError.notSupported {}
    }
}
