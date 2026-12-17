import BrilliantKit
import AVFoundation
import Foundation
import Network
import Observation

/// Configuration for one conversation. Pass it to `VoiceSession.start(config:)`.
public struct VoiceSessionConfig {
    /// The Gemini API key. Sent in a request header, never in the address.
    public var apiKey: String
    /// The voice Gemini speaks with.
    public var voice: GeminiVoice
    /// Instructions for the model, sent each time Gemini connects.
    public var systemInstruction: String
    /// Gemini Live model; nil uses the client default.
    public var model: String?
    /// The app's glasses. Used when they are ready; otherwise the iPhone's
    /// microphone and speaker are used.
    public var glasses: BrilliantManager?
    /// The app's own tools, on top of the built-in ones.
    public var functionDeclarations: [[String: Any]]
    /// Lets Gemini use Google Search. Google charges for it past a free allowance, and
    /// requires the app to show what `VoiceSession.onSearchSuggestions` gives it.
    public var searchesWeb: Bool
    /// When false, replies are text only.
    public var speaksReplies: Bool
    /// Where spoken replies play. `.automatic` uses the glasses' own speaker when
    /// they have one with echo cancelling, so the user can talk over a reply.
    public var replyOutput: ReplyOutput
    /// The conversation ends by itself after this much quiet.
    public var silenceLimit: TimeInterval
    /// When set, the conversation ends quietly (`.noSpeech`) if nobody has said
    /// anything this long after Gemini connected, as after a sound woke the glasses
    /// and it was not someone talking to them.
    public var endsWithoutSpeechAfter: TimeInterval?

    /// Makes a configuration. Only `apiKey` and `systemInstruction` are required;
    /// the rest have the defaults shown.
    public init(
        apiKey: String,
        voice: GeminiVoice = .aoede,
        systemInstruction: String,
        model: String? = nil,
        glasses: BrilliantManager? = nil,
        functionDeclarations: [[String: Any]] = [],
        searchesWeb: Bool = false,
        speaksReplies: Bool = true,
        replyOutput: ReplyOutput = .automatic,
        silenceLimit: TimeInterval = 60,
        endsWithoutSpeechAfter: TimeInterval? = nil
    ) {
        self.apiKey = apiKey
        self.voice = voice
        self.systemInstruction = systemInstruction
        self.model = model
        self.glasses = glasses
        self.functionDeclarations = functionDeclarations
        self.searchesWeb = searchesWeb
        self.speaksReplies = speaksReplies
        self.replyOutput = replyOutput
        self.silenceLimit = silenceLimit
        self.endsWithoutSpeechAfter = endsWithoutSpeechAfter
    }
}

/// Why a conversation ended. Passed to `VoiceSession.onEnd`.
public enum VoiceSessionEnd: Equatable, Sendable {
    /// The app called `end()` (the default reason).
    case user
    /// The user said they were done and the model understood.
    case assistant
    /// Nothing happened for `silenceLimit` seconds.
    case silence
    /// Nobody spoke within `endsWithoutSpeechAfter`. Ends quietly, with nothing on the lens.
    case noSpeech
    /// Something went wrong. The text is for the user; its first sentence is
    /// shown on Halo's lens for 5 seconds.
    case failed(String)
}

/// One spoken conversation with Gemini, through the glasses or the iPhone.
///
/// Nothing is recorded or sent outside `start` and `end`. The model decides
/// when to look through the camera and when the conversation is over, by
/// calling tools; this code never matches words.
///
/// It is `@MainActor` and `@Observable`, and every callback runs on the main actor.
///
/// It takes over some callbacks. Its `gemini` client's callbacks are set when the
/// session is made (all but `onTextReceived`); do not replace them. While a
/// conversation uses the glasses it also sets the manager's `onAudioData`,
/// `onMicrophoneLost`, `keepsAwake` and microphone settings, and the speaker's
/// `onDrained` and `onFailed`. `end` puts back the callbacks, `keepsAwake` and
/// `haloMicrophoneQuiet`, but `haloMicrophoneRate`, `haloMicrophoneCodec` and
/// `haloMicrophoneEchoCancelling` keep the conversation's values: set them again
/// before using the glasses' microphone yourself. See `start(config:)`.
@MainActor
@Observable
public final class VoiceSession {
    /// A conversation is running: from `start` until it ends.
    public private(set) var isActive = false
    /// Gemini is connected. Sound from before that is kept and sent once it is.
    public private(set) var isConnected = false
    /// The user's choice, kept while the glasses come and go. Use it to label a mute button.
    public private(set) var isMuted = false
    /// The microphone is on and its sound goes to Gemini.
    public private(set) var isListening = false
    /// A reply is playing, on the glasses or the iPhone.
    public private(set) var isSpeaking = false
    /// A photo is on its way from the glasses.
    public private(set) var isTakingPhoto = false
    /// This conversation uses the glasses' microphone and camera. Decided at
    /// `start`: true only if the configured glasses were `.ready` then.
    public private(set) var usesGlasses = false
    /// Replies play through the glasses' speaker, not the iPhone.
    public var playsRepliesOnGlasses: Bool { replyRoute == .glasses }
    /// A plain message about something going wrong right now.
    public private(set) var notice: String?

    /// A line of the session's log, in plain words, for a debug screen.
    /// Gemini's own log lines come here too, starting "Gemini: ".
    public var onEvent: ((String) -> Void)?
    /// Pieces of what the user said, as Gemini transcribes them. Each call adds
    /// to the last; it is not the whole sentence.
    public var onInputTranscript: ((String) -> Void)?
    /// Pieces of Gemini's reply as text, as they arrive. Each call adds to the
    /// last. Not called for the part of a reply cut off by `stopSpeaking()`.
    public var onOutputTranscript: ((String) -> Void)?
    /// HTML from Google to show, unchanged, with an answer that used search.
    public var onSearchSuggestions: ((String) -> Void)?
    /// Calls to the app's own tools. Reply with `gemini.sendToolResponse`.
    public var onToolCall: (([GeminiToolCall]) -> Void)?
    /// Each photo taken in this conversation, as JPEG: when the model looked,
    /// and when the app called `takePhoto()`.
    public var onPhoto: ((Data) -> Void)?
    /// The conversation ended, and why. Called last, after the microphone is off
    /// and Gemini is disconnected.
    public var onEnd: ((VoiceSessionEnd) -> Void)?

    /// The Gemini connection. Use it to answer `onToolCall` with
    /// `sendToolResponse`. The session sets its callbacks; do not replace them.
    public let gemini = GeminiRealtimeClient()

    /// The built-in tool the model calls to take a photo. Offered only when the
    /// conversation uses the glasses. Do not give an app tool this name.
    public static let lookTool = "look"
    /// The built-in tool the model calls to end the conversation. Do not give
    /// an app tool this name.
    public static let endTool = "end_conversation"

    private let audio = SessionAudio()
    private var config: VoiceSessionConfig?
    private var glasses: BrilliantManager?
    private var loop: Task<Void, Never>?
    private var network: NWPathMonitor?
    private var offline = false
    /// Goes up with every start and end, so late work from an old conversation is ignored.
    private var sessionID = 0

    private var heldSound: Task<Void, Never>?
    private var replyRoute: ReplyRoute = .phone
    private var microphoneRate = 16000
    private var unsentAudio = Data()
    private let unsentLimit = 16000 * 2 * 15   // 15 seconds
    private var photoTask: Task<Data, Error>?

    private var lastActivity = Date()
    /// Gemini keeps sending a reply after Hush. The rest of it is dropped.
    private var isHushed = false
    private var replyIsArriving = false
    private var endAfterReply = false
    private var endRequestedAt = Date()
    /// The latest words of the reply to what the user last said. Nil until there are some.
    private var repliedAt: Date?
    private var glassesLostAt: Date?
    /// When Gemini first connected in this conversation, and whether the user has said anything.
    private var connectedAt: Date?
    private var heardSpeech = false

    private var pager = LensPager()
    private var lensMessage: (text: String, until: Date)?
    private var lensRows: [LensRow]?

    /// Makes a session. Nothing starts until `start(config:)`.
    /// Sets the callbacks of `gemini`.
    public init() {
        gemini.resumesSessions = true
        gemini.onEvent = { [weak self] in self?.log("Gemini: \($0)") }
        gemini.onAudioReady = { [weak self] in self?.playReply() }
        gemini.onInputTranscript = { [weak self] in self?.heardUser($0) }
        gemini.onOutputTranscript = { [weak self] in self?.gotReply($0) }
        gemini.onSearchSuggestions = { [weak self] in
            guard let self, self.isActive else { return }
            self.onSearchSuggestions?($0)
        }
        gemini.onTurnComplete = { [weak self] in
            self?.replyIsArriving = false
            self?.isHushed = false
            self?.pager.finish()
        }
        gemini.onInterrupted = { [weak self] in
            self?.replyIsArriving = false
            self?.stopSpeaking()
        }
        gemini.onToolCall = { [weak self] in self?.handle($0) }
        gemini.onConnectionLost = { [weak self] in
            self?.isConnected = false
            self?.replyIsArriving = false
            self?.stopSpeaking()
            self?.warn("Connection lost. Trying again.")
        }
        gemini.onReconnected = { [weak self] in self?.connected() }
        gemini.onGaveUp = { [weak self] in
            Task { await self?.end(.failed("Could not reach Gemini again.")) }
        }
        audio.onMicrophone = { [weak self] in self?.heard($0) }
        audio.onPlaybackFinished = { [weak self] in
            self?.isSpeaking = false
            self?.lastActivity = Date()
        }
        audio.onLog = { [weak self] in self?.log($0) }
    }

    // MARK: - Start and end

    /// Starts a conversation: opens the microphone, then connects to Gemini.
    ///
    /// Uses `config.glasses` if they are `.ready` now; otherwise the iPhone's
    /// microphone and speaker, asking for microphone permission if needed. Does
    /// nothing if a conversation is already running. Returns once Gemini is
    /// connected, or early if `end` is called meanwhile.
    ///
    /// When it uses the glasses it sets `glasses.onAudioData` and
    /// `glasses.onMicrophoneLost`, replacing any handlers your app set, and
    /// `end` sets both to nil. It also sets `keepsAwake` and the
    /// `haloMicrophone…` settings, and `glasses.speaker.onDrained` and `onFailed`.
    ///
    /// Throws `VoiceSessionError.microphonePermissionDenied`, or the error that
    /// stopped the microphone or Gemini from starting. When it throws, the
    /// conversation has already ended with `.failed` and `onEnd` was called.
    public func start(config: VoiceSessionConfig) async throws {
        guard !isActive else { return }
        isActive = true   // Set before any await, so a second press cannot start another.
        sessionID += 1
        let id = sessionID

        self.config = config
        notice = nil
        lastActivity = Date()
        endAfterReply = false
        isHushed = false
        replyIsArriving = false
        repliedAt = nil
        glassesLostAt = nil
        connectedAt = nil
        heardSpeech = false
        isMuted = false
        unsentAudio = Data()
        pager = LensPager()
        pager.wordsPerSecond = config.speaksReplies ? 3 : 4
        lensMessage = nil
        lensRows = nil

        glasses = config.glasses?.connectionState == .ready ? config.glasses : nil
        usesGlasses = glasses != nil
        replyRoute = glasses.map { route(for: $0, config) } ?? .phone
        watchNetwork()

        do {
            if let glasses {
                // Held off while the conversation runs.
                glasses.keepsAwake = true
                // A voice that woke the glasses has been recorded since the wake.
                let wokeListening = glasses.micStartedByGlasses
                unsentAudio = glasses.takeWakeAudio()
                // The microphone first, so nothing said while the speaker opens is lost.
                try await startGlassesMicrophone(glasses)
                guard isActive, sessionID == id else { return }
                startLoop()
                // Without sound the reply is still on the lens, so carry on.
                if config.speaksReplies {
                    // Also with the glasses' speaker: the iPhone is the fallback, and a
                    // running engine keeps the app going while the phone is locked.
                    do {
                        try audio.start(microphone: false, keepAlive: replyRoute == .glasses)
                    } catch {
                        log("No sound: \(error.localizedDescription)")
                    }
                    // The glasses already played their tone when they started listening.
                    await openGlassesSpeaker(glasses, cue: !wokeListening)
                }
            } else {
                guard await requestMicrophonePermission() else { throw VoiceSessionError.microphonePermissionDenied }
                guard isActive, sessionID == id else { return }
                try audio.start(microphone: true)
                isListening = !isMuted
                audio.tone()
                startLoop()
            }
            guard isActive, sessionID == id else { return }

            gemini.model = config.model ?? GeminiRealtimeClient.defaultModel
            gemini.functionDeclarations = tools(for: config)
            gemini.searchesWeb = config.searchesWeb
            try await gemini.connect(
                apiKey: config.apiKey, voice: config.voice, systemInstruction: config.systemInstruction
            )
        } catch {
            guard isActive, sessionID == id else { return }   // Ended while connecting.
            let reason = offline ? "No internet connection." : error.localizedDescription
            await end(.failed(reason))
            throw error
        }
        guard isActive, sessionID == id else { return }
        connected()
    }

    /// Ends the conversation. Does nothing if none is running.
    ///
    /// Turns the microphone off first, closes the glasses' speaker stream and
    /// clears the lens (a `.failed` reason shows its first sentence for 5 seconds),
    /// disconnects Gemini, then calls `onEnd` with `reason`. Sets the glasses'
    /// `onAudioData`, `onMicrophoneLost`, `speaker.onDrained` and
    /// `speaker.onFailed` to nil, and `keepsAwake` back to false.
    public func end(_ reason: VoiceSessionEnd = .user) async {
        guard isActive else { return }
        isActive = false
        sessionID += 1
        log("Conversation ended: \(reason)")

        loop?.cancel()
        loop = nil
        network?.cancel()
        network = nil
        photoTask?.cancel()
        photoTask = nil
        heldSound?.cancel()
        heldSound = nil
        isListening = false
        isTakingPhoto = false
        isSpeaking = false
        isConnected = false
        unsentAudio = Data()
        audio.stop()

        let glasses = self.glasses
        self.glasses = nil
        glasses?.onAudioData = nil
        glasses?.onMicrophoneLost = nil
        glasses?.speaker.onDrained = nil
        glasses?.speaker.onFailed = nil
        glasses?.haloMicrophoneQuiet = false
        replyRoute = .phone
        usesGlasses = false
        config = nil
        notice = nil

        // The microphone goes off before anything that could take time.
        if let glasses, glasses.connectionState == .ready {
            try? await glasses.setMicrophoneEnabled(false)
            await glasses.speaker.disarm()
            if case .failed(let text) = reason {
                // The phone has the whole story; the lens has room for one sentence.
                let short = text.components(separatedBy: ". ")[0]
                try? await glasses.show(LensLayout.message(short, color: .amber))
                let id = sessionID
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    if sessionID == id { try? await glasses.clearDisplay() }
                }
            } else {
                try? await glasses.clearDisplay()
            }
        }
        // The glasses may sleep again once idle (after the microphone went off).
        if !isActive { glasses?.keepsAwake = false }   // unless a new conversation already began
        await gemini.disconnect()
        onEnd?(reason)
    }

    private func connected() {
        isConnected = true
        if connectedAt == nil { connectedAt = Date() }
        notice = nil
        lensMessage = nil
        lastActivity = Date()
        let held = unsentAudio
        unsentAudio = Data()
        guard !held.isEmpty else { return }
        heldSound = Task {
            // Small pieces, the way live sound arrives.
            var rest = held[...]
            while !rest.isEmpty, !Task.isCancelled {
                try? await gemini.sendAudio(Data(rest.prefix(6400)))
                rest = rest.dropFirst(6400)
            }
        }
    }

    private func tools(for config: VoiceSessionConfig) -> [[String: Any]] {
        var tools = config.functionDeclarations
        if usesGlasses {
            tools.append(GeminiRealtimeClient.functionDeclaration(
                name: Self.lookTool,
                description: "Take one photo with the camera in the user's glasses, to see what they are looking at. "
                    + "Call this whenever answering needs you to see something in front of them. "
                    + "The photo comes with the result."
            ))
        }
        tools.append(GeminiRealtimeClient.functionDeclaration(
            name: Self.endTool,
            description: "End the conversation and turn the microphone off. "
                + "Call this when the user makes it clear they are finished talking to you."
        ))
        return tools
    }

    // MARK: - Listening

    private func startGlassesMicrophone(_ glasses: BrilliantManager) async throws {
        glasses.haloMicrophoneRate = 16000
        // Firmware with an echo canceller gets the compressed microphone, with the
        // canceller on; older firmware stays on 16 kHz PCM.
        let cancelsEcho = glasses.capabilities.contains(.echoCancelling)
        glasses.haloMicrophoneCodec = cancelsEcho ? .lc3 : .pcm
        glasses.haloMicrophoneEchoCancelling = cancelsEcho
        // The glasses' start tone cannot play once their speaker stream is open, so
        // the phone plays its own cue through that stream instead.
        glasses.haloMicrophoneQuiet = replyRoute == .glasses
        microphoneRate = glasses.microphoneRate
        glasses.onAudioData = { [weak self] data in
            guard let self else { return }
            self.heard(self.microphoneRate == 8000 ? AudioUpsampler.upsample8kTo16k(data) : data)
        }
        glasses.onMicrophoneLost = { [weak self] _ in
            Task { await self?.end(.failed("Another app took the glasses' microphone.")) }
        }
        guard !isMuted else { return }
        let id = sessionID
        try await glasses.setMicrophoneEnabled(true)
        guard isActive, sessionID == id else { return }
        if isMuted { try await glasses.setMicrophoneEnabled(false) } else { isListening = true }   // Muted meanwhile.
    }

    private func heard(_ pcm: Data) {
        guard isActive, isListening else { return }
        // The glasses would hear the reply from the iPhone's speaker and answer it.
        // Their own speaker is cancelled by the glasses, so the user can talk over it.
        if ReplyRoute.holdsMicrophone(
            route: replyRoute, isSpeaking: isSpeaking, phonePlaying: audio.isPlaying,
            phoneIsLoud: audio.isLoud, phoneCancelsEcho: audio.cancelsEcho
        ) { return }
        guard isConnected else {
            unsentAudio.append(pcm)
            if unsentAudio.count > unsentLimit {
                unsentAudio = Data(unsentAudio.suffix(unsentLimit))
            }
            return
        }
        Task { try? await gemini.sendAudio(pcm) }
    }

    /// Mutes or unmutes without ending the conversation.
    public func toggleMicrophone() {
        guard isActive else { return }
        isMuted.toggle()
        isListening = !isMuted && glassesLostAt == nil
        if isMuted {
            unsentAudio = Data()
            heldSound?.cancel()
        }
        lastActivity = Date()
        if let glasses {
            let on = isListening
            Task { try? await glasses.setMicrophoneEnabled(on) }
        }
    }

    /// Asks iOS for the iPhone microphone if the user has not answered yet.
    /// Returns whether it is allowed. `start` calls this when it uses the iPhone.
    public func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .undetermined: return await AVAudioApplication.requestRecordPermission()
        default: return false
        }
    }

    private func heardUser(_ text: String) {
        lastActivity = Date()
        heardSpeech = true
        if pager.isFinished { pager.clear() }
        if !endAfterReply { repliedAt = nil }
        onInputTranscript?(text)
    }

    // MARK: - Replying

    private func gotReply(_ text: String) {
        replyIsArriving = true
        lastActivity = Date()
        guard !isHushed else { return }
        repliedAt = lastActivity
        if usesGlasses { pager.add(text) }
        onOutputTranscript?(text)
    }

    private func playReply() {
        replyIsArriving = true
        while let chunk = gemini.getResponseAudioChunk() {
            guard !isHushed, config?.speaksReplies == true else { continue }
            if let glasses, ReplyRoute.chunkTarget(
                route: replyRoute, speakerArmed: glasses.speaker.isArmed, phonePlaying: audio.isPlaying
            ) == .glasses {
                glasses.speaker.play(chunk)
                isSpeaking = glasses.speaker.isSpeaking
            } else if audio.isRunning {
                // Also while the glasses are away or their speaker is opening again,
                // and until the iPhone has played what it already holds.
                audio.play(chunk)
                isSpeaking = audio.isPlaying
            }
        }
        lastActivity = Date()
    }

    /// Cuts the current reply short.
    public func stopSpeaking() {
        isHushed = replyIsArriving
        gemini.stopResponseAudio()
        audio.stopPlaying()
        glasses?.speaker.interrupt()
        isSpeaking = false
        pager.clear()
    }

    // MARK: - The glasses' speaker

    private func route(for glasses: BrilliantManager, _ config: VoiceSessionConfig) -> ReplyRoute {
        ReplyRoute.resolve(
            output: config.replyOutput, speaksReplies: config.speaksReplies,
            hasSpeaker: glasses.hasSpeaker, caps: glasses.capabilities
        )
    }

    /// Opens the glasses' speaker stream and plays the listening cue through it.
    /// When it cannot open, replies and the cue go to the iPhone.
    private func openGlassesSpeaker(_ glasses: BrilliantManager, cue: Bool = true) async {
        guard replyRoute == .glasses else { return }
        let id = sessionID
        glasses.speaker.onDrained = { [weak self] in self?.speakerDrained() }
        glasses.speaker.onFailed = { [weak self] in self?.speakerFailed($0) }
        do {
            try await glasses.speaker.arm(.init())
        } catch {
            guard isActive, sessionID == id else { return }
            speakerFailed(error.localizedDescription)
        }
        guard isActive, sessionID == id else {
            // Ended while it opened: end() may already have closed it.
            if glasses.connectionState == .ready, glasses.speaker.isArmed { await glasses.speaker.disarm() }
            return
        }
        guard !isMuted, cue else { return }
        if replyRoute == .glasses {
            glasses.speaker.playCue(.listening)
        } else if audio.isRunning {
            audio.tone()   // The glasses were asked not to play their own.
        }
    }

    private func speakerDrained() {
        guard isActive, replyRoute == .glasses else { return }
        isSpeaking = false
        lastActivity = Date()
    }

    /// The glasses' speaker failed, or its stream ended mid-reply: the iPhone takes
    /// over, starting with what the glasses had not played yet.
    private func speakerFailed(_ reason: String) {
        let rest = glasses?.speaker.takeUnplayed() ?? Data()
        guard isActive, replyRoute == .glasses else { return }
        log("Glasses speaker: \(reason) Replies play on the iPhone.")
        replyRoute = .phone
        if !rest.isEmpty, !isHushed, config?.speaksReplies == true, audio.isRunning { audio.play(rest) }
        isSpeaking = audio.isPlaying
        lastActivity = Date()
    }

    // MARK: - Tools

    private func handle(_ calls: [GeminiToolCall]) {
        lastActivity = Date()
        var forApp: [GeminiToolCall] = []
        for call in calls {
            switch call.name {
            case Self.lookTool:
                Task { await answerLook(call) }
            case Self.endTool:
                endAfterReply = true
                endRequestedAt = Date()
                // After a goodbye, an answer to this would only make it say goodbye again.
                if repliedAt == nil {
                    Task { try? await gemini.sendToolResponse(id: call.id, name: call.name, result: ["status": "ending"]) }
                }
            default:
                forApp.append(call)
            }
        }
        if !forApp.isEmpty { onToolCall?(forApp) }
    }

    private func answerLook(_ call: GeminiToolCall) async {
        let id = sessionID
        let result: [String: Any]
        var photo: Data?
        do {
            // Waits for a pause in the reply, so the picture is taken between words.
            photo = try await photograph(waitForSpeechGap: true)
            guard sessionID == id else { return }
            result = ["status": "Here is the photo. Answer from what it shows."]
        } catch {
            guard sessionID == id else { return }
            log("Photo failed: \(error.localizedDescription)")
            flash("PHOTO FAILED")
            result = ["error": "\(error.localizedDescription) You did not see anything. Tell the user the photo failed. Do not guess what is there."]
        }
        try? await gemini.sendToolResponse(id: call.id, name: call.name, result: result, photo: photo)
    }

    /// Takes a photo because the user asked with the button, and tells Gemini about it.
    public func takePhoto() async {
        guard isActive, usesGlasses else { return }
        let id = sessionID
        lastActivity = Date()
        do {
            let photo = try await photograph()
            guard sessionID == id else { return }
            try await gemini.ask(about: photo, "I just took this photo of what I'm looking at. Tell me about it, or use it for what we were discussing.")
        } catch {
            guard sessionID == id else { return }
            log("Photo failed: \(error.localizedDescription)")
            flash("PHOTO FAILED")
            notice = error.localizedDescription
        }
    }

    /// Two requests at once share one photo. A double press does not wait for
    /// a pause in the reply: it takes the picture straight away.
    private func photograph(waitForSpeechGap: Bool = false) async throws -> Data {
        if let photoTask { return try await photoTask.value }
        guard let glasses else { throw BrilliantError.notConnected }
        let id = sessionID
        isTakingPhoto = true
        let task = Task { try await glasses.takePhoto(waitForSpeechGap: waitForSpeechGap) }
        photoTask = task
        defer {
            if sessionID == id {
                photoTask = nil
                isTakingPhoto = false
                lastActivity = Date()
            }
        }
        let photo = try await task.value
        if sessionID == id { onPhoto?(photo) }
        return photo
    }

    // MARK: - Several times a second

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func tick() async {
        guard isActive, let config else { return }
        let now = Date()
        // An unanswered tool call can leave the goodbye without its turn-complete.
        if endAfterReply, let repliedAt, now.timeIntervalSince(repliedAt) > 1.5 { pager.finish() }
        // Moves on even when there is no lens to draw, because an unfinished
        // reply keeps the conversation, and the microphone, open.
        _ = pager.rows(at: now)
        if isSpeaking || isTakingPhoto || !(pager.isEmpty || pager.isFinished) { lastActivity = now }

        if endAfterReply, !isSpeaking, pager.isEmpty || pager.isFinished,
           now.timeIntervalSince(lastActivity) > 1.5, now.timeIntervalSince(endRequestedAt) > 2 {
            await end(.assistant)
            return
        }
        if now.timeIntervalSince(lastActivity) > config.silenceLimit {
            await end(.silence)
            return
        }
        if let limit = config.endsWithoutSpeechAfter, !heardSpeech, let connectedAt,
           !isSpeaking, !replyIsArriving, now.timeIntervalSince(connectedAt) > limit {
            await end(.noSpeech)
            return
        }
        if !isConnected, notice == nil, now.timeIntervalSince(lastActivity) > 4 {
            warn("Still connecting.")
        }
        await followGlasses(now)
        await drawLens(now)
    }

    private func followGlasses(_ now: Date) async {
        guard let glasses = config?.glasses, usesGlasses else { return }
        if glasses.connectionState != .ready {
            if glassesLostAt == nil {
                glassesLostAt = now
                isListening = false
                notice = "The glasses disconnected. Reconnecting."
                log("Glasses lost")
            } else if now.timeIntervalSince(glassesLostAt!) > 30 {
                await end(.failed("The glasses did not come back."))
            }
        } else if glassesLostAt != nil, let config {
            glassesLostAt = nil
            lensRows = nil
            lastActivity = now
            // The glasses' program started again, so their speaker stream is gone:
            // open a new one, or the rest of the conversation would play on the iPhone.
            replyRoute = route(for: glasses, config)
            do {
                try await startGlassesMicrophone(glasses)
                notice = nil
            } catch {
                log("Microphone did not restart: \(error.localizedDescription)")
                glassesLostAt = now
                return
            }
            if config.speaksReplies { await openGlassesSpeaker(glasses) }
        }
    }

    private func drawLens(_ now: Date) async {
        guard let glasses, glasses.connectionState == .ready, glasses.isHalo else { return }
        let rows = lens(at: now)
        guard rows != lensRows else { return }
        do {
            try await glasses.show(rows)
            lensRows = rows
        } catch {
            log("Lens: \(error.localizedDescription)")
        }
    }

    func lens(at now: Date) -> [LensRow] {
        var rows: [LensRow] = []
        if isTakingPhoto {
            rows.append(LensLayout.status("PHOTO", color: .amber))
        } else if isListening {
            rows.append(LensLayout.status("LISTENING", color: .blue))
        } else {
            rows.append(LensLayout.status("MIC OFF", color: .grey))
        }
        let reply = pager.rows(at: now)
        if let message = lensMessage, message.until > now {
            rows += LensLayout.message(message.text, color: .amber)
        } else {
            rows += LensLayout.body(reply)
        }
        return rows
    }

    /// A problem that lasts until something clears it.
    private func warn(_ text: String) {
        guard isActive else { return }
        notice = text
        lensMessage = (text, .distantFuture)
    }

    private func flash(_ text: String) {
        lensMessage = (text, Date().addingTimeInterval(3))
    }

    private func watchNetwork() {
        offline = false
        let monitor = NWPathMonitor()
        network = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor in
                guard let self, self.isActive, self.network === monitor, offline != self.offline else { return }
                self.offline = offline
                if offline {
                    self.warn("No internet.")
                } else if self.isConnected {
                    self.notice = nil
                    self.lensMessage = nil
                }
            }
        }
        monitor.start(queue: .main)
    }

    /// 16 kHz PCM16 from the iPhone's microphone. Runs on the audio thread.
    nonisolated static func makePCM16(from buffer: AVAudioPCMBuffer) -> Data {
        let frames = Int(buffer.frameLength)
        let rate = buffer.format.sampleRate
        guard rate > 0, let samples = buffer.floatChannelData?[0] else { return Data() }
        let step = rate / 16000
        let count = Int(Double(frames) / step)
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let index = Int(Double(i) * step)
            guard index < frames else { break }
            let sample = Int16(max(-1, min(1, samples[index])) * 32767)
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func log(_ message: String) {
        #if DEBUG
        print("[VoiceSession] \(message)")
        #endif
        onEvent?(message)
    }
}

/// Errors from `VoiceSession.start(config:)`. `errorDescription` is written for the user.
public enum VoiceSessionError: Error, LocalizedError {
    /// The user has not allowed the iPhone microphone.
    case microphonePermissionDenied
    /// The iPhone microphone could not be started.
    case microphoneUnavailable

    /// A sentence for the user.
    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied: return "Microphone access is off. Turn it on in Settings > Privacy & Security > Microphone."
        case .microphoneUnavailable: return "The iPhone's microphone is not available right now."
        }
    }
}
