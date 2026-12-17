import BrilliantKit
internal import BrilliantVoiceCore
import Foundation
import Observation

/// Configuration for one ElevenLabs conversation. Pass it to `ElevenLabsSession.start(config:)`.
///
/// With no `agentID`, the kit uses its own agent in the user's ElevenLabs account,
/// named "BrilliantKit", made on first use with voice recording off and
/// `retentionDays` retention, and reused afterwards. Each `tools` entry, and the
/// built-in `look` tool when the glasses are used, is made once as a client tool
/// in that account and attached to every conversation. Nothing is ever deleted
/// in the account.
public struct ElevenLabsSessionConfig {
    /// The LLM the kit's agent uses unless `llm` says otherwise: fast, and able to see photos.
    /// Provisional until the live check with a real key confirms it.
    public static let defaultLLM = "gemini-3.5-flash"
    /// ElevenLabs' API.
    public static let defaultAPIBase = URL(string: "https://api.elevenlabs.io")!

    /// The user's ElevenLabs API key. It needs ElevenAgents access (`convai_read`
    /// and `convai_write` when the kit makes its own agent). Sent only in a request
    /// header, never in an address, a log line or an error.
    public var apiKey: String
    /// The app's own ElevenLabs agent. When set the kit creates nothing in the
    /// account: the agent brings its own tools (give it a client tool named `look`
    /// for photos), and it must allow overrides for whatever this configuration
    /// sets (prompt, LLM, first message, voice, language). Nil: the kit's agent.
    public var agentID: String?
    /// An ElevenLabs voice id. Nil: the agent's voice.
    public var voiceID: String?
    /// The agent's LLM, as ElevenLabs names it (for example "gemini-3.5-flash").
    /// It must accept images for `look` to work. Nil: `defaultLLM` on the kit's
    /// agent, the agent's own LLM on an app agent.
    public var llm: String?
    /// Instructions for the agent, sent at the start of each conversation. A short
    /// line about the `look` tool is added when the glasses are used. Empty keeps an
    /// app agent's own prompt.
    public var systemInstruction: String
    /// What the agent says first. Empty: it waits for the user.
    public var firstMessage: String
    /// The conversation's language as an ISO 639-1 code ("en", "de"). Nil: the agent's.
    public var language: String?
    /// The app's own client tools. Their calls arrive in `ElevenLabsSession.onToolCall`;
    /// answer with `answerTool(id:result:isError:)`. Do not name one `look`.
    /// Ignored with `agentID`, whose own tools are used.
    public var tools: [ElevenLabsTool]
    /// How many days ElevenLabs keeps the kit agent's conversations: the shortest
    /// the user's plan accepts. Set when the kit makes its agent. An existing
    /// "BrilliantKit" agent in the account is used only if it records no voice,
    /// keeps conversations no longer than this and has the kit's other settings;
    /// otherwise a new one is made (nothing is changed or deleted). Ignored with `agentID`.
    public var retentionDays: Int
    /// The app's glasses. Used when they are ready; otherwise the iPhone's
    /// microphone and speaker are used.
    public var glasses: BrilliantManager?
    /// When false, replies are text only.
    public var speaksReplies: Bool
    /// Where spoken replies play. `.automatic` uses the glasses' own speaker when
    /// they have one with echo cancelling, so the user can talk over a reply.
    public var replyOutput: ElevenLabsReplyOutput
    /// The conversation ends by itself after this much quiet.
    public var silenceLimit: TimeInterval
    /// When set, the conversation ends quietly (`.noSpeech`) if nobody has said
    /// anything this long after ElevenLabs connected.
    public var endsWithoutSpeechAfter: TimeInterval?
    /// Where ElevenLabs' API is. Only tests change it, to a local stand-in.
    public var apiBase: URL

    /// Makes a configuration. Only `apiKey` and `systemInstruction` are required;
    /// the rest have the defaults shown.
    public init(
        apiKey: String,
        agentID: String? = nil,
        voiceID: String? = nil,
        llm: String? = nil,
        systemInstruction: String,
        firstMessage: String = "",
        language: String? = nil,
        tools: [ElevenLabsTool] = [],
        retentionDays: Int = 1,
        glasses: BrilliantManager? = nil,
        speaksReplies: Bool = true,
        replyOutput: ElevenLabsReplyOutput = .automatic,
        silenceLimit: TimeInterval = 60,
        endsWithoutSpeechAfter: TimeInterval? = nil,
        apiBase: URL = ElevenLabsSessionConfig.defaultAPIBase
    ) {
        self.apiKey = apiKey
        self.agentID = agentID
        self.voiceID = voiceID
        self.llm = llm
        self.systemInstruction = systemInstruction
        self.firstMessage = firstMessage
        self.language = language
        self.tools = tools
        self.retentionDays = retentionDays
        self.glasses = glasses
        self.speaksReplies = speaksReplies
        self.replyOutput = replyOutput
        self.silenceLimit = silenceLimit
        self.endsWithoutSpeechAfter = endsWithoutSpeechAfter
        self.apiBase = apiBase
    }
}

/// Where an ElevenLabs conversation's spoken replies may play.
public enum ElevenLabsReplyOutput: Sendable, Equatable {
    /// The glasses' own speaker when they have one and can cancel its echo; else the iPhone.
    case automatic
    /// Always the iPhone (or whatever it is playing through).
    case phone
}

/// Why an ElevenLabs conversation ended. Passed to `ElevenLabsSession.onEnd`.
public enum ElevenLabsSessionEnd: Equatable, Sendable {
    /// The app called `end()` (the default reason).
    case user
    /// The agent ended the call with ElevenLabs' end-call tool, after the user said
    /// they were done. A normal end: it comes once the goodbye has played.
    case assistant
    /// Nothing happened for `silenceLimit` seconds.
    case silence
    /// Nobody spoke within `endsWithoutSpeechAfter`. Ends quietly, with nothing on the lens.
    case noSpeech
    /// Something went wrong. The text is for the user; its first sentence is
    /// shown on Halo's lens for 5 seconds.
    case failed(String)
}

/// One spoken conversation with an ElevenLabs agent, through the glasses or the iPhone.
///
/// Sound goes both ways at 16 kHz over ElevenLabs' Agents WebSocket, reached with
/// the user's own API key. The agent decides when to look through the camera (the
/// `look` client tool) and when the call is over (ElevenLabs' own end-call tool);
/// this code never matches words. A dropped connection is retried up to 3 times;
/// ElevenLabs cannot resume a conversation, so each retry is a new one that is told
/// what was said so far.
///
/// It is `@MainActor` and `@Observable`, and every callback runs on the main actor.
///
/// While a conversation uses the glasses it sets the manager's `onAudioData`,
/// `onMicrophoneLost`, `keepsAwake` and microphone settings, and the speaker's
/// `onDrained` and `onFailed`. `end` puts back the callbacks, `keepsAwake`,
/// `haloMicrophoneQuiet`, and the `haloMicrophoneRate`, `haloMicrophoneCodec` and
/// `haloMicrophoneEchoCancelling` the app had before the conversation.
@MainActor
@Observable
public final class ElevenLabsSession {
    /// A conversation is running: from `start` until it ends.
    public var isActive: Bool { conversation.isActive }
    /// ElevenLabs is connected. Sound from before that is kept and sent once it is.
    public var isConnected: Bool { conversation.isConnected }
    /// The user's choice, kept while the glasses come and go. Use it to label a mute button.
    public var isMuted: Bool { conversation.isMuted }
    /// The microphone is on and its sound goes to ElevenLabs.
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
    /// The ElevenLabs client's own lines come here too, starting "ElevenLabs: ".
    public var onEvent: ((String) -> Void)?
    /// What the user said, one finished utterance per call, as ElevenLabs transcribes it.
    public var onInputTranscript: ((String) -> Void)?
    /// The agent's reply as text, one whole reply per call. Not called for a reply
    /// cut off by `stopSpeaking()`.
    public var onOutputTranscript: ((String) -> Void)?
    /// After the user talked over a reply: the part of it the agent actually said.
    /// It replaces the text the last `onOutputTranscript` gave.
    public var onOutputCorrection: ((String) -> Void)?
    /// A call to one of the app's `tools`. Answer it with `answerTool(id:result:isError:)`
    /// when `expectsResponse` is true; the agent waits up to 20 seconds.
    public var onToolCall: ((ElevenLabsToolCall) -> Void)?
    /// Each photo taken in this conversation, as JPEG: when the agent looked,
    /// and when the app called `takePhoto()`.
    public var onPhoto: ((Data) -> Void)?
    /// The conversation ended, and why. Called last, after the microphone is off
    /// and ElevenLabs is disconnected.
    public var onEnd: ((ElevenLabsSessionEnd) -> Void)?

    /// The built-in client tool the agent calls to take a photo. Offered only when
    /// the conversation uses the glasses. Do not give an app tool this name.
    public static let lookTool = "look"
    static let photoSentResult = "Photo taken. It is the image in the message just before this."

    /// The ElevenLabs connection. The session sets its callbacks.
    @ObservationIgnored let client = ElevenLabsClient()
    /// Where agent and tool ids are cached. Tests use their own.
    @ObservationIgnored var cache: UserDefaults = .standard
    /// Pause before each reconnect try after the first, which starts at once. Tests shorten it.
    @ObservationIgnored var reconnectPause: Duration = .milliseconds(500)
    /// The kit agent's longest conversation, as ElevenLabs enforces it. Tests shorten it.
    @ObservationIgnored var kitAgentTimeLimit: Duration = .seconds(ElevenLabsAgentSetup.maxDurationSeconds)

    /// The glasses side, shared with the other voice services.
    @ObservationIgnored private let conversation = GlassesConversation()
    @ObservationIgnored private var config: ElevenLabsSessionConfig?
    @ObservationIgnored private var agentID: String?
    @ObservationIgnored private var overrides: [String: Any] = [:]
    /// What both sides said, for the agent of a new conversation after a reconnect.
    @ObservationIgnored private var transcript: [String] = []
    @ObservationIgnored private var replyQuiet: Task<Void, Never>?
    @ObservationIgnored private var reconnecting: Task<Void, Never>?

    /// No reply sound or text for this long: the reply is over. ElevenLabs sends no
    /// turn-complete event, so the end of a reply is the end of its sound.
    static let replyGap: Duration = .seconds(1)

    /// Makes a session. Nothing starts until `start(config:)`.
    public init() {
        client.onEvent = { [weak self] in self?.log("ElevenLabs: \($0)") }
        client.onNewReply = { [weak self] in self?.finishReply() }
        client.onAudio = { [weak self] pcm in
            guard let self else { return }
            conversation.playReply([pcm], sampleRate: 16000)
            replyStillComing()
        }
        client.onInterrupted = { [weak self] in
            self?.replyQuiet?.cancel()
            self?.conversation.interrupted()
        }
        // Events still arriving between `end` and the disconnect are not passed on.
        client.onUserTranscript = { [weak self] text in
            guard let self, conversation.isActive else { return }
            finishReply()
            conversation.userSaid(text)
            transcript.append("User: \(text)")
            onInputTranscript?(text)
        }
        client.onAgentResponse = { [weak self] text in
            guard let self, conversation.isActive else { return }
            transcript.append("Agent: \(text)")
            if conversation.replyText(text) { onOutputTranscript?(text) }
            replyStillComing()
        }
        client.onAgentResponseCorrection = { [weak self] text in
            guard let self, conversation.isActive else { return }
            if let last = transcript.lastIndex(where: { $0.hasPrefix("Agent: ") }) { transcript[last] = "Agent: \(text)" }
            conversation.replyCorrected(text)
            onOutputCorrection?(text)
        }
        client.onToolCall = { [weak self] call in
            guard let self, conversation.isActive else { return }
            handle(call)
        }
        client.onEnded = { [weak self] in self?.ended($0) }

        conversation.sendAudio = { [weak self] pcm in self?.client.sendAudio(pcm) }
        // Hush: the rest of the reply is dropped by its event id, even after a gap in it.
        conversation.onDropReplyAudio = { [weak self] in self?.client.hush() }
        conversation.onPhoto = { [weak self] in self?.onPhoto?($0) }
        conversation.onLog = { [weak self] in self?.log($0) }
        conversation.onEnded = { [weak self] reason in
            guard let self else { return }
            reconnecting?.cancel()
            reconnecting = nil
            replyQuiet?.cancel()
            replyQuiet = nil
            client.disconnect()
            config = nil
            onEnd?(ElevenLabsSessionEnd(reason))
        }
    }

    // MARK: - Start and end

    /// Starts a conversation: opens the microphone, sets up the agent if needed,
    /// then connects to ElevenLabs.
    ///
    /// Uses `config.glasses` if they are `.ready` now; otherwise the iPhone's
    /// microphone and speaker, asking for microphone permission if needed. Does
    /// nothing if a conversation is already running. Returns once ElevenLabs has
    /// started the conversation, or early if `end` is called meanwhile.
    ///
    /// The first time a key is used without `agentID`, this makes the kit's agent
    /// and tools in the user's account (a few seconds); later it reuses them.
    ///
    /// Throws an `ElevenLabsError` (key refused, no ElevenAgents access, no
    /// microphone, …), or the networking error that stopped it. When it throws, the
    /// conversation has already ended with `.failed` and `onEnd` was called.
    public func start(config: ElevenLabsSessionConfig) async throws {
        guard let id = conversation.begin(ConversationSettings(
            glasses: config.glasses, speaksReplies: config.speaksReplies,
            allowsGlassesSpeaker: config.replyOutput == .automatic,
            silenceLimit: config.silenceLimit, endsWithoutSpeechAfter: config.endsWithoutSpeechAfter
        )) else { return }
        self.config = config
        transcript = []
        agentID = nil
        client.apiBase = config.apiBase
        client.timeLimit = config.agentID == nil ? kitAgentTimeLimit : nil
        do {
            try await conversation.openAudio()
            guard conversation.isCurrent(id) else { return }
            try await connect(config, id: id)
        } catch {
            guard conversation.isCurrent(id) else { return abandon() }   // Ended while connecting.
            let error = ElevenLabsError(error) ?? error
            await conversation.failToStart(error)
            throw error
        }
        guard conversation.isCurrent(id) else { return abandon() }
        conversation.connected()
    }

    /// A start or reconnect whose conversation ended while it connected: close
    /// what it opened, unless a newer conversation already uses the client (its
    /// own `connect` closed this one).
    private func abandon() {
        if !conversation.isActive { client.disconnect() }
    }

    /// Ends the conversation. Does nothing if none is running.
    ///
    /// Turns the microphone off first, closes the glasses' speaker stream and
    /// clears the lens (a `.failed` reason shows its first sentence for 5 seconds),
    /// disconnects ElevenLabs, then calls `onEnd` with `reason`. Puts the glasses'
    /// callbacks, `keepsAwake` and microphone settings back as they were before `start`.
    public func end(_ reason: ElevenLabsSessionEnd = .user) async {
        // ElevenLabs goes first: nothing more arrives while the glasses are put back.
        if conversation.isActive { client.disconnect() }
        await conversation.end(reason.conversationEnd)
    }

    private func connect(_ config: ElevenLabsSessionConfig, id: Int) async throws {
        let setup = ElevenLabsAgentSetup(
            apiBase: config.apiBase, defaults: cache, retentionDays: config.retentionDays,
            llm: config.llm ?? ElevenLabsSessionConfig.defaultLLM
        )
        func prepare() async throws -> String {
            guard config.agentID == nil else {
                overrides = makeOverrides(config, toolIDs: nil)
                return config.agentID!
            }
            let agent = try await setup.agent(apiKey: config.apiKey)
            let toolIDs = try await setup.tools(tools(for: config), apiKey: config.apiKey)
            try await setup.attach(toolIDs, to: agent, apiKey: config.apiKey)
            overrides = makeOverrides(config, toolIDs: toolIDs)
            return agent
        }
        var agent: String
        do {
            agent = try await prepare()
            // Ended during set-up: open no conversation at ElevenLabs.
            guard conversation.isCurrent(id) else { throw ElevenLabsError.notConnected }
            try await client.connect(apiKey: config.apiKey, agentID: agent, overrides: overrides)
        } catch ElevenLabsError.agentNotFound where config.agentID == nil {
            // The kit's agent was deleted in the dashboard: make it again.
            log("The agent is gone; making it again")
            setup.forget(apiKey: config.apiKey)
            agent = try await prepare()
            guard conversation.isCurrent(id) else { throw ElevenLabsError.notConnected }
            try await client.connect(apiKey: config.apiKey, agentID: agent, overrides: overrides)
        }
        agentID = agent
    }

    private func tools(for config: ElevenLabsSessionConfig) -> [ElevenLabsTool] {
        var tools = config.tools
        if usesGlasses {
            tools.append(ElevenLabsTool(
                name: Self.lookTool,
                description: "Take one photo with the camera in the user's glasses, to see what they are looking at. "
                    + "Call this whenever answering needs you to see something in front of them."
            ))
        }
        return tools
    }

    private static let lookInstruction = """


        You can see through the camera in the user's glasses: call the look tool whenever \
        answering needs you to see what is in front of them. Its result only says the photo \
        was taken; the photo itself arrives straight after as a separate message with an image. \
        Answer from that image. If no photo arrives, or you are told there is none, say so and \
        never guess what is there.
        """

    /// The `conversation_config_override` sent when each conversation starts.
    func makeOverrides(_ config: ElevenLabsSessionConfig, toolIDs: [String]?) -> [String: Any] {
        let ownAgent = config.agentID == nil
        var prompt: [String: Any] = [:]
        let instruction = config.systemInstruction + (usesGlasses && (ownAgent || !config.systemInstruction.isEmpty) ? Self.lookInstruction : "")
        if !instruction.isEmpty { prompt["prompt"] = instruction }
        if let llm = config.llm ?? (ownAgent ? ElevenLabsSessionConfig.defaultLLM : nil) { prompt["llm"] = llm }
        if let toolIDs { prompt["tool_ids"] = toolIDs }
        var agent: [String: Any] = [:]
        if !prompt.isEmpty { agent["prompt"] = prompt }
        if ownAgent || !config.firstMessage.isEmpty { agent["first_message"] = config.firstMessage }
        if let language = config.language { agent["language"] = language }
        var overrides: [String: Any] = [:]
        if !agent.isEmpty { overrides["agent"] = agent }
        if let voiceID = config.voiceID { overrides["tts"] = ["voice_id": voiceID] }
        return overrides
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

    /// Cuts the current reply short. The rest of it is not played or shown.
    public func stopSpeaking() {
        conversation.stopSpeaking()
    }

    /// Takes a photo because the user asked with the button, and sends it to the
    /// agent with a line asking about it.
    public func takePhoto() async {
        await conversation.photoForUser { [client] photo in
            try await client.sendPhoto(photo, text: "I just took this photo of what I'm looking at. Tell me about it, or use it for what we were discussing.")
        }
    }

    /// Answers a call from `onToolCall`. ElevenLabs takes the result as text.
    /// - Parameters:
    ///   - id: the call's `id`.
    ///   - result: what the agent should know, in words or JSON text.
    ///   - isError: the tool failed; `result` says why.
    /// - Throws: `ElevenLabsError.notConnected` if the conversation is not connected.
    public func answerTool(id: String, result: String, isError: Bool = false) async throws {
        conversation.noteActivity()
        try await client.sendToolResult(id: id, result: result, isError: isError)
    }

    // MARK: - From ElevenLabs

    /// The reply's sound or text arrived: it is over once neither comes for `replyGap`.
    private func replyStillComing() {
        replyQuiet?.cancel()
        replyQuiet = Task { [weak self] in
            try? await Task.sleep(for: Self.replyGap)
            guard !Task.isCancelled else { return }
            self?.finishReply()
        }
    }

    /// The last reply is over: the next sound starts a new one (and ends a hush).
    private func finishReply() {
        replyQuiet?.cancel()
        replyQuiet = nil
        if conversation.isReplyArriving { conversation.turnComplete() }
    }

    private func handle(_ call: ElevenLabsToolCall) {
        conversation.noteActivity()
        if call.name == Self.lookTool {
            Task { await answerLook(call) }
        } else {
            onToolCall?(call)
        }
    }

    /// Photo, then the photo as its own message, then the tool result: a client
    /// tool result is text only. Answering the tool first made the agent reply at
    /// once that it saw nothing (live check, 2026-12-16).
    private func answerLook(_ call: ElevenLabsToolCall) async {
        guard let taken = await conversation.photoForLook() else { return }
        switch taken {
        case .success(let jpeg):
            do {
                try await client.sendPhoto(jpeg, text: "Here is the photo from my glasses for what I asked.")
                try? await client.sendToolResult(id: call.id, result: Self.photoSentResult)
            } catch {
                log("Photo not sent: \(error.localizedDescription)")
                try? await client.sendToolResult(
                    id: call.id,
                    result: "There is no photo: it could not be sent. You did not see anything. "
                        + "Tell the user the photo failed. Do not guess what is there.",
                    isError: true)
            }
        case .failure(let error):
            try? await client.sendToolResult(
                id: call.id,
                result: "There is no photo: \(error.localizedDescription) You did not see anything. "
                    + "Tell the user the photo failed. Do not guess what is there.",
                isError: true)
        }
    }

    private func ended(_ end: ElevenLabsEnd) {
        guard conversation.isActive else { return }
        switch end {
        case .agentEnded:
            // The end-call tool: the goodbye is already on its way. The conversation
            // ends once it has played, as when Gemini's model ends one.
            finishReply()
            _ = conversation.assistantAskedToEnd()
        case .timeLimit:
            log("ElevenLabs' time limit for one conversation; going on in a new one")
            reconnect()
        case .closed(1008, let reason):
            // ElevenLabs refused the conversation itself (a policy violation, such as
            // a tool not attached to the agent): a new one would be refused the same way.
            if let config, config.agentID == nil {
                // The kit's agent may have been changed in the dashboard: set it up anew next time.
                ElevenLabsAgentSetup(apiBase: config.apiBase, defaults: cache, retentionDays: config.retentionDays,
                                     llm: config.llm ?? ElevenLabsSessionConfig.defaultLLM).forget(apiKey: config.apiKey)
            }
            log("ElevenLabs refused the conversation (1008)")
            replyQuiet?.cancel()
            client.disconnect()
            let why = reason.map { $0.isEmpty ? "" : " \($0)" } ?? ""
            Task { await conversation.end(.failed("ElevenLabs refused the conversation.\(why)")) }
        case .closed(let code, _):
            log("Lost ElevenLabs (\(code)); reconnecting")
            reconnect()
        }
    }

    /// Up to 3 tries, each a new ElevenLabs conversation told what was said so far.
    /// The first starts at once, so a quick success is back well within 5 seconds.
    private func reconnect() {
        guard let config, let agentID, reconnecting == nil else { return }
        let id = conversation.generation
        replyQuiet?.cancel()
        conversation.connectionLost()
        reconnecting = Task { [weak self] in
            var lastError: Error?
            for attempt in 1...3 {
                guard let self else { return }
                if attempt > 1 { try? await Task.sleep(for: reconnectPause * (attempt - 1)) }
                guard conversation.isCurrent(id) else { return }
                do {
                    try await connect(within: .seconds(5), apiKey: config.apiKey, agentID: agentID)
                    guard conversation.isCurrent(id) else { return abandon() }
                    reconnecting = nil
                    conversation.connected()
                    if !transcript.isEmpty { try? await client.sendContextualUpdate(contextSoFar()) }
                    log("Reconnected as a new conversation")
                    return
                } catch {
                    lastError = error
                    log("Reconnect \(attempt) failed: \(error.localizedDescription)")
                }
            }
            guard let self, conversation.isCurrent(id) else { return }
            reconnecting = nil
            let why = lastError.map { " \($0.localizedDescription)" } ?? ""
            await conversation.end(.failed("Lost ElevenLabs and could not reconnect.\(why)"))
        }
    }

    /// One connect, given up after `budget`.
    private func connect(within budget: Duration, apiKey: String, agentID: String) async throws {
        let work = Task { [client, overrides] in
            try await client.connect(apiKey: apiKey, agentID: agentID, overrides: overrides, timeout: budget)
        }
        let timer = Task { [client] in
            try? await Task.sleep(for: budget)
            guard !Task.isCancelled else { return }
            work.cancel()         // A request still under way.
            client.disconnect()   // A socket still waiting for ElevenLabs.
        }
        defer { timer.cancel() }
        try await work.value
    }

    /// The transcript so far, for the new conversation after a reconnect.
    func contextSoFar() -> String {
        var lines = transcript
        while lines.count > 1, lines.joined(separator: "\n").count > 6000 { lines.removeFirst() }
        return "The connection dropped and this is a new conversation. Carry on from where it was; "
            + "do not greet the user again. What was said so far:\n" + lines.joined(separator: "\n")
    }

    private func log(_ message: String) {
        #if DEBUG
        print("[ElevenLabsSession] \(message)")
        #endif
        onEvent?(message)
    }
}

extension ElevenLabsError {
    /// The public form of the core's microphone errors; nil for any other error.
    init?(_ error: Error) {
        if let error = error as? ElevenLabsError { self = error; return }
        switch error as? ConversationError {
        case .microphonePermissionDenied: self = .microphonePermissionDenied
        case .microphoneUnavailable: self = .microphoneUnavailable
        case nil: return nil
        }
    }
}

extension ElevenLabsSessionEnd {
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
