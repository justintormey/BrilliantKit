// The README's code samples, so a change that breaks them fails to build.
// Nothing here runs: it only has to compile. Keep it in step with README.md.
//
// It imports only what an app imports, with no @testable and no BrilliantVoiceCore,
// so it also shows the public API alone is enough. Add no other import here.
import BrilliantKit
import BrilliantGemini
import SwiftUI
import XCTest

@MainActor
private func glassesOnly() async throws {
    let glasses = BrilliantManager()
    await glasses.connectAndPrepare()      // Finds, connects and starts the glasses program.
    guard glasses.connectionState == .ready else {
        // Several pairs nearby (state .choosing): show `glasses.nearby` and call `glasses.choose(_:)`.
        print(glasses.problem ?? "Not ready: \(glasses.connectionState)")
        return
    }
    try await glasses.displayText("Hello")
    let jpeg = try await glasses.takePhoto()          // 640 x 480 JPEG on Halo.
    _ = jpeg

    glasses.onAudioData = { pcm in                     // 16-bit little-endian mono PCM,
        // at glasses.microphoneRate samples a second.
        _ = pcm
    }
    try await glasses.setMicrophoneEnabled(true)
    glasses.onButtonSingle = { print("pressed") }
}

@MainActor
private func drawingOnHalo(_ glasses: BrilliantManager, jpeg: Data) async throws {
    try await glasses.draw([
        .clear,
        .circle(center: LensPoint(x: 128, y: 128), radius: 60, color: 0x4DD2FF),
        .text("12:30", at: LensPoint(x: 89, y: 120), font: .bold, size: 16),
    ])
    let picture = try TxSprite.fromImageBytes(jpeg, maxPixels: 128 * 128, compress: true)
    try await glasses.showSprite(picture, at: LensPoint(x: 65, y: 65))

    let pages = TxTextPage(layout: CircularTextLayout(fontSize: 22), text: "A longer note, laid out to fit the round lens.")
    if let page = pages.rasterizeNextPage() { try await glasses.showTextPage(page) }
    try await glasses.setBrightness(50)
}

@MainActor
private func notificationsOnHalo(_ glasses: BrilliantManager) async throws {
    glasses.onNotification = { note in
        guard note.event == .added else { return }
        Task {
            let text = try await glasses.notificationText(note.uid)
            try await glasses.show([LensRow(x: 40, y: 100, text: text.title ?? ""),
                                    LensRow(x: 40, y: 124, text: text.message ?? "")])
            try await glasses.playSound(.blip, volume: 40, duration: .milliseconds(200))
        }
    }
    try await glasses.setNotifications(true)   // iOS asks the user the first time
    let info = try await glasses.systemInfo()  // battery volts, memory free
    _ = info
}

@MainActor
private func firmwareUpdate(_ glasses: BrilliantManager, signedImageURL: URL) async throws {
    let image = try Data(contentsOf: signedImageURL)   // zephyr.signed.bin
    try await glasses.ble.otaFlashFirmware(image, progress: { sent, total in print(sent * 100 / total, "%") }, confirm: false)
    // Halo reboots into the new firmware. Once reconnected and happy with it:
    try await glasses.ble.otaConfirm()
}

@MainActor
private func motionOnHalo(_ glasses: BrilliantManager) async throws {
    let calibration = MagCalibration()   // Halo's default alignment; or MagCalibration.load(from:)
    glasses.onIMU = { reading in
        let heading = calibration.heading(mag: reading.compass, accel: reading.accel)
        print("pitch \(Int(reading.pitch))°, heading \(Heading.degreesToCardinal(heading))")
    }
    try await glasses.startIMU(interval: 0.1, smoothing: 5)
    glasses.onTripleTap = { print("three taps") }
    try await glasses.setCameraControl(.redBalance, 1100)   // Q10: 1024 is 1.0
}

private struct TalkView: View {
    let apiKey: String                      // The user's own key, kept in the Keychain.
    @State private var glasses = BrilliantManager()
    @State private var session = GeminiSession()
    @State private var message: String?

    var body: some View {
        Form {
            GlassesStatusSection(glasses: glasses)   // Find, choose and connect a pair.
            Button("Say hello") { run { try await glasses.displayText("Hello") } }
                .disabled(glasses.connectionState != .ready)
            Button(session.isActive ? "End" : "Talk") {
                if session.isActive { Task { await session.end() }; return }
                run {
                    try await session.start(config: GeminiSessionConfig(
                        apiKey: apiKey, systemInstruction: "Answer in one or two sentences.", glasses: glasses
                    ))
                }
            }
            if let message { Text(message).foregroundStyle(.red) }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            message = nil
            do { try await work() } catch { message = error.localizedDescription }
        }
    }
}

@MainActor
private func ownTools(apiKey: String, glasses: BrilliantManager, session: GeminiSession) {
    var config = GeminiSessionConfig(apiKey: apiKey, systemInstruction: "…", glasses: glasses)
    config.functionDeclarations = [[
        "name": "battery_level",
        "description": "The glasses' battery level, in percent.",
    ]]
    session.onToolCall = { [weak session] calls in
        for call in calls where call.name == "battery_level" {
            Task { try? await session?.gemini.sendToolResponse(
                id: call.id, name: call.name, result: ["percent": glasses.batteryLevel ?? -1]) }
        }
    }
    _ = config
}

#if DEBUG
@MainActor
private func emulator(session: GeminiSession) {
    let glasses = BrilliantManager(transport: EmulatorTransport(ports: [18765]))
    glasses.choose(EmulatorTransport.glasses(port: 18765))
    session.gemini.endpoint = URL(string: "ws://127.0.0.1:18770")!   // only with fake_gemini.py
}
#endif

final class ReadmeExamplesTests: XCTestCase {
    func testTheSamplesCompile() {}

    /// BrilliantVoiceCore is no product and nothing in it is public: an app sees only
    /// BrilliantKit and the service products. (Its sources are read from this Mac;
    /// the simulator can see them.)
    func testTheVoiceCoreHasNothingPublic() throws {
        let core = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BrilliantVoiceCore")
        let files = try FileManager.default.contentsOfDirectory(at: core, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "no sources at \(core.path)")
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let code = line.components(separatedBy: "//")[0]
                XCTAssertFalse(
                    code.range(of: #"\b(public|open)\b"#, options: .regularExpression) != nil,
                    "\(file.lastPathComponent):\(index + 1) is public: \(line)"
                )
            }
        }
    }
}
