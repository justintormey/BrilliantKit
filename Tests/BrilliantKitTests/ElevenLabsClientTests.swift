import XCTest
@testable import BrilliantElevenLabs

/// The ElevenLabs client against recorded server messages, error mapping and key
/// redaction. Nothing here needs a network.
@MainActor
final class ElevenLabsClientTests: XCTestCase {
    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
    private func audio(_ id: Int, _ samples: [Int16] = [1, 2, 3, 4]) -> Data {
        let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        return json(["type": "audio", "audio_event": ["audio_base_64": pcm.base64EncodedString(), "event_id": id, "is_final": false]])
    }

    func testMetadataStartsTheConversation() {
        let client = ElevenLabsClient()
        XCTAssertFalse(client.isConnected)
        client.handle(json(["type": "conversation_initiation_metadata", "conversation_initiation_metadata_event": [
            "conversation_id": "conv_1", "agent_output_audio_format": "pcm_16000", "user_input_audio_format": "pcm_16000",
        ]]))
        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(client.conversationID, "conv_1")
    }

    func testAudioIsDecoded() {
        let client = ElevenLabsClient()
        var got: [Data] = []
        client.onAudio = { got.append($0) }
        client.handle(audio(1, [100, -100]))
        XCTAssertEqual(got, [Data([100, 0, 0x9C, 0xFF])])
    }

    /// ElevenLabs' ids, from live checks (2026-12-17): an interruption carries the id
    /// of the turn that interrupted (barge-in: reply 22 talked over, interruption 45,
    /// next reply 59), and the reply to that turn may share it (a photo: interruption
    /// 17, reply 17). So only audio with a lower id is dropped.
    func testInterruptionDropsOlderAudio() {
        let client = ElevenLabsClient()
        var played: [Int] = []
        var interruptions = 0
        var newReplies = 0
        client.onAudio = { played.append(Int($0.first ?? 0)) }
        client.onInterrupted = { interruptions += 1 }
        client.onNewReply = { newReplies += 1 }
        client.handle(audio(1, [1]))
        client.handle(audio(2, [2]))
        client.handle(json(["type": "interruption", "interruption_event": ["event_id": 3]]))
        client.handle(audio(2, [22]))   // late audio of the interrupted reply
        client.handle(audio(1, [11]))
        client.handle(audio(4, [4]))    // the next reply
        XCTAssertEqual(played, [1, 2, 4])
        XCTAssertEqual(interruptions, 1)
        XCTAssertEqual(newReplies, 3, "replies 1, 2 and 4 each started once")
        // An older interruption id does not lower the mark.
        client.handle(json(["type": "interruption", "interruption_event": ["event_id": 1]]))
        client.handle(audio(2, [23]))
        XCTAssertEqual(played, [1, 2, 4])
    }

    /// A photo sent mid-turn interrupts, and the agent's answer to it has the
    /// interruption's own id (live check 2026-12-17): it is kept, text and sound.
    func testTheReplyWithTheInterruptionsIDIsKept() {
        let client = ElevenLabsClient()
        var played: [Int] = []
        var text: [String] = []
        client.onAudio = { played.append(Int($0.first ?? 0)) }
        client.onAgentResponse = { text.append($0) }
        client.handle(json(["type": "interruption", "interruption_event": ["event_id": 17]]))
        client.handle(audio(17, [17]))
        client.handle(json(["type": "agent_response", "agent_response_event": ["agent_response": "A banana.", "event_id": 17]]))
        XCTAssertEqual(played, [17])
        XCTAssertEqual(text, ["A banana."])
    }

    /// Hush marks the current reply like an interruption: the rest of its sound
    /// and text is dropped, and the next reply plays.
    func testHushDropsTheRestOfTheReply() {
        let client = ElevenLabsClient()
        var played: [Int] = []
        var text: [String] = []
        client.onAudio = { played.append(Int($0.first ?? 0)) }
        client.onAgentResponse = { text.append($0) }
        client.handle(audio(1, [1]))
        client.handle(audio(2, [2]))
        client.hush()
        client.handle(audio(2, [22]))
        client.handle(json(["type": "agent_response", "agent_response_event": ["agent_response": "more", "event_id": 2]]))
        client.handle(audio(3, [3]))
        client.handle(json(["type": "agent_response", "agent_response_event": ["agent_response": "next", "event_id": 3]]))
        XCTAssertEqual(played, [1, 2, 3])
        XCTAssertEqual(text, ["next"])
    }

    func testTranscriptsBothWays() {
        let client = ElevenLabsClient()
        var user: [String] = [], agent: [String] = []
        client.onUserTranscript = { user.append($0) }
        client.onAgentResponse = { agent.append($0) }
        client.handle(json(["type": "user_transcript", "user_transcription_event": ["user_transcript": "What is this?", "event_id": 1]]))
        client.handle(json(["type": "user_transcript", "user_transcription_event": ["user_transcript": "", "event_id": 2]]))
        client.handle(json(["type": "agent_response", "agent_response_event": ["agent_response": "A brass elbow.", "event_id": 3]]))
        XCTAssertEqual(user, ["What is this?"])
        XCTAssertEqual(agent, ["A brass elbow."])
    }

    func testCorrectionGivesWhatWasActuallySaid() {
        let client = ElevenLabsClient()
        var corrected: [String] = []
        client.onAgentResponseCorrection = { corrected.append($0) }
        client.handle(json(["type": "agent_response_correction", "agent_response_correction_event": [
            "original_agent_response": "It opens at nine and closes at five.",
            "corrected_agent_response": "It opens at nine", "event_id": 4,
        ]]))
        XCTAssertEqual(corrected, ["It opens at nine"])
    }

    func testToolCall() {
        let client = ElevenLabsClient()
        var calls: [ElevenLabsToolCall] = []
        client.onToolCall = { calls.append($0) }
        client.handle(json(["type": "client_tool_call", "client_tool_call": [
            "tool_name": "battery_level", "tool_call_id": "call_1", "parameters": ["unit": "percent"],
            "event_id": 5, "expects_response": true,
        ]]))
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.id, "call_1")
        XCTAssertEqual(calls.first?.name, "battery_level")
        XCTAssertEqual(calls.first?.parameters["unit"] as? String, "percent")
        XCTAssertEqual(calls.first?.expectsResponse, true)
    }

    func testPingIsAnsweredWithItsID() async throws {
        let client = ElevenLabsClient()
        var sent: [[String: Any]] = []
        client.onSend = { sent.append($0) }
        client.handle(json(["type": "ping", "ping_event": ["event_id": 7, "ping_ms": 50]]))
        for _ in 0..<50 where sent.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sent.first?["type"] as? String, "pong")
        XCTAssertEqual(sent.first?["event_id"] as? Int, 7)
    }

    func testUnknownAndBrokenMessagesAreIgnored() {
        let client = ElevenLabsClient()
        var anything = false
        client.onAudio = { _ in anything = true }
        client.onUserTranscript = { _ in anything = true }
        client.handle(Data("not json".utf8))
        client.handle(json(["type": "vad_score", "vad_score_event": ["vad_score": 0.9]]))
        client.handle(json(["type": "audio", "audio_event": ["audio_base_64": "%%%", "event_id": 1]]))
        XCTAssertFalse(anything)
    }

    // MARK: Errors

    private func body(_ status: String, _ message: String) -> Data {
        json(["detail": ["status": status, "message": message]])
    }

    /// What ElevenLabs answers for a key without ElevenAgents access.
    func testMissingPermissionNamesIt() {
        let error = ElevenLabsHTTP.error(401, body("missing_permissions",
            "The API key you used is missing the permission convai_read to execute this operation."), apiKey: "sk_secret")
        XCTAssertEqual(error, .noAgentAccess("convai_read"))
        let text = error.localizedDescription
        XCTAssertTrue(text.contains("convai_read"), text)
        XCTAssertTrue(text.contains("ElevenAgents"), text)
        XCTAssertFalse(text.contains("sk_secret"))
    }

    func testInvalidKeyIsRefused() {
        let error = ElevenLabsHTTP.error(401, body("invalid_api_key", "Invalid API key"), apiKey: "sk_secret")
        XCTAssertEqual(error, .keyRefused)
        XCTAssertTrue(error.localizedDescription.contains("refused"))
    }

    func testNotFound() {
        XCTAssertEqual(ElevenLabsHTTP.error(404, body("agent_not_found", "agent not found"), apiKey: "k"), .agentNotFound)
        XCTAssertEqual(ElevenLabsHTTP.error(403, Data(), apiKey: "k"), .noAgentAccess(nil))
    }

    func testOtherRefusalsCutTheKeyOut() {
        let error = ElevenLabsHTTP.error(400, body("bad_request", "Key sk_secret_123 is malformed"), apiKey: "sk_secret_123")
        XCTAssertFalse(error.localizedDescription.contains("sk_secret_123"), error.localizedDescription)
        XCTAssertTrue(error.localizedDescription.contains("malformed"))
    }

    // MARK: Agent definition

    func testAgentKeepsLittle() throws {
        let setup = ElevenLabsAgentSetup(apiBase: URL(string: "http://127.0.0.1:9")!,
                                         defaults: UserDefaults(suiteName: UUID().uuidString)!, retentionDays: 3, llm: "some-llm")
        let agent = setup.agentDefinition()
        let platform = try XCTUnwrap(agent["platform_settings"] as? [String: Any])
        let privacy = try XCTUnwrap(platform["privacy"] as? [String: Any])
        XCTAssertEqual(privacy["record_voice"] as? Bool, false)
        XCTAssertEqual(privacy["retention_days"] as? Int, 3)
        let config = try XCTUnwrap(agent["conversation_config"] as? [String: Any])
        XCTAssertEqual((config["asr"] as? [String: Any])?["user_input_audio_format"] as? String, "pcm_16000")
        XCTAssertEqual((config["tts"] as? [String: Any])?["agent_output_audio_format"] as? String, "pcm_16000")
        let prompt = ((config["agent"] as? [String: Any])?["prompt"] as? [String: Any])
        XCTAssertEqual(prompt?["llm"] as? String, "some-llm")
        XCTAssertNotNil((prompt?["built_in_tools"] as? [String: Any])?["end_call"])
        let events = (config["conversation"] as? [String: Any])?["client_events"] as? [String] ?? []
        XCTAssertTrue(events.contains("interruption") && events.contains("agent_response_correction"))
        XCTAssertTrue(events.contains("agent_tool_response"), "needed to tell the end call from the time limit")
        XCTAssertEqual((config["conversation"] as? [String: Any])?["max_duration_seconds"] as? Int, 600)
        XCTAssertTrue(setup.suits(agent), "the kit's own agent passes its own check")
        var recorded = agent
        recorded["platform_settings"] = ["privacy": ["record_voice": true, "retention_days": 3]]
        XCTAssertFalse(setup.suits(recorded))
    }

    func testCacheKeyIsAHashOfTheKey() {
        let setup = ElevenLabsAgentSetup(apiBase: URL(string: "http://127.0.0.1:9")!,
                                         defaults: UserDefaults(suiteName: UUID().uuidString)!, retentionDays: 1, llm: "x")
        let key = "sk_0123456789abcdef"
        let cacheKey = setup.cacheKey(key, "agent")
        XCTAssertNotEqual(cacheKey, key)
        XCTAssertFalse(cacheKey.contains(key))
        XCTAssertFalse(cacheKey.contains("0123456789"))
        XCTAssertNotEqual(cacheKey, setup.cacheKey("sk_other", "agent"), "each key has its own cache")
    }

    func testDefaultLLMAndSessionDefaults() {
        let config = ElevenLabsSessionConfig(apiKey: "k", systemInstruction: "s")
        XCTAssertNil(config.agentID)
        XCTAssertNil(config.llm)
        XCTAssertEqual(config.firstMessage, "")
        XCTAssertEqual(config.retentionDays, 1)
        XCTAssertEqual(ElevenLabsSessionConfig.defaultLLM, "gemini-3.5-flash")
        let overrides = ElevenLabsSession().makeOverrides(config, toolIDs: ["t1"])
        let agent = overrides["agent"] as? [String: Any]
        let prompt = agent?["prompt"] as? [String: Any]
        XCTAssertEqual(prompt?["llm"] as? String, "gemini-3.5-flash")
        XCTAssertEqual(prompt?["tool_ids"] as? [String], ["t1"])
        XCTAssertEqual(agent?["first_message"] as? String, "")
        XCTAssertNil(overrides["tts"])
    }

    func testAppAgentGetsOnlyWhatTheAppSet() {
        var config = ElevenLabsSessionConfig(apiKey: "k", agentID: "agent_app", systemInstruction: "")
        XCTAssertTrue(ElevenLabsSession().makeOverrides(config, toolIDs: nil).isEmpty)
        config.voiceID = "voice_1"
        config.language = "de"
        let overrides = ElevenLabsSession().makeOverrides(config, toolIDs: nil)
        XCTAssertEqual((overrides["tts"] as? [String: Any])?["voice_id"] as? String, "voice_1")
        XCTAssertEqual((overrides["agent"] as? [String: Any])?["language"] as? String, "de")
    }
}

/// The ElevenLabs key never leaves through an address, a log line or an error.
@MainActor
final class ElevenLabsKeyTests: XCTestCase {
    /// Apps log errors, and a URLSession error carries the whole address.
    func testAFailedConnectionDoesNotCarryTheKey() async {
        let client = ElevenLabsClient()
        client.apiBase = URL(string: "http://127.0.0.1:9")!   // Nothing listens here.
        var events = ""
        client.onEvent = { events += $0 }
        do {
            try await client.connect(apiKey: "made-up-key", agentID: "agent_1", overrides: [:])
            XCTFail("should have thrown")
        } catch {
            XCTAssertFalse("\(error) \((error as NSError).userInfo) \(error.localizedDescription)".contains("made-up-key"))
        }
        XCTAssertFalse(events.contains("made-up-key"))
    }

    func testAFailedSessionDoesNotCarryTheKey() async {
        let session = ElevenLabsSession()
        session.cache = UserDefaults(suiteName: UUID().uuidString)!
        var events = ""
        var ends: [ElevenLabsSessionEnd] = []
        session.onEvent = { events += $0 }
        session.onEnd = { ends.append($0) }
        // No glasses: the iPhone. Without microphone permission it stops before any request.
        do {
            try await session.start(config: ElevenLabsSessionConfig(
                apiKey: "made-up-key", agentID: "agent_1", systemInstruction: "", apiBase: URL(string: "http://127.0.0.1:9")!))
            XCTFail("should have thrown")
        } catch {
            XCTAssertFalse("\(error) \((error as NSError).userInfo) \(error.localizedDescription)".contains("made-up-key"))
        }
        XCTAssertFalse(events.contains("made-up-key"))
        XCTAssertFalse("\(ends)".contains("made-up-key"))
        XCTAssertEqual(ends.count, 1)
    }
}
