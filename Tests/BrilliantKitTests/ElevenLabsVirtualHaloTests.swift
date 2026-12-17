import Network
import XCTest
@testable import BrilliantKit
@testable import BrilliantElevenLabs

/// Talks to `Tools/halo-emulator/fake_elevenlabs.py` (HTTP and WebSocket on 18780,
/// controls on 19780), started by `run.sh`. Skipped when that is not running.
@MainActor
class ElevenLabsStandInTestCase: XCTestCase {
    static let apiBase = URL(string: "http://127.0.0.1:18780")!
    static let key = "test-key-elevenlabs"

    func control(_ port: UInt16, _ command: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: command) + Data("\n".utf8)
        let link = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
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

    func elevenLabs(_ command: [String: Any]) async throws -> [String: Any] { try await control(19780, command) }

    /// The stand-in's record of every conversation so far.
    func conversations() async throws -> [[String: Any]] {
        try await elevenLabs(["log": true])["conversations"] as? [[String: Any]] ?? []
    }

    func until(
        _ what: String, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line,
        _ check: () async throws -> Bool
    ) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Never happened: \(what)", file: file, line: line)
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIRTUAL_HALO"] != nil, "run Tools/halo-emulator/run.sh")
        _ = try await elevenLabs(["reset": true])
    }
}

/// Agent and tool set-up in the user's account, against the stand-in.
@MainActor
final class ElevenLabsAgentSetupTests: ElevenLabsStandInTestCase {
    private func setup(_ defaults: UserDefaults, retention: Int = 1) -> ElevenLabsAgentSetup {
        ElevenLabsAgentSetup(apiBase: Self.apiBase, defaults: defaults, retentionDays: retention, llm: "gemini-3.5-flash")
    }
    private let weather = ElevenLabsTool(name: "weather", description: "The weather in a city.",
                                         parameters: ["type": "object", "properties": ["city": ["type": "string"]]])

    private func counts() async throws -> (agents: Int, tools: Int) {
        let log = try await elevenLabs(["log": true])
        return ((log["agents"] as? [Any])?.count ?? -1, (log["tools"] as? [Any])?.count ?? -1)
    }

    func testFirstRunCreatesAndTheSecondReuses() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let first = try await setup(defaults).agent(apiKey: Self.key)
        let tools = try await setup(defaults).tools([weather], apiKey: Self.key)
        var made = try await counts()
        XCTAssertEqual(made.agents, 1)
        XCTAssertEqual(made.tools, 1)

        let again = try await setup(defaults).agent(apiKey: Self.key)
        let toolsAgain = try await setup(defaults).tools([weather], apiKey: Self.key)
        XCTAssertEqual(again, first)
        XCTAssertEqual(toolsAgain, tools)
        // A new device (empty cache) finds them by name.
        let elsewhere = UserDefaults(suiteName: UUID().uuidString)!
        let found = try await setup(elsewhere).agent(apiKey: Self.key)
        let foundTools = try await setup(elsewhere).tools([weather], apiKey: Self.key)
        XCTAssertEqual(found, first)
        XCTAssertEqual(foundTools, tools)
        made = try await counts()
        XCTAssertEqual(made.agents, 1, "nothing new in the account")
        XCTAssertEqual(made.tools, 1)
    }

    func testTheNewAgentKeepsLittle() async throws {
        let id = try await setup(UserDefaults(suiteName: UUID().uuidString)!, retention: 2).agent(apiKey: Self.key)
        let agents = try await elevenLabs(["log": true])["agents"] as? [[String: Any]] ?? []
        let agent = try XCTUnwrap(agents.first { $0["agent_id"] as? String == id })
        let privacy = (agent["platform_settings"] as? [String: Any])?["privacy"] as? [String: Any]
        XCTAssertEqual(privacy?["record_voice"] as? Bool, false)
        XCTAssertEqual(privacy?["retention_days"] as? Int, 2)
        XCTAssertEqual(agent["name"] as? String, "BrilliantKit")
        let conversation = (agent["conversation_config"] as? [String: Any])?["conversation"] as? [String: Any]
        XCTAssertEqual(conversation?["max_duration_seconds"] as? Int, ElevenLabsAgentSetup.maxDurationSeconds)
    }

    func testAChangedToolIsMadeAnew() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let old = try await setup(defaults).tools([weather], apiKey: Self.key)
        var changed = weather
        changed.description = "The weather in a city, in Celsius."
        let new = try await setup(defaults).tools([changed], apiKey: Self.key)
        XCTAssertNotEqual(old, new)
        let made = try await counts()
        XCTAssertEqual(made.tools, 2, "the old one is left alone")
    }

    func testTheCacheNeverHoldsTheKey() async throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        _ = try await setup(defaults).agent(apiKey: Self.key)
        _ = try await setup(defaults).tools([weather], apiKey: Self.key)
        let stored = defaults.persistentDomain(forName: name) ?? [:]
        XCTAssertGreaterThanOrEqual(stored.count, 2)
        for (key, value) in stored {
            XCTAssertFalse(key.contains(Self.key), key)
            XCTAssertFalse("\(value)".contains(Self.key))
        }
        let seen = try await elevenLabs(["log": true])["key_seen_in_url"] as? Bool
        XCTAssertEqual(seen, false)
    }

    /// Someone's own "BrilliantKit" agent, or one that keeps conversations longer,
    /// is left alone and a new one is made: the kit never uses one that keeps more.
    func testAnAgentWithTheNameButNotTheSettingsIsNotUsed() async throws {
        var loose = setup(UserDefaults(suiteName: UUID().uuidString)!).agentDefinition()
        loose["platform_settings"] = ["auth": ["enable_auth": false],
                                      "privacy": ["record_voice": true, "retention_days": 730]]
        let (body, status) = try await ElevenLabsHTTP.request(
            "POST", Self.apiBase.appending(path: "v1/convai/agents/create"), apiKey: Self.key, json: loose)
        XCTAssertEqual(status, 200)
        let theirs = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["agent_id"] as? String)

        let month = try await setup(UserDefaults(suiteName: UUID().uuidString)!, retention: 30).agent(apiKey: Self.key)
        XCTAssertNotEqual(month, theirs, "an agent that records the user's voice was used")
        let day = try await setup(UserDefaults(suiteName: UUID().uuidString)!, retention: 1).agent(apiKey: Self.key)
        XCTAssertNotEqual(day, month, "an agent keeping 30 days was used for 1")
        XCTAssertNotEqual(day, theirs)
        // One that keeps less than asked is fine.
        let again = try await setup(UserDefaults(suiteName: UUID().uuidString)!, retention: 7).agent(apiKey: Self.key)
        XCTAssertEqual(again, day)
        let made = try await counts()
        XCTAssertEqual(made.agents, 3, "nothing changed or deleted, two made")
        let agents = try await elevenLabs(["log": true])["agents"] as? [[String: Any]] ?? []
        let record = (agents.first { $0["agent_id"] as? String == theirs }?["platform_settings"] as? [String: Any])?["privacy"] as? [String: Any]
        XCTAssertEqual(record?["record_voice"] as? Bool, true, "their agent was changed")
    }

    func testARefusedKeyIsReportedWithoutIt() async throws {
        do {
            _ = try await setup(UserDefaults(suiteName: UUID().uuidString)!).agent(apiKey: "bad")
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual(error as? ElevenLabsError, .keyRefused)
        }
    }
}

/// The client on its own against the stand-in.
@MainActor
final class ElevenLabsClientStandInTests: ElevenLabsStandInTestCase {
    /// An old connect still fetching its signed URL when a new one starts gives
    /// up: it opens no socket, does not hang, and does not touch the new one.
    func testAnOvertakenConnectGivesUp() async throws {
        let agent = try await ElevenLabsAgentSetup(apiBase: Self.apiBase, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                                   retentionDays: 1, llm: "x").agent(apiKey: Self.key)
        let client = ElevenLabsClient()
        client.apiBase = Self.apiBase
        _ = try await elevenLabs(["http_delay": 0.6])
        let old = Task { try await client.connect(apiKey: Self.key, agentID: agent, overrides: [:]) }
        try await Task.sleep(for: .milliseconds(200))
        let new = Task { try await client.connect(apiKey: Self.key, agentID: agent, overrides: [:]) }
        do {
            try await old.value
            XCTFail("the old connect should have given up")
        } catch {
            XCTAssertEqual(error as? ElevenLabsError, .notConnected)
        }
        try await new.value
        XCTAssertTrue(client.isConnected)
        _ = try await elevenLabs(["http_delay": 0])
        let all = try await conversations()
        XCTAssertEqual(all.count, 1, "the old connect opened a conversation")
        XCTAssertEqual(client.conversationID, all.first?["conversation_id"] as? String)
        client.disconnect()
    }
}

/// The glasses behaviours of `VirtualHaloTests`, with ElevenLabs as the service:
/// the real Swift code and `halo_app.lua`, joined by `run.sh`.
@MainActor
final class ElevenLabsVirtualHaloTests: ElevenLabsStandInTestCase {
    private var manager: BrilliantManager!
    private var session: ElevenLabsSession!
    private var ended: [ElevenLabsSessionEnd] = []
    private var photos: [Data] = []

    private func halo(_ command: [String: Any]) async throws -> [String: Any] { try await control(19765, command) }

    override func setUp() async throws {
        try await super.setUp()
        manager = BrilliantManager(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            transport: EmulatorTransport(ports: [18765, 18766])
        )
        manager.settleTime = .milliseconds(200)
        session = ElevenLabsSession()
        session.cache = UserDefaults(suiteName: UUID().uuidString)!
        session.reconnectPause = .milliseconds(200)
        session.onEnd = { [unowned self] in ended.append($0) }
        session.onPhoto = { [unowned self] in photos.append($0) }
    }

    override func tearDown() async throws {
        await session?.end()
        manager?.disconnect()
        _ = try? await elevenLabs(["refuse_key": false])
        try await Task.sleep(for: .milliseconds(300))
    }

    private func connect() async {
        await manager.connectAndPrepare()
        manager.choose(EmulatorTransport.glasses(port: 18765))
        await manager.connectAndPrepare(timeout: 20)
        XCTAssertEqual(manager.connectionState, .ready, manager.problem ?? "")
    }

    private func config(voice: Bool = true, tools: [ElevenLabsTool] = [], glasses: BrilliantManager? = nil) -> ElevenLabsSessionConfig {
        ElevenLabsSessionConfig(apiKey: Self.key, systemInstruction: "test", tools: tools,
                                glasses: glasses ?? manager, speaksReplies: voice, apiBase: Self.apiBase)
    }

    private func startTalking(voice: Bool = true, tools: [ElevenLabsTool] = []) async throws {
        try await session.start(config: config(voice: voice, tools: tools))
        XCTAssertTrue(session.isConnected)
    }

    private func lc3Sound(frames: Int, amplitude: Double = 6000) throws -> Data {
        let encoder = try LC3Encoder()
        let pcm = (0..<frames * 160).map { Int16(amplitude * sin(2 * Double.pi * 440 * Double($0) / 16_000)) }
        return try stride(from: 0, to: pcm.count, by: 160).map { Data(try encoder.encode(Array(pcm[$0..<$0 + 160]))) }
            .reduce(Data(), +)
    }

    private func events() async throws -> [String] { try await halo(["events": true])["events"] as? [String] ?? [] }
    private func speaker() async throws -> [String: Any] { try await halo(["speaker": true]) }
    private func played() async throws -> Data {
        Data(base64Encoded: try await speaker()["received"] as? String ?? "") ?? Data()
    }
    private func speakerWrites() async throws -> [Int] { try await speaker()["writes"] as? [Int] ?? [] }
    /// `count` words, 1/3 s of sound each.
    private func words(_ count: Int) -> String { (1...count).map { "word\($0)" }.joined(separator: " ") }
    private func audioBytes() async throws -> Int { try await conversations().last?["audio_bytes"] as? Int ?? 0 }

    // MARK: Start, set-up and the key

    func testStartSetsUpTheAgentAndSendsTheOverrides() async throws {
        await connect()
        try await startTalking()
        let log = try await elevenLabs(["log": true])
        XCTAssertEqual((log["agents"] as? [Any])?.count, 1)
        let tools = log["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(tools.compactMap { ($0["tool_config"] as? [String: Any])?["name"] as? String }, ["look"])
        XCTAssertEqual(log["key_seen_in_url"] as? Bool, false)
        let override = try XCTUnwrap((log["conversations"] as? [[String: Any]])?.last?["override"] as? [String: Any])
        let agent = override["agent"] as? [String: Any]
        let prompt = agent?["prompt"] as? [String: Any]
        XCTAssertEqual(prompt?["llm"] as? String, "gemini-3.5-flash")
        XCTAssertEqual(prompt?["tool_ids"] as? [String], tools.compactMap { $0["id"] as? String })
        XCTAssertTrue((prompt?["prompt"] as? String)?.hasPrefix("test") == true)
        XCTAssertTrue((prompt?["prompt"] as? String)?.contains("look tool") == true)
        XCTAssertEqual(agent?["first_message"] as? String, "")
        // ElevenLabs closes a conversation that names a tool not attached to its agent.
        let kitAgent = try XCTUnwrap((log["agents"] as? [[String: Any]])?.first)
        let attached = (((kitAgent["conversation_config"] as? [String: Any])?["agent"] as? [String: Any])?["prompt"]
            as? [String: Any])?["tool_ids"] as? [String]
        XCTAssertEqual(attached, tools.compactMap { $0["id"] as? String })
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(session.isConnected, "the conversation was closed")
        XCTAssertTrue(ended.isEmpty, "\(ended)")
        await session.end()

        // The next conversation reuses them.
        try await startTalking()
        let again = try await elevenLabs(["log": true])
        XCTAssertEqual((again["agents"] as? [Any])?.count, 1)
        XCTAssertEqual((again["tools"] as? [Any])?.count, 1)
        XCTAssertEqual((again["conversations"] as? [Any])?.count, 2)
    }

    func testARefusedKeyIsToldWithoutTheKey() async throws {
        await connect()
        _ = try await elevenLabs(["refuse_key": true])
        do {
            try await startTalking()
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual(error as? ElevenLabsError, .keyRefused)
            XCTAssertFalse(error.localizedDescription.contains(Self.key))
        }
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(ended.count, 1)
        if case .failed(let text) = ended.first { XCTAssertFalse(text.contains(Self.key)) } else { XCTFail("\(ended)") }
        _ = try await elevenLabs(["refuse_key": false])
        try await startTalking()
    }

    func testPingsAreAnswered() async throws {
        await connect()
        try await startTalking()
        try await until("a pong", seconds: 6) { (try await self.conversations().last?["pongs"] as? Int ?? 0) >= 1 }
    }

    func testMicrophoneReachesElevenLabs() async throws {
        await connect()
        try await startTalking()
        try await until("microphone on") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        _ = try await halo(["mic": try lc3Sound(frames: 100).base64EncodedString()])
        try await until("sound reached ElevenLabs") { try await self.audioBytes() >= 32000 - 640 }
    }

    func testTheAppsOwnAgentCreatesNothing() async throws {
        // The app's agent, made by the app beforehand.
        let own = try await ElevenLabsAgentSetup(apiBase: Self.apiBase, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                                 retentionDays: 1, llm: "x").agent(apiKey: Self.key)
        let before = try await elevenLabs(["log": true])
        await connect()
        let weather = ElevenLabsTool(name: "weather", description: "The weather in a city.")
        try await session.start(config: ElevenLabsSessionConfig(
            apiKey: Self.key, agentID: own, systemInstruction: "", tools: [weather], glasses: manager, apiBase: Self.apiBase))
        XCTAssertTrue(session.isConnected)
        await session.end()
        let after = try await elevenLabs(["log": true])
        XCTAssertEqual((after["agents"] as? [Any])?.count, (before["agents"] as? [Any])?.count)
        XCTAssertEqual((after["tools"] as? [Any])?.count, 0)
        let conversation = (after["conversations"] as? [[String: Any]])?.last
        XCTAssertEqual(conversation?["agent_id"] as? String, own)
        let override = conversation?["override"] as? [String: Any]
        XCTAssertNil((override?["agent"] as? [String: Any])?["prompt"], "the app agent's own prompt, LLM and tools")
    }

    /// Ended while the agent and tools are being set up (slow on a first run):
    /// no ElevenLabs conversation is left open afterwards.
    func testEndingDuringSetUpLeavesNoConversationOpen() async throws {
        await connect()
        _ = try await elevenLabs(["http_delay": 1.0])
        let starting = Task { try await self.session.start(config: self.config()) }
        try await until("the speaker open: set-up under way", seconds: 10) {
            (try await self.halo(["state": true])["speaker"] as? Bool) == true
        }
        try await Task.sleep(for: .milliseconds(300))
        await session.end()
        XCTAssertEqual(ended, [.user])
        _ = try await elevenLabs(["http_delay": 0])
        try await starting.value
        try await Task.sleep(for: .seconds(1))
        let open = try await conversations().filter { $0["closed_by_client"] as? Bool != true }
        XCTAssertTrue(open.isEmpty, "left open: \(open.map { $0["conversation_id"] ?? "" })")
        XCTAssertFalse(session.isConnected)
        XCTAssertEqual(ended, [.user])
    }

    // MARK: Replies on the glasses' speaker

    func testRepliesPlayOnTheGlassesSpeaker() async throws {
        await connect()
        var text = ""
        session.onOutputTranscript = { text += $0 }
        try await startTalking()
        XCTAssertTrue(session.playsRepliesOnGlasses)
        try await until("speaker open") { (try await self.halo(["state": true])["speaker"] as? Bool) == true }
        try await Task.sleep(for: .milliseconds(1200))   // the listening cue and its closing silence
        _ = try await halo(["speaker_reset": true])

        _ = try await elevenLabs(["say": words(6)])   // 2 s at 16 kHz
        try await until("speaking") { self.session.isSpeaking }
        XCTAssertEqual(text, words(6))
        try await until("a second of the reply played") { try await self.played().count >= 100 * 40 }
        try await until("the reply finished", seconds: 10) { !self.session.isSpeaking }

        let writes = try await speakerWrites()
        XCTAssertTrue(writes.allSatisfy { $0 % 40 == 0 && $0 <= 182 }, "writes \(Set(writes))")
        let sound = try await played()
        // 2 s of reply plus the 200 ms lead-in, at 100 frames a second.
        XCTAssertGreaterThanOrEqual(sound.count / 40, 210)
        let decoder = try LC3Decoder()
        var sum = 0.0, count = 0
        for start in stride(from: 0, to: sound.count, by: 40) {
            let pcm = try decoder.decode(Array(sound[start..<start + 40]))
            sum += pcm.reduce(0.0) { $0 + Double($1) * Double($1) }
            count += pcm.count
        }
        let rms = (sum / Double(max(1, count))).squareRoot()
        XCTAssertGreaterThan(rms, 150, "the reply played as silence")
        let stats = try await speaker()["stats"] as? [String: Any]
        XCTAssertEqual(stats?["ble_rejected_bytes"] as? Int, 0, "the glasses' ring overflowed")
        try await until("the lens shows the reply") { (try await self.halo(["lens": true])["rows"] as? [Int])?.count ?? 0 >= 2 }
    }

    func testTalkingOverTheGlassesReplyInterruptsIt() async throws {
        await connect()
        var corrected: [String] = []
        session.onOutputCorrection = { corrected.append($0) }
        try await startTalking()
        XCTAssertTrue(session.playsRepliesOnGlasses)
        let reply = try await elevenLabs(["say": words(12)])   // 4 s
        let replyID = try XCTUnwrap(reply["event_id"] as? Int)
        try await until("speaking") { self.session.isSpeaking }
        let heardBefore = try await audioBytes()
        _ = try await halo(["mic": try lc3Sound(frames: 100).base64EncodedString()])
        try await until("the user's voice reached ElevenLabs during the reply") {
            try await self.audioBytes() > heardBefore + 16000
        }
        XCTAssertTrue(session.isSpeaking, "the reply ended before the user talked over it")

        let stops = try await events().filter { $0 == "speaker_stop" }.count
        _ = try await elevenLabs(["interrupt": true])
        let interrupted = Date()
        try await until("quiet within a second", seconds: 1) { !self.session.isSpeaking }
        XCTAssertLessThan(Date().timeIntervalSince(interrupted), 1)
        try await until("the glasses flushed their speaker") {
            try await self.events().filter { $0 == "speaker_stop" }.count > stops
        }
        // Late sound of the interrupted reply, as ElevenLabs may still send it.
        let stale = Data(repeating: 0x40, count: 6400).base64EncodedString()
        for _ in 0..<5 {
            _ = try await elevenLabs(["send": ["type": "audio", "audio_event": ["audio_base_64": stale, "event_id": replyID]]])
        }
        try await Task.sleep(for: .milliseconds(200))
        let writes = try await speakerWrites().count
        try await Task.sleep(for: .milliseconds(600))
        let later = try await speakerWrites().count
        XCTAssertEqual(later, writes, "sound from before the interruption played after it")
        XCTAssertFalse(session.isSpeaking)

        // What was actually said replaces the reply on the lens.
        _ = try await elevenLabs(["correct": "word1 word2"])
        try await until("the correction") { corrected == ["word1 word2"] }
        try await until("the said part on the lens") { (try await self.halo(["lens": true])["rows"] as? [Int])?.count ?? 0 >= 2 }

        // And the answer to what the user said plays.
        _ = try await halo(["speaker_reset": true])
        _ = try await elevenLabs(["heard": "wait, what about Tuesday?"])
        _ = try await elevenLabs(["say": words(3)])
        try await until("the next reply reached the glasses") { try await self.played().count >= 50 * 40 }
    }

    func testHushFlushesTheGlassesSpeaker() async throws {
        await connect()
        var text: [String] = []
        session.onOutputTranscript = { text.append($0) }
        try await startTalking()
        _ = try await elevenLabs(["say": words(12)])
        try await until("speaking") { self.session.isSpeaking }
        let stops = try await events().filter { $0 == "speaker_stop" }.count
        session.stopSpeaking()
        XCTAssertFalse(session.isSpeaking)
        try await until("the glasses flushed their speaker") {
            try await self.events().filter { $0 == "speaker_stop" }.count > stops
        }
        try await Task.sleep(for: .milliseconds(200))
        let writes = try await speakerWrites().count
        try await Task.sleep(for: .milliseconds(700))   // ElevenLabs keeps sending the reply
        let later = try await speakerWrites().count
        XCTAssertEqual(later, writes, "the reply kept playing after Hush")
        XCTAssertFalse(session.isSpeaking)

        // The next reply is heard.
        _ = try await elevenLabs(["heard": "and tomorrow?"])
        _ = try await elevenLabs(["say": "Rain."])
        try await until("the next reply is heard") { self.session.isSpeaking && text.last == "Rain." }
    }

    /// A pause of more than a second inside one reply (a slow LLM between
    /// sentences) does not undo Hush: the rest of that reply stays dropped.
    func testHushHoldsThroughAPauseInTheReply() async throws {
        await connect()
        var text: [String] = []
        session.onOutputTranscript = { text.append($0) }
        try await startTalking()
        let reply = try await elevenLabs(["say": words(3)])   // 1 s
        let replyID = try XCTUnwrap(reply["event_id"] as? Int)
        try await until("speaking") { self.session.isSpeaking }
        session.stopSpeaking()
        try await Task.sleep(for: .milliseconds(2200))   // the first sentence's sound, then the pause
        let writes = try await speakerWrites().count
        // The next sentence of the same reply.
        let sound = Data((0..<3200).flatMap { i -> [UInt8] in
            let v = Int16(4000 * sin(Double(i) * 0.1)); return [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)]
        }).base64EncodedString()
        _ = try await elevenLabs(["send": ["type": "agent_response",
                                           "agent_response_event": ["agent_response": "Second sentence.", "event_id": replyID]]])
        for _ in 0..<5 {
            _ = try await elevenLabs(["send": ["type": "audio", "audio_event": ["audio_base_64": sound, "event_id": replyID]]])
        }
        try await Task.sleep(for: .milliseconds(800))
        let later = try await speakerWrites().count
        XCTAssertEqual(later, writes, "the hushed reply played again after a pause")
        XCTAssertFalse(session.isSpeaking)
        XCTAssertEqual(text, [words(3)], "the hushed reply's text reached the app")

        // The next reply is heard.
        _ = try await elevenLabs(["heard": "and tomorrow?"])
        _ = try await elevenLabs(["say": "Rain."])
        try await until("the next reply is heard") { self.session.isSpeaking && text.last == "Rain." }
    }

    func testTextOnlyRepliesKeepTheSpeakerShut() async throws {
        await connect()
        var heard = ""
        session.onOutputTranscript = { heard += $0 }
        try await startTalking(voice: false)
        _ = try await elevenLabs(["say": "Yes. It opens at nine.", "burst": true])
        try await until("text") { heard == "Yes. It opens at nine." }
        XCTAssertFalse(session.isSpeaking)
        XCTAssertFalse(session.playsRepliesOnGlasses)
        let open = try await halo(["state": true])["speaker"] as? Bool
        XCTAssertEqual(open, false, "text-only replies opened the glasses' speaker")
        try await until("the answer on the lens") { (try await self.halo(["lens": true])["rows"] as? [Int])?.count == 3 }
    }

    func testNoGlassesUsesTheIPhone() async throws {
        // Glasses configured but not connected.
        do {
            try await session.start(config: config())
        } catch ElevenLabsError.microphonePermissionDenied {
            // xctest on the simulator cannot be given the microphone. That it asked for
            // the iPhone's, and touched neither the glasses nor ElevenLabs, is the check.
            XCTAssertFalse(session.isActive)
            XCTAssertFalse(session.usesGlasses)
            XCTAssertEqual(ended, [.failed(ElevenLabsError.microphonePermissionDenied.localizedDescription)])
            let none = try await conversations()
            XCTAssertTrue(none.isEmpty)
            return
        }
        XCTAssertTrue(session.isConnected)
        XCTAssertFalse(session.usesGlasses)
        XCTAssertFalse(session.playsRepliesOnGlasses)
        XCTAssertTrue(session.isListening, "the iPhone's microphone")
        _ = try await elevenLabs(["say": words(3)])
        try await until("speaking on the iPhone") { self.session.isSpeaking }
        try await until("the reply finished", seconds: 10) { !self.session.isSpeaking }
    }

    // MARK: Tools and photos

    func testLookUploadsThePhoto() async throws {
        await connect()
        try await startTalking()
        let call = try await elevenLabs(["tool": "look"])
        try await until("the photo sent and the tool answered", seconds: 15) {
            (try await self.conversations().last?["tool_results"] as? [Any])?.count == 1
        }
        let conversation = try await conversations().last ?? [:]
        let result = (conversation["tool_results"] as? [[String: Any]])?.first
        XCTAssertEqual(result?["tool_call_id"] as? String, call["tool_call_id"] as? String)
        XCTAssertEqual(result?["result"] as? String, ElevenLabsSession.photoSentResult)
        // Photo first, then the answer: otherwise the agent says it saw nothing.
        XCTAssertEqual(conversation["order"] as? [String], ["multimodal_message", "client_tool_result"])
        XCTAssertEqual(result?["is_error"] as? Bool, false)
        let files = conversation["files"] as? [[String: Any]] ?? []
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?["content_type"] as? String, "image/jpeg")
        XCTAssertEqual(files.first?["size"] as? Int, photos.first?.count)
        XCTAssertEqual(photos.count, 1)
        let message = (conversation["multimodal_messages"] as? [[String: Any]])?.first
        let sent = (message?["files"] as? [[String: Any]])?.first
        XCTAssertEqual(sent?["file_id"] as? String, files.first?["file_id"] as? String)
        XCTAssertEqual(sent?["type"] as? String, "file_input")
        XCTAssertNotNil((message?["text"] as? [String: Any])?["text"] as? String)
        // The photo interrupts at ElevenLabs, and the answer to it has the
        // interruption's id: it must still reach the user (live check 2026-12-17).
        var said = ""
        session.onOutputTranscript = { said += $0 }
        _ = try await elevenLabs(["say": "A banana.", "burst": true])
        try await until("the answer to the photo", seconds: 6) { said.contains("A banana.") }
        let writes = try await speakerWrites()
        XCTAssertFalse(writes.isEmpty, "the answer was not played")
    }

    func testFailedPhotoTellsTheAgentThereIsNone() async throws {
        await connect()
        try await startTalking()
        _ = try await halo(["camera_error": true])
        _ = try await elevenLabs(["tool": "look"])
        try await until("an error result", seconds: 10) {
            (try await self.conversations().last?["tool_results"] as? [Any])?.count == 1
        }
        let conversation = try await conversations().last ?? [:]
        let result = (conversation["tool_results"] as? [[String: Any]])?.first
        XCTAssertEqual(result?["is_error"] as? Bool, true)
        XCTAssertTrue((result?["result"] as? String)?.contains("no photo") == true, "\(result ?? [:])")
        XCTAssertTrue((result?["result"] as? String)?.contains("Do not guess") == true)
        XCTAssertEqual((conversation["files"] as? [Any])?.count, 0)
        XCTAssertEqual((conversation["multimodal_messages"] as? [Any])?.count, 0)
    }

    func testARefusedUploadTellsTheAgentThereIsNoPhoto() async throws {
        await connect()
        try await startTalking()
        _ = try await elevenLabs(["refuse_upload": 413])
        _ = try await elevenLabs(["tool": "look"])
        try await until("the agent told", seconds: 15) {
            (try await self.conversations().last?["tool_results"] as? [Any])?.count == 1
        }
        let conversation = try await conversations().last ?? [:]
        let result = (conversation["tool_results"] as? [[String: Any]])?.first
        let text = result?["result"] as? String ?? ""
        XCTAssertEqual(result?["is_error"] as? Bool, true)
        XCTAssertTrue(text.contains("no photo"), text)
        XCTAssertTrue(text.contains("Do not guess"), text)
        XCTAssertEqual((conversation["files"] as? [Any])?.count, 0)
        XCTAssertEqual((conversation["multimodal_messages"] as? [Any])?.count, 0, "a photo message with no photo")
    }

    func testAppToolRoundTrip() async throws {
        await connect()
        var calls: [ElevenLabsToolCall] = []
        session.onToolCall = { [unowned self] call in
            calls.append(call)
            Task { try await self.session.answerTool(id: call.id, result: "80 percent") }
        }
        let battery = ElevenLabsTool(name: "battery_level", description: "The glasses' battery level.",
                                     parameters: ["type": "object", "properties": ["unit": ["type": "string"]]])
        try await startTalking(tools: [battery])
        let names = (try await elevenLabs(["log": true])["tools"] as? [[String: Any]] ?? [])
            .compactMap { ($0["tool_config"] as? [String: Any])?["name"] as? String }
        XCTAssertEqual(Set(names), ["battery_level", "look"])
        let call = try await elevenLabs(["tool": "battery_level", "parameters": ["unit": "percent"]])
        try await until("the answer") { (try await self.conversations().last?["tool_results"] as? [Any])?.count == 1 }
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.parameters["unit"] as? String, "percent")
        let result = (try await conversations().last?["tool_results"] as? [[String: Any]])?.first
        XCTAssertEqual(result?["tool_call_id"] as? String, call["tool_call_id"] as? String)
        XCTAssertEqual(result?["result"] as? String, "80 percent")
    }

    // MARK: Ending and reconnecting

    func testEndCallEndsNormally() async throws {
        await connect()
        try await startTalking()
        _ = try await elevenLabs(["heard": "that's all, thanks"])
        _ = try await elevenLabs(["say": "Bye, have a good one.", "burst": true])
        _ = try await elevenLabs(["end_call": true])
        try await until("the conversation ended", seconds: 12) { self.ended == [.assistant] }
        try await until("microphone off and lens dark") {
            let mic = try await self.halo(["state": true])["mic"] as? Bool
            let lit = try await self.halo(["lens": true])["lit"] as? Int
            return mic == false && lit == 0
        }
        let signed = try await elevenLabs(["log": true])["signed_urls"] as? Int
        XCTAssertEqual(signed, 1, "a normal end does not reconnect")
    }

    /// ElevenLabs closes normally at the agent's time limit, with no end call:
    /// the session goes on in a new conversation instead of ending as `.assistant`.
    func testTheTimeLimitGoesOnInANewConversation() async throws {
        session.kitAgentTimeLimit = .seconds(2)
        await connect()
        try await startTalking()
        _ = try await elevenLabs(["heard": "When does the store open?"])
        _ = try await elevenLabs(["say": "At nine.", "burst": true])
        try await Task.sleep(for: .seconds(2))
        _ = try await elevenLabs(["close": 1000])
        try await until("a new conversation", seconds: 6) {
            (try await self.conversations().count) == 2 && self.session.isConnected
        }
        XCTAssertTrue(ended.isEmpty, "\(ended)")
        XCTAssertTrue(session.isActive)
        try await until("the context sent") {
            ((try await self.conversations().last?["contextual_updates"] as? [String])?.first ?? "").contains("At nine.")
        }
    }

    /// The agent's end call ends the conversation even near the time limit.
    func testEndCallNearTheTimeLimitStillEnds() async throws {
        session.kitAgentTimeLimit = .seconds(2)
        await connect()
        try await startTalking()
        try await Task.sleep(for: .seconds(2))
        _ = try await elevenLabs(["end_call": true])
        try await until("the conversation ended", seconds: 12) { self.ended == [.assistant] }
        let signed = try await elevenLabs(["log": true])["signed_urls"] as? Int
        XCTAssertEqual(signed, 1)
    }

    func testADropReconnectsWithWhatWasSaid() async throws {
        await connect()
        var said: [String] = []
        session.onOutputTranscript = { said.append($0) }
        try await startTalking()
        _ = try await elevenLabs(["heard": "When does the store open?"])
        _ = try await elevenLabs(["say": "It opens at nine.", "burst": true])
        try await until("the reply") { said == ["It opens at nine."] }
        var log: [String] = []
        session.onEvent = { log.append($0) }
        _ = try await elevenLabs(["drop": true])
        let dropped = Date()
        // The first try starts at once, so the "Trying again" notice may come and go between polls.
        try await until("reconnected within 5 seconds", seconds: 5) {
            (try await self.conversations().count) == 2 && self.session.isConnected && self.session.notice == nil
        }
        XCTAssertLessThan(Date().timeIntervalSince(dropped), 5)
        XCTAssertTrue(log.contains { $0.contains("reconnecting") }, "\(log)")
        XCTAssertTrue(session.isActive)
        try await until("the context sent") {
            (try await self.conversations().last?["contextual_updates"] as? [String])?.count == 1
        }
        let all = try await conversations()
        XCTAssertEqual(all.count, 2, "a new conversation")
        let context = (all.last?["contextual_updates"] as? [String])?.first ?? ""
        XCTAssertTrue(context.contains("User: When does the store open?"), context)
        XCTAssertTrue(context.contains("Agent: It opens at nine."), context)
        // Sound goes to the new conversation.
        _ = try await halo(["mic": try lc3Sound(frames: 50).base64EncodedString()])
        try await until("sound reached the new conversation") { try await self.audioBytes() >= 16000 - 640 }
    }

    func testThreeFailedReconnectsEndWithAReason() async throws {
        await connect()
        try await startTalking()
        _ = try await elevenLabs(["refuse_key": true])
        _ = try await elevenLabs(["drop": true])
        try await until("ended", seconds: 20) { !self.ended.isEmpty }
        guard case .failed(let text) = ended.first else { return XCTFail("\(ended)") }
        XCTAssertTrue(text.contains("could not reconnect"), text)
        XCTAssertFalse(text.contains(Self.key))
        let signed = try await elevenLabs(["log": true])["signed_urls"] as? Int
        XCTAssertEqual(signed, 1, "the 3 tries were refused before a signed URL")
        try await until("microphone off") { (try await self.halo(["state": true])["mic"] as? Bool) == false }
    }

    /// ElevenLabs refusing the conversation (1008) ends it with the reason, without
    /// reconnecting: a new one would be refused the same way.
    func testARefusedConversationEndsWithTheReasonInsteadOfReconnecting() async throws {
        await connect()
        try await startTalking()
        _ = try await elevenLabs(["close": 1008, "reason": "Tool IDs not attached to this agent: ['tool_x']"])
        try await until("the conversation ended", seconds: 6) { !self.ended.isEmpty }
        XCTAssertEqual(ended, [.failed("ElevenLabs refused the conversation. Tool IDs not attached to this agent: ['tool_x']")])
        try await Task.sleep(for: .seconds(1))
        let signed = try await elevenLabs(["log": true])["signed_urls"] as? Int
        XCTAssertEqual(signed, 1, "it reconnected")
        XCTAssertFalse(session.isActive)
    }

    /// Tools removed from the kit's agent in the dashboard: that conversation is
    /// refused, and the next start attaches them again.
    func testDetachedToolsAreAttachedAgainOnTheNextStart() async throws {
        await connect()
        try await startTalking()
        await session.end()
        _ = try await elevenLabs(["detach_tools": true])
        try? await session.start(config: config())
        try await until("the refused conversation ended", seconds: 6) { self.ended.count == 2 }
        guard case .failed(let why) = ended.last, why.contains("Tool IDs not attached") else {
            return XCTFail("\(ended)")
        }
        try await startTalking()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(session.isConnected, "refused again")
        XCTAssertEqual(ended.count, 2, "\(ended)")
    }

    /// The kit's agent deleted in the dashboard: the next start makes it again,
    /// also when that start has a tool not attached before.
    func testADeletedAgentIsMadeAgain() async throws {
        await connect()
        try await startTalking()
        await session.end()
        _ = try await elevenLabs(["delete_agents": true])
        try await startTalking(tools: [ElevenLabsTool(name: "battery_level", description: "The battery level.")])
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(session.isConnected)
        let agents = try await elevenLabs(["log": true])["agents"] as? [[String: Any]] ?? []
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(ended, [.user])
    }

    func testOtherCloseCodesReconnect() async throws {
        await connect()
        try await startTalking()
        _ = try await elevenLabs(["close": 4300])
        try await until("reconnected", seconds: 6) {
            (try await self.conversations().count) == 2 && self.session.isConnected
        }
        XCTAssertTrue(ended.isEmpty)
    }
}
