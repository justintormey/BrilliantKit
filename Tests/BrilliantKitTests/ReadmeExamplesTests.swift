// The README's code samples, so a change that breaks them fails to build.
// Nothing here runs: it only has to compile. Keep it in step with README.md.
import BrilliantKit
import BrilliantKitGemini
@testable import BrilliantKitGemini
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

private struct TalkView: View {
    let apiKey: String                      // The user's own key, kept in the Keychain.
    @State private var glasses = BrilliantManager()
    @State private var session = VoiceSession()
    @State private var message: String?

    var body: some View {
        Form {
            GlassesStatusSection(glasses: glasses)   // Find, choose and connect a pair.
            Button("Say hello") { run { try await glasses.displayText("Hello") } }
                .disabled(glasses.connectionState != .ready)
            Button(session.isActive ? "End" : "Talk") {
                if session.isActive { Task { await session.end() }; return }
                run {
                    try await session.start(config: VoiceSessionConfig(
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
private func ownTools(apiKey: String, glasses: BrilliantManager, session: VoiceSession) {
    var config = VoiceSessionConfig(apiKey: apiKey, systemInstruction: "…", glasses: glasses)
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
private func emulator(session: VoiceSession) {
    let glasses = BrilliantManager(transport: EmulatorTransport(ports: [18765]))
    glasses.choose(EmulatorTransport.glasses(port: 18765))
    session.gemini.endpoint = URL(string: "ws://127.0.0.1:18770")!   // only with fake_gemini.py
}
#endif

final class ReadmeExamplesTests: XCTestCase {
    func testTheSamplesCompile() {}
}
