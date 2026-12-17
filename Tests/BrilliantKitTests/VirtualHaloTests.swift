import Network
import XCTest
@testable import BrilliantKit
@testable import BrilliantGemini

/// The real Swift code and the real `halo_app.lua`, joined by
/// `Tools/halo-emulator/run.sh`. Skipped when that is not running.
@MainActor
final class VirtualHaloTests: XCTestCase {
    private var manager: BrilliantManager!
    private var session: GeminiSession!
    private var ended: [GeminiSessionEnd] = []
    private var photos: [Data] = []

    private func control(_ port: UInt16, _ command: [String: Any]) async throws -> [String: Any] {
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

    private func halo(_ command: [String: Any], pair: UInt16 = 18765) async throws -> [String: Any] {
        try await control(pair + 1000, command)
    }
    private func gemini(_ command: [String: Any]) async throws -> [String: Any] { try await control(19770, command) }

    private func until(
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

    private func saveLens(_ name: String) async throws {
        let lens = try await halo(["lens": true])
        XCTAssertEqual(lens["outside"] as? Int, 0, "\(name) has pixels outside the circle")
        guard let png = (lens["png"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return }
        let picture = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
        if let folder = ProcessInfo.processInfo.environment["LENS_PICTURES"] {
            try? png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIRTUAL_HALO"] != nil, "run Tools/halo-emulator/run.sh")
        _ = try await gemini(["refuse": "", "reset": true])
        manager = BrilliantManager(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            transport: EmulatorTransport(ports: [18765, 18766])
        )
        manager.settleTime = .milliseconds(200)
        session = GeminiSession()
        session.gemini.endpoint = URL(string: "ws://127.0.0.1:18770")!
        session.onEnd = { [unowned self] in ended.append($0) }
        session.onPhoto = { [unowned self] in photos.append($0) }
    }

    override func tearDown() async throws {
        await session?.end()
        manager?.disconnect()
        try await Task.sleep(for: .milliseconds(300))
    }

    private func connect() async {
        await manager.connectAndPrepare()
        manager.choose(EmulatorTransport.glasses(port: 18765))
        await manager.connectAndPrepare(timeout: 20)
        XCTAssertEqual(manager.connectionState, .ready, manager.problem ?? "")
    }

    private func startTalking(voice: Bool = true, silence: TimeInterval = 60) async throws {
        try await session.start(config: GeminiSessionConfig(
            apiKey: "test", systemInstruction: "test", glasses: manager, speaksReplies: voice, silenceLimit: silence
        ))
        XCTAssertTrue(session.isConnected)
    }

    /// A tone as the glasses' LC3 microphone sends it: `frames` × 10 ms, 40 bytes a frame.
    private func lc3Sound(frames: Int, amplitude: Double = 6000) throws -> (lc3: Data, pcm: [Int16]) {
        let encoder = try LC3Encoder()
        let pcm = (0..<frames * 160).map { Int16(amplitude * sin(2 * Double.pi * 440 * Double($0) / 16_000)) }
        let lc3 = try stride(from: 0, to: pcm.count, by: 160).map { Data(try encoder.encode(Array(pcm[$0..<$0 + 160]))) }
        return (lc3.reduce(Data(), +), pcm)
    }

    func testTwoVirtualPairsAreOffered() async {
        await manager.connectAndPrepare()
        XCTAssertEqual(manager.connectionState, .choosing)
        XCTAssertEqual(manager.nearby.count, 2)
    }

    func testWholeConversation() async throws {
        await connect()
        let idle = try await halo(["state": true])
        XCTAssertEqual(idle["mic"] as? Bool, false)

        try await startTalking()
        try await until("microphone on") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        try await until("LISTENING on the lens") { (try await self.halo(["lens": true])["rows"] as? [Int]) == [32] }
        try await saveLens("1-listening")

        let sound = try lc3Sound(frames: 100).lc3   // 1 s: 32,000 bytes of PCM once decoded
        _ = try await halo(["mic": sound.base64EncodedString()])
        try await until("sound reached Gemini") { (try await self.gemini(["log": true])["audio_bytes"] as? Int) == 32000 }

        _ = try await gemini(["tool": "look"])
        try await until("photo reached Gemini") { (try await self.gemini(["log": true])["tool_results"] as? [Any])?.count == 1 }
        let log = try await gemini(["log": true])
        XCTAssertEqual(log["photos"] as? [Int], photos.map(\.count))
        XCTAssertEqual(photos.count, 1)
        let result = (log["tool_results"] as? [[String: Any]])?.first
        XCTAssertEqual(result?["name"] as? String, "look")
        XCTAssertNil((result?["response"] as? [String: Any])?["error"])

        _ = try await gemini(["say": "That is a three quarter inch brass compression elbow. The hardware store on Main has them."])
        try await until("the answer on the lens") { (try await self.halo(["lens": true])["rows"] as? [Int])?.count ?? 0 >= 5 }
        try await saveLens("2-answer")

        _ = try await gemini(["tool": "end_conversation"])
        try await until("the conversation ended", seconds: 20) { self.ended == [.assistant] }
        try await until("microphone off and lens dark") {
            let mic = try await self.halo(["state": true])["mic"] as? Bool
            let lit = try await self.halo(["lens": true])["lit"] as? Int
            return mic == false && lit == 0
        }
        let state = try await halo(["state": true])
        XCTAssertEqual(state["camera"] as? Bool, false)

        let before = try await gemini(["log": true])["audio_bytes"] as? Int
        _ = try await halo(["mic": sound.base64EncodedString()])
        try await Task.sleep(for: .seconds(1))
        let after = try await gemini(["log": true])["audio_bytes"] as? Int
        XCTAssertEqual(before, after, "sound left the glasses after the conversation")
    }

    func testFailedPhotoTellsGeminiNotToGuess() async throws {
        await connect()
        try await startTalking()
        _ = try await halo(["camera_error": true])
        _ = try await gemini(["tool": "look"])
        try await until("an error result") { (try await self.gemini(["log": true])["tool_results"] as? [Any])?.count == 1 }
        let log = try await gemini(["log": true])
        let response = (log["tool_results"] as? [[String: Any]])?.first?["response"] as? [String: Any]
        XCTAssertTrue((response?["error"] as? String)?.contains("Do not guess") == true)
        XCTAssertEqual((log["photos"] as? [Int])?.count, 0)
        try await until("PHOTO FAILED on the lens") { (try await self.halo(["lens": true])["rows"] as? [Int])?.count ?? 0 >= 2 }
        try await saveLens("3-photo-failed")
    }

    func testDoublePressPhoto() async throws {
        await connect()
        try await startTalking()
        manager.onButtonDouble = { [unowned self] in Task { await self.session.takePhoto() } }
        _ = try await halo(["button": "double"])
        try await until("photo and text") { (try await self.gemini(["log": true])["texts"] as? [Any])?.count == 1 }
        XCTAssertEqual(photos.count, 1)
        let sent = try await gemini(["log": true])["photos"] as? [Int]
        XCTAssertEqual(sent, photos.map(\.count), "the photo goes with the question")
    }

    func testTextOnlyStillShowsTheWholeAnswer() async throws {
        await connect()
        try await startTalking(voice: false)
        var heard = ""
        session.onOutputTranscript = { heard += $0 }
        _ = try await gemini(["say": "Yes. It opens at nine."])
        try await until("text") { heard == "Yes. It opens at nine." }
        XCTAssertFalse(session.isSpeaking)
        XCTAssertFalse(session.playsRepliesOnGlasses)
        let speaker = try await halo(["state": true])["speaker"] as? Bool
        XCTAssertEqual(speaker, false, "text-only replies opened the glasses' speaker")
        try await until("the answer on the lens") { (try await self.halo(["lens": true])["rows"] as? [Int])?.count == 3 }
    }

    func testHushSilencesTheRestOfTheReply() async throws {
        await connect()
        try await startTalking()
        var text = ""
        session.onOutputTranscript = { text += $0 }
        func more(_ words: String) -> [String: Any] {
            let sound = Data(repeating: 0, count: 48000).base64EncodedString()
            return ["send": ["serverContent": [
                "outputTranscription": ["text": words],
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": sound]]]]
            ]]]
        }
        _ = try await gemini(more("Once upon a time "))
        try await until("speaking") { self.session.isSpeaking }
        session.stopSpeaking()
        _ = try await gemini(more("there was a lighthouse."))   // Gemini has not finished.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(session.isSpeaking, "it started again after Hush")
        XCTAssertEqual(text, "Once upon a time ")
        _ = try await gemini(["send": ["serverContent": ["turnComplete": true]]])
        _ = try await gemini(more("Paris."))
        try await until("the next reply is heard") { self.session.isSpeaking && text.hasSuffix("Paris.") }
    }

    func testSearchIsOffUnlessAskedForAndSuggestionsReachTheApp() async throws {
        func offered() async throws -> [String] {
            let setups = try await gemini(["log": true])["setups"] as? [[String: Any]]
            return (setups?.last?["tools"] as? [[String: Any]] ?? []).flatMap(\.keys)
        }
        await connect()
        try await startTalking()
        let before = try await offered()
        XCTAssertEqual(before, ["functionDeclarations"])
        await session.end()

        var shown: [String] = []
        session.onSearchSuggestions = { shown.append($0) }
        try await session.start(config: GeminiSessionConfig(
            apiKey: "test", systemInstruction: "test", glasses: manager, searchesWeb: true
        ))
        let after = try await offered()
        XCTAssertEqual(after, ["googleSearch", "functionDeclarations"])
        // Google may put them in the message that ends the answer.
        _ = try await gemini(["send": ["serverContent": [
            "groundingMetadata": ["searchEntryPoint": ["renderedContent": "<a>weather</a>"]], "turnComplete": true
        ]]])
        try await until("the suggestions") { shown == ["<a>weather</a>"] }
    }

    func testOneGoodbyeIsEnough() async throws {
        await connect()
        try await startTalking(voice: false)
        _ = try await gemini(["send": ["serverContent": ["outputTranscription": ["text": "Bye, have a good one."]]]])
        _ = try await gemini(["tool": "end_conversation"])
        try await until("the conversation ended", seconds: 6) { self.ended == [.assistant] }
        let results = try await gemini(["log": true])["tool_results"] as? [Any]
        XCTAssertEqual(results?.count, 0, "an answer makes it say goodbye twice")
    }

    func testQuietEndsTheConversation() async throws {
        await connect()
        try await startTalking(silence: 2)
        try await until("ended by silence") { self.ended == [.silence] }
        try await until("microphone off") { (try await self.halo(["state": true])["mic"] as? Bool) == false }
    }

    func testLosingGeminiIsShownAndRecovers() async throws {
        await connect()
        try await startTalking()
        _ = try await gemini(["close": true])
        try await until("a message within 5 seconds", seconds: 5) { self.session.notice != nil }
        try await until("reconnected") { self.session.isConnected && self.session.notice == nil }
        let setups = try await gemini(["log": true])["setups"] as? [[String: Any]]
        XCTAssertEqual(setups?.count, 2)
        XCTAssertEqual((setups?.last?["sessionResumption"] as? [String: Any])?["handle"] as? String, "handle-1")
        XCTAssertTrue(session.isActive)
    }

    func testLosingTheGlassesIsShownAndRecovers() async throws {
        await connect()
        try await startTalking()
        _ = try await halo(["drop": true])
        try await until("a message within 5 seconds", seconds: 5) { self.session.notice != nil }
        try await until("listening again", seconds: 15) { self.session.isListening && self.session.notice == nil }
        try await until("the glasses' microphone back on") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
    }

    func testMuteSurvivesLosingTheGlasses() async throws {
        await connect()
        try await startTalking()
        session.toggleMicrophone()
        try await until("muted") { (try await self.halo(["state": true])["mic"] as? Bool) == false }
        _ = try await halo(["drop": true])
        try await until("noticed the drop", seconds: 5) { self.session.notice != nil }
        try await until("back again", seconds: 15) { self.manager.connectionState == .ready && self.session.notice == nil }
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(session.isListening)
        let mic = try await halo(["state": true])["mic"] as? Bool
        XCTAssertEqual(mic, false)
        session.toggleMicrophone()
        try await until("unmuted") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        XCTAssertTrue(session.isListening)
    }

    func testMutingDropsSoundNotYetSent() async throws {
        await connect()
        try await startTalking()
        _ = try await gemini(["refuse": "wait"])
        _ = try await gemini(["close": true])
        try await until("Gemini gone") { !self.session.isConnected }
        _ = try await halo(["mic": try lc3Sound(frames: 100).lc3.base64EncodedString()])
        try await Task.sleep(for: .milliseconds(700))
        session.toggleMicrophone()
        _ = try await gemini(["refuse": ""])
        try await until("reconnected", seconds: 20) { self.session.isConnected }
        try await Task.sleep(for: .seconds(1))
        let sent = try await gemini(["log": true])["audio_bytes"] as? Int
        XCTAssertEqual(sent, 0)
    }

    func testMutingStopsHeldSoundOnItsWay() async throws {
        await connect()
        try await startTalking()
        _ = try await gemini(["refuse": "wait"])
        _ = try await gemini(["close": true])
        try await until("Gemini gone") { !self.session.isConnected }
        // 12 seconds of speech, as the glasses would deliver it.
        manager.onAudioData?(Data(repeating: 7, count: 384_000))
        session.gemini.onReconnected = { [session, old = session.gemini.onReconnected] in
            old?()
            session?.toggleMicrophone()
        }
        _ = try await gemini(["refuse": ""])
        try await until("reconnected", seconds: 20) { self.session.isConnected }
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(session.isMuted)
        let sent = try await gemini(["log": true])["audio_bytes"] as? Int
        XCTAssertEqual(sent, 0)
    }

    func testMuteChosenWhileTheGlassesAreAway() async throws {
        await connect()
        try await startTalking()
        _ = try await halo(["drop": true])
        try await until("noticed the drop", seconds: 5) { self.session.notice != nil }
        XCTAssertFalse(session.isMuted, "losing the glasses is not muting")
        session.toggleMicrophone()
        XCTAssertTrue(session.isMuted)
        session.toggleMicrophone()
        XCTAssertFalse(session.isMuted)
        try await until("listening again", seconds: 15) { self.session.isListening }
    }

    func testRefusedKeyGivesTheReasonAndCanBeRetried() async throws {
        await connect()
        _ = try await gemini(["refuse": "API key not valid."])
        do {
            try await startTalking()
            XCTFail("should have thrown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("API key not valid"), error.localizedDescription)
        }
        XCTAssertFalse(session.isActive)
        try await until("only the reason on the lens") {
            let rows = try await self.halo(["lens": true])["rows"] as? [Int] ?? []
            return !rows.isEmpty && !rows.contains(32)
        }
        try await saveLens("4-refused")
        _ = try await gemini(["refuse": ""])
        try await startTalking()
    }

    func testLC3MicrophoneReachesGemini() async throws {
        await connect()
        XCTAssertTrue(manager.capabilities.contains(.echoCancelling))
        XCTAssertEqual(manager.firmwareVersion, "0.8.34-emulator")
        XCTAssertNotNil(manager.firmwareAdvice, "the emulator reports a firmware older than 0.8.35")
        try await startTalking()
        try await until("microphone on") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        let state = try await halo(["state": true])
        XCTAssertEqual(state["encoder"] as? String, "lc3")
        XCTAssertEqual(state["aec"] as? Bool, true)
        XCTAssertEqual(state["voice"] as? Bool, true)

        let sound = try lc3Sound(frames: 100)
        XCTAssertEqual(sound.lc3.count, 4000, "an eighth of the PCM")
        _ = try await halo(["mic": sound.lc3.base64EncodedString()])
        try await until("sound reached Gemini") {
            (try await self.gemini(["log": true])["audio_bytes"] as? Int ?? 0) >= 32000 - 640
        }
        try await Task.sleep(for: .milliseconds(500))
        let log = try await gemini(["log": true])
        let bytes = log["audio_bytes"] as? Int ?? 0
        XCTAssertEqual(Double(bytes), 32000, accuracy: 640)
        let energy = (log["audio_energy"] as? NSNumber)?.doubleValue ?? 0
        let heard = (energy / Double(bytes / 2)).squareRoot()
        let said = (sound.pcm.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(sound.pcm.count)).squareRoot()
        XCTAssertEqual(20 * log10(heard / said), 0, accuracy: 3, "heard \(heard) RMS, said \(said)")
    }

    /// The conversation asks for 16 kHz LC3 with the echo canceller; afterwards the
    /// app's own microphone settings are back, so its next `setMicrophoneEnabled`
    /// gets what it asked for and not the conversation's.
    func testEndingPutsTheAppsMicrophoneSettingsBack() async throws {
        await connect()
        manager.haloMicrophoneRate = 8000
        manager.haloMicrophoneCodec = .pcm
        manager.haloMicrophoneEchoCancelling = false
        try await startTalking()
        XCTAssertEqual(manager.haloMicrophoneCodec, .lc3, "the conversation's own settings")
        XCTAssertTrue(manager.haloMicrophoneEchoCancelling)
        XCTAssertEqual(manager.haloMicrophoneRate, 16000)
        await session.end()

        XCTAssertEqual(manager.haloMicrophoneRate, 8000)
        XCTAssertEqual(manager.haloMicrophoneCodec, .pcm)
        XCTAssertFalse(manager.haloMicrophoneEchoCancelling)
        XCTAssertFalse(manager.haloMicrophoneQuiet)
        XCTAssertEqual(manager.microphoneRate, 8000)
        // The conversation's microphone has to be off first, or "on" below is still that one.
        try await until("the conversation's microphone off") { (try await self.halo(["state": true])["mic"] as? Bool) == false }
        try await manager.setMicrophoneEnabled(true)
        try await until("the app's microphone on") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        let mic = try await halo(["state": true])
        XCTAssertEqual(mic["encoder"] as? String, "pcm")
        XCTAssertEqual(mic["aec"] as? Bool, false)
        try await manager.setMicrophoneEnabled(false)
    }

    // MARK: Replies on the glasses' speaker

    private func events() async throws -> [String] { try await halo(["events": true])["events"] as? [String] ?? [] }
    private func speaker() async throws -> [String: Any] { try await halo(["speaker": true]) }
    private func played() async throws -> Data {
        Data(base64Encoded: try await speaker()["received"] as? String ?? "") ?? Data()
    }
    private func speakerWrites() async throws -> [Int] { try await speaker()["writes"] as? [Int] ?? [] }
    /// `count` words, 1/3 s of sound each.
    private func words(_ count: Int) -> String { (1...count).map { "word\($0)" }.joined(separator: " ") }

    func testRepliesPlayOnTheGlassesSpeaker() async throws {
        await connect()
        try await startTalking()
        XCTAssertTrue(session.playsRepliesOnGlasses)
        try await until("speaker open") { (try await self.halo(["state": true])["speaker"] as? Bool) == true }
        try await Task.sleep(for: .milliseconds(1200))   // the listening cue and its closing silence
        _ = try await halo(["speaker_reset": true])

        _ = try await gemini(["say": words(6)])   // 2 s
        try await until("speaking") { self.session.isSpeaking }
        try await until("a second of the reply played") { try await self.played().count >= 100 * 40 }
        try await until("the reply finished", seconds: 10) { !self.session.isSpeaking }

        let writes = try await speakerWrites()
        XCTAssertFalse(writes.isEmpty)
        XCTAssertTrue(writes.allSatisfy { $0 % 40 == 0 && $0 <= 182 }, "writes \(Set(writes))")
        let sound = try await played()
        XCTAssertEqual(sound.count % 40, 0)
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
    }

    func testMicStartsBeforeTheSpeakerIsArmed() async throws {
        await connect()
        let before = try await events().count
        let starting = Task { try await self.startTalking() }
        try await until("microphone on") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        // Straight after the press, while the speaker opens and Gemini connects.
        _ = try await halo(["mic": try lc3Sound(frames: 100).lc3.base64EncodedString()])
        try await starting.value
        let seen = Array(try await events().dropFirst(before))
        let mic = try XCTUnwrap(seen.firstIndex(of: "mic_start"), "\(seen)")
        let speaker = try XCTUnwrap(seen.firstIndex(of: "speaker_start"), "\(seen)")
        XCTAssertLessThan(mic, speaker, "the speaker was opened before the microphone: \(seen)")
        try await until("the first words reached Gemini") {
            (try await self.gemini(["log": true])["audio_bytes"] as? Int ?? 0) >= 32000 - 640
        }
    }

    func testTalkingOverTheGlassesReplyInterruptsIt() async throws {
        await connect()
        try await startTalking()
        XCTAssertTrue(session.playsRepliesOnGlasses)
        _ = try await gemini(["say": words(12)])   // 4 s
        try await until("speaking") { self.session.isSpeaking }
        let heardBefore = try await gemini(["log": true])["audio_bytes"] as? Int ?? 0
        _ = try await halo(["mic": try lc3Sound(frames: 100).lc3.base64EncodedString()])
        try await until("the user's voice reached Gemini during the reply") {
            (try await self.gemini(["log": true])["audio_bytes"] as? Int ?? 0) > heardBefore + 16000
        }
        XCTAssertTrue(session.isSpeaking, "the reply ended before the user talked over it")

        let stops = try await events().filter { $0 == "speaker_stop" }.count
        _ = try await gemini(["send": ["serverContent": ["interrupted": true]]])
        try await until("quiet") { !self.session.isSpeaking }
        try await until("the glasses flushed their speaker") {
            try await self.events().filter { $0 == "speaker_stop" }.count > stops
        }
        let open = try await halo(["state": true])["speaker"] as? Bool
        XCTAssertEqual(open, true, "a flush keeps the stream open")
        try await Task.sleep(for: .milliseconds(200))
        let writes = try await speakerWrites().count
        try await Task.sleep(for: .milliseconds(500))
        let later = try await speakerWrites().count
        XCTAssertEqual(later, writes, "the old reply kept going after the interruption")
    }

    func testHushFlushesTheGlassesSpeaker() async throws {
        await connect()
        try await startTalking()
        _ = try await gemini(["say": words(12)])
        try await until("speaking") { self.session.isSpeaking }
        let stops = try await events().filter { $0 == "speaker_stop" }.count
        session.stopSpeaking()
        XCTAssertFalse(session.isSpeaking)
        try await until("the glasses flushed their speaker") {
            try await self.events().filter { $0 == "speaker_stop" }.count > stops
        }
        try await Task.sleep(for: .milliseconds(200))
        let writes = try await speakerWrites().count
        try await Task.sleep(for: .milliseconds(500))
        let later = try await speakerWrites().count
        XCTAssertEqual(later, writes, "the reply kept playing after Hush")
        XCTAssertFalse(session.isSpeaking)
    }

    func testSpeakerComesBackAfterALinkDrop() async throws {
        await connect()
        try await startTalking()
        let opened = try await events().filter { $0 == "speaker_start" }.count
        _ = try await halo(["drop": true])
        try await until("noticed the drop", seconds: 5) { self.session.notice != nil }
        try await until("listening again", seconds: 15) { self.session.isListening && self.session.notice == nil }
        try await until("a new speaker stream") {
            let started = try await self.events().filter { $0 == "speaker_start" }.count
            let streaming = try await self.halo(["state": true])["speaker"] as? Bool
            return started > opened && streaming == true && self.manager.speaker.isArmed
        }
        XCTAssertTrue(session.playsRepliesOnGlasses, "replies moved to the iPhone for good")
        try await Task.sleep(for: .milliseconds(1200))
        _ = try await halo(["speaker_reset": true])
        _ = try await gemini(["say": words(3)])
        try await until("the next reply reached the glasses") { try await self.played().count >= 50 * 40 }
    }

    func testModelPhotoWaitsForAPauseInTheReply() async throws {
        await connect()
        try await startTalking()
        _ = try await gemini(["say": words(15)])   // 5 s, longer than the 2.5 s limit
        try await until("speaking") { self.session.isSpeaking }
        let asked = Date()
        _ = try await gemini(["tool": "look"])
        try await until("photo reached Gemini", seconds: 15) {
            (try await self.gemini(["log": true])["tool_results"] as? [Any])?.count == 1
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(asked), 2.4, "the photo did not wait for the reply")
        XCTAssertEqual(photos.count, 1)
    }

    // MARK: Standby

    func testIdleStandbyThenSoundWakeStartsListening() async throws {
        await connect()
        var woke: [HaloWakeSource] = []
        manager.onWake = { woke.append($0) }
        manager.standbyPolicy = HaloStandbyPolicy(idleAfter: .seconds(5))   // the shortest
        try await startTalking()
        try await Task.sleep(for: .seconds(1))
        let state = try await halo(["state": true])
        XCTAssertEqual(state["standby"] as? Bool, false, "asleep during a conversation")
        await session.end()

        // The glasses count the idle time themselves: nothing on the phone does.
        let ended = Date()
        try await until("the glasses went to standby", seconds: 12) {
            (try await self.halo(["state": true])["standby"] as? Bool) == true
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(ended), 4.5)
        try await until("the phone heard") { self.manager.powerState == .standby }

        try await Task.sleep(for: .milliseconds(1100))   // sooner is the microphone settling
        let mark = try await events().count
        _ = try await halo(["aad": 95])
        try await until("woke for a voice") { woke == [.sound] }
        XCTAssertEqual(manager.powerState, .awake)
        try await until("listening since the wake") { (try await self.halo(["state": true])["mic"] as? Bool) == true }
        XCTAssertTrue(manager.micStartedByGlasses)

        let before = try await gemini(["log": true])["audio_bytes"] as? Int ?? 0
        _ = try await halo(["mic": try lc3Sound(frames: 100).lc3.base64EncodedString()])   // said straight after the wake
        try await Task.sleep(for: .milliseconds(500))
        try await session.start(config: GeminiSessionConfig(
            apiKey: "test", systemInstruction: "test", glasses: manager, endsWithoutSpeechAfter: 30
        ))
        try await until("the words said after the wake reached Gemini") {
            (try await self.gemini(["log": true])["audio_bytes"] as? Int ?? 0) >= before + 32000 - 640
        }
        XCTAssertFalse(manager.micStartedByGlasses)
        let mic = try await events().dropFirst(mark).filter { $0.hasPrefix("mic") }
        XCTAssertEqual(mic, ["mic_start"], "the conversation kept the microphone the wake started")
    }

    func testNoGlassesUsesTheIPhone() async throws {
        // Glasses configured but not connected.
        do {
            try await session.start(config: GeminiSessionConfig(apiKey: "test", systemInstruction: "test", glasses: manager))
        } catch GeminiSessionError.microphonePermissionDenied {
            // xctest on the simulator cannot be given the microphone. That it asked for
            // the iPhone's, and touched neither the glasses nor Gemini, is the check.
            XCTAssertFalse(session.isActive)
            XCTAssertFalse(session.usesGlasses)
            let setups = try await gemini(["log": true])["setups"] as? [Any]
            XCTAssertEqual(setups?.count, 0)
            return
        }
        XCTAssertTrue(session.isConnected)
        XCTAssertFalse(session.usesGlasses)
        XCTAssertFalse(session.playsRepliesOnGlasses)
    }

    func testNoSpeechEndsQuietly() async throws {
        await connect()
        try await session.start(config: GeminiSessionConfig(
            apiKey: "test", systemInstruction: "test", glasses: manager, endsWithoutSpeechAfter: 1
        ))
        try await until("ended", seconds: 5) { self.ended == [.noSpeech] }
        try await until("lens dark") { (try await self.halo(["lens": true])["lit"] as? Int) == 0 }
        try await until("microphone off") { (try await self.halo(["state": true])["mic"] as? Bool) == false }
        XCTAssertFalse(manager.keepsAwake)
    }
}
