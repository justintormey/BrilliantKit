// The README's ElevenLabs samples, so a change that breaks them fails to build.
// Nothing here runs: it only has to compile. Keep it in step with README.md.
//
// It imports only what an ElevenLabs app imports: no BrilliantGemini, no
// @testable and no BrilliantVoiceCore, so it shows an app with only BrilliantKit and
// BrilliantElevenLabs has everything it needs. Add no other import here.
import BrilliantKit
import BrilliantElevenLabs
import SwiftUI
import XCTest

private struct ElevenLabsTalkView: View {
    let apiKey: String                      // The user's own ElevenLabs key, kept in the Keychain.
    @State private var glasses = BrilliantManager()
    @State private var session = ElevenLabsSession()
    @State private var message: String?

    var body: some View {
        Form {
            GlassesStatusSection(glasses: glasses)
            Button(session.isActive ? "End" : "Talk") {
                if session.isActive { Task { await session.end() }; return }
                Task {
                    message = nil
                    do {
                        // First use makes a private "BrilliantKit" agent in the user's account.
                        try await session.start(config: ElevenLabsSessionConfig(
                            apiKey: apiKey, systemInstruction: "Answer in one or two sentences.", glasses: glasses
                        ))
                    } catch {
                        message = error.localizedDescription   // Never contains the key.
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.red) }
        }
    }
}

@MainActor
private func elevenLabsTools(apiKey: String, glasses: BrilliantManager, session: ElevenLabsSession) {
    var config = ElevenLabsSessionConfig(apiKey: apiKey, voiceID: nil, systemInstruction: "…", glasses: glasses)
    config.tools = [ElevenLabsTool(
        name: "battery_level",
        description: "The glasses' battery level, in percent."
    )]
    session.onToolCall = { [weak session] call in
        guard call.name == "battery_level" else { return }
        Task { try? await session?.answerTool(id: call.id, result: "\(glasses.batteryLevel ?? -1) percent") }
    }
    session.onInputTranscript = { print("User:", $0) }
    session.onOutputTranscript = { print("Agent:", $0) }
    session.onEnd = { reason in print("Ended:", reason) }
    _ = config
}

@MainActor
private func elevenLabsOwnAgent(apiKey: String) -> ElevenLabsSessionConfig {
    // The app's own agent: the kit creates nothing in the account.
    ElevenLabsSessionConfig(apiKey: apiKey, agentID: "agent_…", systemInstruction: "")
}

#if DEBUG
@MainActor
private func elevenLabsEmulator() -> ElevenLabsSessionConfig {
    let glasses = BrilliantManager(transport: EmulatorTransport(ports: [18765]))
    glasses.choose(EmulatorTransport.glasses(port: 18765))
    // Only with fake_elevenlabs.py.
    return ElevenLabsSessionConfig(apiKey: "test", systemInstruction: "test", glasses: glasses,
                                   apiBase: URL(string: "http://127.0.0.1:18780")!)
}
#endif

final class ReadmeElevenLabsExamplesTests: XCTestCase {
    func testTheElevenLabsSamplesCompileWithoutGemini() {}

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The ElevenLabs product has no Gemini in it: its target depends only on the
    /// glasses and the core, and none of its sources imports or names Gemini code.
    /// (Read from this Mac; the simulator can see the sources.)
    func testTheElevenLabsProductHasNoGemini() throws {
        let package = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(package.range(of: #"name: "BrilliantElevenLabs",\s*dependencies: \[([^\]]*)\]"#,
                                                 options: .regularExpression).map { String(package[$0]) })
        XCTAssertFalse(target.contains("Gemini"), target)
        XCTAssertTrue(target.contains("\"BrilliantKit\"") && target.contains("\"BrilliantVoiceCore\""), target)

        let folder = root.appendingPathComponent("Sources/BrilliantElevenLabs")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertNil(code.range(of: #"import\s+BrilliantGemini|GeminiSession|GeminiRealtimeClient"#, options: .regularExpression),
                         file.lastPathComponent)
        }
    }

    /// Every public declaration in the ElevenLabs product has a doc comment.
    func testEveryPublicDeclarationIsDocumented() throws {
        let folder = root.appendingPathComponent("Sources/BrilliantElevenLabs")
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.trimmingCharacters(in: .whitespaces).hasPrefix("public ") {
                var above = index - 1
                while above >= 0, lines[above].trimmingCharacters(in: .whitespaces).hasPrefix("@") { above -= 1 }
                XCTAssertTrue(above >= 0 && lines[above].trimmingCharacters(in: .whitespaces).hasPrefix("///"),
                              "\(file.lastPathComponent):\(index + 1) has no doc comment: \(line)")
            }
        }
    }
}
