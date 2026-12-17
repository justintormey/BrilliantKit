import BrilliantKit
internal import BrilliantVoiceCore
import Foundation
import Observation

/// Configuration for one conversation. Pass it to `GeminiSession.start(config:)`.
public struct GeminiSessionConfig {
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
    /// requires the app to show what `GeminiSession.onSearchSuggestions` gives it.
    public var searchesWeb: Bool
    /// When false, replies are text only.
    public var speaksReplies: Bool
    /// Where spoken replies play. `.automatic` uses the glasses' own speaker when
    /// they have one with echo cancelling, so the user can talk over a reply.
    public var replyOutput: GeminiReplyOutput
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
        replyOutput: GeminiReplyOutput = .automatic,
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

/// Why a conversation ended. Passed to `GeminiSession.onEnd`.
public enum GeminiSessionEnd: Equatable, Sendable {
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

/// Where a Gemini conversation's spoken replies may play.
public enum GeminiReplyOutput: Sendable, Equatable {
    /// The glasses' own speaker when they have one and can cancel its echo; else the iPhone.
    case automatic
    /// Always the iPhone (or whatever it is playing through).
    case phone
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
/// `onDrained` and `onFailed`. `end` puts back the callbacks, `keepsAwake`,
/// `haloMicrophoneQuiet`, and the `haloMicrophoneRate`, `haloMicrophoneCodec` and
/// `haloMicrophoneEchoCancelling` the app had before the conversation. See
/// `start(config:)`.
@MainActor
@Observable
public final class GeminiSession {
    /// A conversation is running: from `start` until it ends.
    public var isActive: Bool { conversation.isActive }
    /// Gemini is connected. Sound from before that is kept and sent once it is.
    public var isConnected: Bool { conversation.isConnected }
    /// The user's choice, kept while the glasses come and go. Use it to label a mute button.
    public var isMuted: Bool { conversation.isMuted }
    /// The microphone is on and its sound goes to Gemini.
    public var isListening: Bool { conversation.isListening }
    /// A reply is playing, on the glasses or the iPhone.
    public var isSpeaking: Bool { conversation.isSpeaking }
    /// A photo is on its way from the glasses.
    public var isTakingPhoto: Bool { conversation.isTakingPhoto }
    /// This conversation uses the glasses' microphone and camera. Decided at
    /// `start`: true only if the configured glasses were `.ready` then.
    public var usesGlasses: Bool { conversation.usesGlasses }
    /// Replies play through the glasses' speaker, not the iPhone.
    public var playsRepliesOnGlasses: Bool { conversation.playsRepliesOnGlasses }
    /// A plain message about something going wrong right now.
    public var notice: String? { conversation.notice }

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
    public var onEnd: ((GeminiSessionEnd) -> Void)?

    /// The Gemini connection. Use it to answer `onToolCall` with
    /// `sendToolResponse`. The session sets its callbacks; do not replace them.
    public let gemini = GeminiRealtimeClient()

    /// The built-in tool the model calls to take a photo. Offered only when the
    /// conversation uses the glasses. Do not give an app tool this name.
    public static let lookTool = "look"
    /// The built-in tool the model calls to end the conversation. Do not give
    /// an app tool this name.
    public static let endTool = "end_conversation"

    /// The glasses side, shared with the other voice services.
    private let conversation = GlassesConversation()

    /// Makes a session. Nothing starts until `start(config:)`.
    /// Sets the callbacks of `gemini`.
    public init() {
        gemini.resumesSessions = true
        gemini.onEvent = { [weak self] in self?.log("Gemini: \($0)") }
        gemini.onAudioReady = { [weak self] in self?.playReply() }
        gemini.onInputTranscript = { [weak self] text in
            guard let self else { return }
            conversation.userSaid(text)
            onInputTranscript?(text)
        }
        gemini.onOutputTranscript = { [weak self] text in
            guard let self, conversation.replyText(text) else { return }
            onOutputTranscript?(text)
        }
        gemini.onSearchSuggestions = { [weak self] in
            guard let self, self.isActive else { return }
            self.onSearchSuggestions?($0)
        }
        gemini.onTurnComplete = { [weak self] in self?.conversation.turnComplete() }
        gemini.onInterrupted = { [weak self] in self?.conversation.interrupted() }
        gemini.onToolCall = { [weak self] in self?.handle($0) }
        gemini.onConnectionLost = { [weak self] in self?.conversation.connectionLost() }
        gemini.onReconnected = { [weak self] in self?.conversation.connected() }
        gemini.onGaveUp = { [weak self] in
            Task { await self?.end(.failed("Could not reach Gemini again.")) }
        }
        conversation.sendAudio = { [weak self] pcm in try? await self?.gemini.sendAudio(pcm) }
        conversation.onDropReplyAudio = { [weak self] in self?.gemini.stopResponseAudio() }
        conversation.onPhoto = { [weak self] in self?.onPhoto?($0) }
        conversation.onLog = { [weak self] in self?.log($0) }
        conversation.onEnded = { [weak self] reason in
            guard let self else { return }
            await gemini.disconnect()
            onEnd?(GeminiSessionEnd(reason))
        }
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
    /// Throws `GeminiSessionError.microphonePermissionDenied`, or the error that
    /// stopped the microphone or Gemini from starting. When it throws, the
    /// conversation has already ended with `.failed` and `onEnd` was called.
    public func start(config: GeminiSessionConfig) async throws {
        guard let id = conversation.begin(ConversationSettings(
            glasses: config.glasses, speaksReplies: config.speaksReplies,
            allowsGlassesSpeaker: config.replyOutput == .automatic,
            silenceLimit: config.silenceLimit, endsWithoutSpeechAfter: config.endsWithoutSpeechAfter
        )) else { return }
        do {
            try await conversation.openAudio()
            guard conversation.isCurrent(id) else { return }

            gemini.model = config.model ?? GeminiRealtimeClient.defaultModel
            gemini.functionDeclarations = tools(for: config)
            gemini.searchesWeb = config.searchesWeb
            try await gemini.connect(
                apiKey: config.apiKey, voice: config.voice, systemInstruction: config.systemInstruction
            )
        } catch {
            guard conversation.isCurrent(id) else { return }   // Ended while connecting.
            await conversation.failToStart(error)
            throw GeminiSessionError(error) ?? error
        }
        guard conversation.isCurrent(id) else { return }
        conversation.connected()
    }

    /// Ends the conversation. Does nothing if none is running.
    ///
    /// Turns the microphone off first, closes the glasses' speaker stream and
    /// clears the lens (a `.failed` reason shows its first sentence for 5 seconds),
    /// disconnects Gemini, then calls `onEnd` with `reason`. Sets the glasses'
    /// `onAudioData`, `onMicrophoneLost`, `speaker.onDrained` and
    /// `speaker.onFailed` to nil, `keepsAwake` back to false, and the
    /// `haloMicrophone…` settings back to what they were before `start`.
    public func end(_ reason: GeminiSessionEnd = .user) async {
        await conversation.end(reason.conversationEnd)
    }

    private func tools(for config: GeminiSessionConfig) -> [[String: Any]] {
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

    // MARK: - Controls

    /// Mutes or unmutes without ending the conversation.
    public func toggleMicrophone() {
        conversation.toggleMicrophone()
    }

    /// Asks iOS for the iPhone microphone if the user has not answered yet.
    /// Returns whether it is allowed. `start` calls this when it uses the iPhone.
    public func requestMicrophonePermission() async -> Bool {
        await conversation.requestMicrophonePermission()
    }

    /// Cuts the current reply short.
    public func stopSpeaking() {
        conversation.stopSpeaking()
    }

    /// Takes a photo because the user asked with the button, and tells Gemini about it.
    public func takePhoto() async {
        await conversation.photoForUser { [gemini] photo in
            try await gemini.ask(about: photo, "I just took this photo of what I'm looking at. Tell me about it, or use it for what we were discussing.")
        }
    }

    // MARK: - From Gemini

    private func playReply() {
        var chunks: [Data] = []
        while let chunk = gemini.getResponseAudioChunk() { chunks.append(chunk) }
        conversation.playReply(chunks, sampleRate: 24000)
    }

    private func handle(_ calls: [GeminiToolCall]) {
        conversation.noteActivity()
        var forApp: [GeminiToolCall] = []
        for call in calls {
            switch call.name {
            case Self.lookTool:
                Task { await answerLook(call) }
            case Self.endTool:
                if conversation.assistantAskedToEnd() {
                    Task { try? await gemini.sendToolResponse(id: call.id, name: call.name, result: ["status": "ending"]) }
                }
            default:
                forApp.append(call)
            }
        }
        if !forApp.isEmpty { onToolCall?(forApp) }
    }

    private func answerLook(_ call: GeminiToolCall) async {
        guard let taken = await conversation.photoForLook() else { return }
        let result: [String: Any]
        var photo: Data?
        switch taken {
        case .success(let jpeg):
            photo = jpeg
            result = ["status": "Here is the photo. Answer from what it shows."]
        case .failure(let error):
            result = ["error": "\(error.localizedDescription) You did not see anything. Tell the user the photo failed. Do not guess what is there."]
        }
        try? await gemini.sendToolResponse(id: call.id, name: call.name, result: result, photo: photo)
    }

    private func log(_ message: String) {
        #if DEBUG
        print("[GeminiSession] \(message)")
        #endif
        onEvent?(message)
    }
}

/// Errors from `GeminiSession.start(config:)`. `errorDescription` is written for the user.
public enum GeminiSessionError: Error, LocalizedError {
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

    /// The public form of the core's microphone errors; nil for any other error.
    init?(_ error: Error) {
        switch error as? ConversationError {
        case .microphonePermissionDenied: self = .microphonePermissionDenied
        case .microphoneUnavailable: self = .microphoneUnavailable
        case nil: return nil
        }
    }
}

extension GeminiSessionEnd {
    init(_ end: ConversationEnd) {
        switch end {
        case .user: self = .user
        case .assistant: self = .assistant
        case .silence: self = .silence
        case .noSpeech: self = .noSpeech
        case .failed(let text): self = .failed(text)
        }
    }

    var conversationEnd: ConversationEnd {
        switch self {
        case .user: return .user
        case .assistant: return .assistant
        case .silence: return .silence
        case .noSpeech: return .noSpeech
        case .failed(let text): return .failed(text)
        }
    }
}
