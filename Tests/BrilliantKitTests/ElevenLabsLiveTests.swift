import Foundation
import Network
import XCTest
@testable import BrilliantKit
@testable import BrilliantElevenLabs

/// A real conversation with ElevenLabs through the virtual Halo: speech goes in
/// through the glasses' microphone, the reply comes out of the glasses' speaker,
/// and a `look` sends the virtual camera's picture. Runs only when
/// `ELEVENLABS_LIVE_KEY` is set (through `TEST_RUNNER_`), with `bridge.py` on 18765
/// and spoken WAV files in `ELEVENLABS_LIVE_DIR`:
/// q1.wav (a question), q2.wav ("what am I looking at"), q3.wav (goodbye), photo.jpg.
/// It costs ElevenLabs minutes, and it makes the kit's agent in that account.
@MainActor
final class ElevenLabsLiveTests: XCTestCase {
    private var key = ""
    private var folder = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["ELEVENLABS_LIVE_KEY"]?.isEmpty == false, "no live key")
        key = environment["ELEVENLABS_LIVE_KEY"] ?? ""
        folder = URL(fileURLWithPath: environment["ELEVENLABS_LIVE_DIR"] ?? "/")
    }

    private func halo(_ command: [String: Any]) async throws -> [String: Any] {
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

    /// Speaks a 16 kHz mono WAV into the glasses' microphone in real time, then a second of quiet.
    private func speak(_ name: String) async throws {
        let wav = try Data(contentsOf: folder.appending(path: name))
        var pcm = [Int16](repeating: 0, count: (wav.count - 44) / 2)
        _ = pcm.withUnsafeMutableBytes { wav.copyBytes(to: $0, from: 44..<wav.count) }
        pcm += [Int16](repeating: 0, count: 16_000)
        let encoder = try LC3Encoder()
        for start in stride(from: 0, to: pcm.count - 1600, by: 1600) {
            let chunk = try stride(from: start, to: start + 1600, by: 160)
                .map { Data(try encoder.encode(Array(pcm[$0..<$0 + 160]))) }.reduce(Data(), +)
            _ = try await halo(["mic": chunk.base64EncodedString()])
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func until(_ what: String, seconds: Double, _ check: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if check() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Never happened: \(what)")
    }

    func testARealConversationThroughTheGlasses() async throws {
        let manager = BrilliantManager(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                       transport: EmulatorTransport(ports: [18765]))
        manager.settleTime = .milliseconds(200)
        // With one pair in range, the first connect already picks it.
        await manager.connectAndPrepare(timeout: 20)
        if manager.connectionState != .ready {
            manager.choose(EmulatorTransport.glasses(port: 18765))
            await manager.connectAndPrepare(timeout: 20)
        }
        XCTAssertEqual(manager.connectionState, .ready, manager.problem ?? "")
        _ = try await halo(["picture": try Data(contentsOf: folder.appending(path: "photo.jpg")).base64EncodedString()])

        let session = ElevenLabsSession()
        var heard: [String] = [], said: [String] = [], log: [String] = []
        var ended: ElevenLabsSessionEnd?
        session.onInputTranscript = { heard.append($0) }
        session.onOutputTranscript = { said.append($0) }
        session.onEvent = { log.append($0) }
        session.onEnd = { ended = $0 }

        let began = ContinuousClock.now
        try await session.start(config: ElevenLabsSessionConfig(
            apiKey: key, systemInstruction: "You are a voice assistant on smart glasses. Answer in one short sentence.",
            glasses: manager))
        print("live: started in \(ContinuousClock.now - began)")
        try await until("the microphone on", seconds: 10) { session.isListening }
        let micDeadline = Date().addingTimeInterval(10)
        while (try await halo(["state": true])["mic"] as? Bool) != true, Date() < micDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        defer { print("live: events \(log.suffix(40))") }

        try await speak("q1.wav")
        let asked = ContinuousClock.now
        try await until("an answer about Paris", seconds: 20) { said.joined().lowercased().contains("paris") }
        print("live: answered in \(ContinuousClock.now - asked)")
        let speaker = try await halo(["speaker": true])
        XCTAssertGreaterThan((speaker["writes"] as? [Int])?.count ?? 0, 0, "no reply sound reached the glasses")
        try await until("the reply finished", seconds: 20) { !session.isSpeaking }

        try await speak("q2.wav")
        try await until("the photo described", seconds: 40) { said.joined().lowercased().contains("banana") }
        try await until("the reply finished", seconds: 20) { !session.isSpeaking }

        try await speak("q3.wav")
        try await until("the agent ending the call", seconds: 30) { ended != nil }
        XCTAssertEqual(ended, .assistant)
        print("live: heard \(heard)")
        print("live: said \(said)")
        XCTAssertFalse(log.joined().contains(key))
        manager.disconnect()
    }
}
