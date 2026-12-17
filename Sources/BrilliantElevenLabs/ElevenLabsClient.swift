import Foundation

/// Client for ElevenLabs' Agents WebSocket (ElevenAgents): one live spoken
/// conversation with an ElevenLabs agent. Audio is 16 kHz mono 16-bit PCM both
/// ways. It connects through a signed URL fetched with the user's API key, so
/// the key travels only in the `xi-api-key` header of HTTPS requests, never in
/// a URL, a log line or an error.
///
/// It is `@MainActor`, and every callback runs on the main actor. The client
/// inside an `ElevenLabsSession` has its callbacks set by the session: do not
/// replace them.
@MainActor
public final class ElevenLabsClient {
    /// Where ElevenLabs' API is. Tests point this at a local stand-in.
    public var apiBase = URL(string: "https://api.elevenlabs.io")!

    /// The socket is open and ElevenLabs has confirmed the conversation.
    public private(set) var isConnected = false
    /// ElevenLabs' id for the current conversation, once it has started.
    public private(set) var conversationID: String?

    // MARK: Callbacks, all on the main actor

    /// A line of the client's log, in plain words, for a debug screen.
    public var onEvent: ((String) -> Void)?
    /// Reply sound: 16 kHz mono 16-bit PCM. Sound from before an interruption is never delivered.
    public var onAudio: ((Data) -> Void)?
    /// The user talked over the agent. Stop playing what is left of the reply.
    public var onInterrupted: (() -> Void)?
    /// What ElevenLabs heard the user say, one finished utterance at a time.
    public var onUserTranscript: ((String) -> Void)?
    /// The agent's whole reply text.
    public var onAgentResponse: ((String) -> Void)?
    /// After an interruption: the part of the last reply the agent actually said.
    public var onAgentResponseCorrection: ((String) -> Void)?
    /// The agent called one of the app's client tools. Answer with `sendToolResult`.
    public var onToolCall: ((ElevenLabsToolCall) -> Void)?
    /// The conversation ended, by the agent, by ElevenLabs or by a dropped link.
    /// Not called after `disconnect`.
    public var onEnded: ((ElevenLabsEnd) -> Void)?

    /// A new reply began: its first sound or text carried a newer event id than
    /// the last reply's. Internal: the session uses it to close the last reply.
    var onNewReply: (() -> Void)?

    /// How long ElevenLabs lets one conversation with this agent run, when known
    /// (the agent's `max_duration_seconds`). A normal close near it, with no
    /// end call seen, ends with `.timeLimit` instead of `.agentEnded`. Nil: every
    /// normal close is `.agentEnded`.
    var timeLimit: Duration?

    private var socket: URLSessionWebSocketTask?
    private var replyEventID = -1
    private var session: URLSession?
    private var lastInterruptID = -1
    private var ready: CheckedContinuation<Void, Error>?
    private var closing = false
    /// Kept for photo uploads, which ElevenLabs refuses without it when the agent has auth on.
    private var apiKey: String?
    /// Counts `connect` calls. A call that a newer one overtook gives up after its next await.
    private var attempt = 0
    /// When ElevenLabs confirmed the current conversation.
    private var startedAt: ContinuousClock.Instant?
    /// The agent ran its end-call tool in this conversation (`agent_tool_response`).
    private var endCallSeen = false

    /// Makes a client. Nothing connects until `connect`.
    public init() {}

    // MARK: - Connecting

    /// Starts a conversation with an agent. Returns once ElevenLabs confirms it.
    /// - Parameters:
    ///   - apiKey: the user's ElevenLabs key. It needs access to ElevenAgents.
    ///   - agentID: the agent to talk to.
    ///   - overrides: the `conversation_config_override` object: prompt, first
    ///     message, voice, LLM, tool ids. Each must be allowed on the agent.
    /// - Throws: `ElevenLabsError`, or a networking error.
    ///
    /// A newer `connect` or a `disconnect` while this one is under way makes it
    /// throw `ElevenLabsError.notConnected`, and closes any socket it opened.
    public func connect(apiKey: String, agentID: String, overrides: [String: Any], timeout: Duration = .seconds(10)) async throws {
        disconnect()
        attempt += 1
        let mine = attempt
        closing = false
        lastInterruptID = -1
        replyEventID = -1
        conversationID = nil
        startedAt = nil
        endCallSeen = false
        self.apiKey = apiKey
        let signed = try await signedURL(apiKey: apiKey, agentID: agentID)
        guard mine == attempt, !closing else { throw ElevenLabsError.notConnected }
        log("Connecting to ElevenLabs")
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForResource = 24 * 3600
        let session = URLSession(configuration: configuration)
        let socket = session.webSocketTask(with: signed)
        socket.maximumMessageSize = 16 << 20
        self.session = session
        self.socket = socket
        socket.resume()
        receive(on: socket)
        do {
            // On this socket, not `self.socket`, which a newer call may have replaced.
            try await send(["type": "conversation_initiation_client_data", "conversation_config_override": overrides], on: socket)
        } catch {
            if mine == attempt { disconnect() }
            throw error
        }
        guard mine == attempt, socket === self.socket else {
            socket.cancel(with: .normalClosure, reason: nil)
            throw ElevenLabsError.notConnected
        }

        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, mine == self.attempt else { return }
            finishReady(.failure(ElevenLabsError.timedOut))
        }
        defer { timer.cancel() }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if isConnected {
                    continuation.resume()
                } else {
                    finishReady(.failure(ElevenLabsError.notConnected))   // Never leave one waiting.
                    ready = continuation
                }
            }
        } catch {
            if mine == attempt { disconnect() }
            throw error
        }
    }

    /// Ends the conversation from the app's side. `onEnded` is not called.
    public func disconnect() {
        closing = true
        isConnected = false
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        apiKey = nil
        finishReady(.failure(ElevenLabsError.notConnected))
    }

    private func signedURL(apiKey: String, agentID: String) async throws -> URL {
        var components = URLComponents(url: apiBase.appending(path: "v1/convai/conversation/get-signed-url"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "agent_id", value: agentID)]
        let (body, status) = try await ElevenLabsHTTP.request("GET", components.url!, apiKey: apiKey)
        guard status == 200 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
        guard let text = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["signed_url"] as? String,
              let url = URL(string: text) else { throw ElevenLabsError.unexpectedReply }
        return url
    }

    // MARK: - Sending

    /// Sends microphone sound: 16 kHz mono 16-bit PCM, about 100 ms at a time.
    public func sendAudio(_ pcm: Data) {
        guard isConnected, !pcm.isEmpty else { return }
        Task { try? await send(["user_audio_chunk": pcm.base64EncodedString()]) }
    }

    /// Answers a client tool call. ElevenLabs takes the result as text.
    public func sendToolResult(id: String, result: String, isError: Bool = false) async throws {
        try await send(["type": "client_tool_result", "tool_call_id": id, "result": result, "is_error": isError])
    }

    /// Background information for the agent that does not interrupt it.
    public func sendContextualUpdate(_ text: String) async throws {
        try await send(["type": "contextual_update", "text": text])
    }

    /// Text that counts as something the user said.
    public func sendUserMessage(_ text: String) async throws {
        try await send(["type": "user_message", "text": text])
    }

    /// Tells the agent the user is still there, so it does not prompt them.
    public func sendUserActivity() async throws {
        try await send(["type": "user_activity"])
    }

    /// Uploads a JPEG to the conversation and sends it to the agent with a line
    /// of text. The agent's LLM must accept images, and the agent must allow files.
    /// - Throws: `ElevenLabsError.uploadFailed` if ElevenLabs refuses the file.
    public func sendPhoto(_ jpeg: Data, text: String) async throws {
        guard isConnected, let conversationID else { throw ElevenLabsError.notConnected }
        let boundary = "BrilliantKit-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"photo.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8))
        body.append(jpeg)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let url = apiBase.appending(path: "v1/convai/conversations/\(conversationID)/files")
        let (reply, status) = try await ElevenLabsHTTP.request("POST", url, apiKey: apiKey, body: body,
                                                               contentType: "multipart/form-data; boundary=\(boundary)")
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let fileID = (object["file_id"] ?? object["id"]) as? String
        else { throw ElevenLabsError.uploadFailed(status) }
        log("Sent a photo (\(jpeg.count / 1024) KB)")
        try await send([
            "type": "multimodal_message",
            "text": ["type": "user_message", "text": text],
            "files": [["type": "file_input", "file_id": fileID]],
        ])
    }

    /// Sees every message before it is sent. Internal, for tests.
    var onSend: (([String: Any]) -> Void)?

    private func send(_ object: [String: Any], on target: URLSessionWebSocketTask? = nil) async throws {
        onSend?(object)
        guard let socket = target ?? socket else { throw ElevenLabsError.notConnected }
        let data = try JSONSerialization.data(withJSONObject: object)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    /// The user hushed the reply: the rest of it (sound and text with its event
    /// id or older) is dropped, as after an interruption. Internal: the session
    /// calls it from Hush.
    func hush() {
        lastInterruptID = max(lastInterruptID, replyEventID + 1)
    }

    // MARK: - Receiving

    private func receive(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, socket === self.socket else { return }
                switch result {
                case .success(.string(let text)):
                    self.handle(Data(text.utf8))
                    self.receive(on: socket)
                case .success(.data(let data)):
                    self.handle(data)
                    self.receive(on: socket)
                case .success:
                    self.receive(on: socket)
                case .failure(let error):
                    self.closed(socket, error: error)
                }
            }
        }
    }

    /// Handles one server message. Internal so tests can feed recorded JSON.
    func handle(_ data: Data) {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "conversation_initiation_metadata":
            let meta = event["conversation_initiation_metadata_event"] as? [String: Any]
            conversationID = meta?["conversation_id"] as? String
            let output = meta?["agent_output_audio_format"] as? String
            if let output, output != "pcm_16000" { log("Unexpected reply format \(output)") }
            isConnected = true
            startedAt = .now
            log("Conversation started")
            finishReady(.success(()))
        case "ping":
            if let id = (event["ping_event"] as? [String: Any])?["event_id"] {
                Task { try? await send(["type": "pong", "event_id": id]) }
            }
        case "audio":
            guard let audio = event["audio_event"] as? [String: Any],
                  let text = audio["audio_base_64"] as? String,
                  let pcm = Data(base64Encoded: text) else { return }
            let id = audio["event_id"] as? Int
            // An interruption carries the id of the turn that interrupted, and the reply
            // to that turn has the same id: only older events are stale (as in
            // ElevenLabs' own client; live check 2026-12-17, a photo's reply).
            if let id, id < lastInterruptID { return }
            noteReply(id)
            onAudio?(pcm)
        case "interruption":
            if let id = (event["interruption_event"] as? [String: Any])?["event_id"] as? Int {
                lastInterruptID = max(lastInterruptID, id)
            }
            onInterrupted?()
        case "user_transcript":
            if let text = (event["user_transcription_event"] as? [String: Any])?["user_transcript"] as? String, !text.isEmpty {
                onUserTranscript?(text)
            }
        case "agent_response":
            let response = event["agent_response_event"] as? [String: Any]
            if let text = response?["agent_response"] as? String, !text.isEmpty {
                let id = response?["event_id"] as? Int
                if let id, id < lastInterruptID { return }   // A reply that was talked over or hushed.
                noteReply(id)
                onAgentResponse?(text)
            }
        case "agent_response_correction":
            if let text = (event["agent_response_correction_event"] as? [String: Any])?["corrected_agent_response"] as? String {
                onAgentResponseCorrection?(text)
            }
        case "client_tool_call":
            guard let call = event["client_tool_call"] as? [String: Any],
                  let name = call["tool_name"] as? String,
                  let id = call["tool_call_id"] as? String else { return }
            onToolCall?(ElevenLabsToolCall(id: id, name: name, parameters: call["parameters"] as? [String: Any] ?? [:],
                                           expectsResponse: call["expects_response"] as? Bool ?? true))
        case "agent_tool_response":
            // The agent's own tools, end_call among them. Only end_call matters here.
            if (event["agent_tool_response"] as? [String: Any])?["tool_name"] as? String == "end_call" {
                endCallSeen = true
            }
        case "client_error":
            let message = (event["error_event"] as? [String: Any])?["message"] as? String ?? "unknown error"
            log("ElevenLabs error: \(message)")
        default:
            break
        }
    }

    private func closed(_ socket: URLSessionWebSocketTask, error: Error) {
        guard socket === self.socket else { return }
        let code = socket.closeCode.rawValue
        let reason = socket.closeReason.map { String(decoding: $0, as: UTF8.self) }
        let wasConnected = isConnected
        isConnected = false
        self.socket = nil
        session?.invalidateAndCancel()
        session = nil
        let end: ElevenLabsEnd
        if code != 1000 {
            end = .closed(code: code, reason: reason)
            log("The connection closed (\(code))" + (reason.map { $0.isEmpty ? "" : ": \($0)" } ?? ""))
        } else if !endCallSeen, let timeLimit, let startedAt,
                  ContinuousClock.now - startedAt >= timeLimit - min(.seconds(15), timeLimit / 10) {
            end = .timeLimit
            log("ElevenLabs' time limit for one conversation was reached")
        } else {
            end = .agentEnded
            log("The agent ended the conversation")
        }
        if ready != nil {
            finishReady(.failure(ElevenLabsError.server(reason ?? "the connection closed (\(code))")))
        } else if wasConnected, !closing {
            onEnded?(end)
        }
    }

    private func noteReply(_ id: Int?) {
        guard let id, id > replyEventID else { return }
        replyEventID = id
        onNewReply?()
    }

    private func finishReady(_ result: Result<Void, Error>) {
        guard let ready else { return }
        self.ready = nil
        ready.resume(with: result)
    }

    private func log(_ text: String) { onEvent?(text) }
}

/// A call from the agent to one of the app's client tools.
public struct ElevenLabsToolCall {
    /// Pass back to `sendToolResult`.
    public let id: String
    /// The tool's name, as declared.
    public let name: String
    /// The arguments the agent chose, as JSON values.
    public let parameters: [String: Any]
    /// Whether the agent waits for a result.
    public let expectsResponse: Bool

    /// Makes a tool call, for tests and previews.
    public init(id: String, name: String, parameters: [String: Any], expectsResponse: Bool = true) {
        self.id = id
        self.name = name
        self.parameters = parameters
        self.expectsResponse = expectsResponse
    }
}

/// How an ElevenLabs conversation ended on ElevenLabs' side.
public enum ElevenLabsEnd: Equatable, Sendable {
    /// The agent ended the call (its end-call tool), or ElevenLabs closed normally.
    case agentEnded
    /// ElevenLabs closed normally at the agent's longest conversation time
    /// (`max_duration_seconds`), without an end call. Only when `timeLimit` is known.
    case timeLimit
    /// The connection closed with another code. 4300: ElevenLabs' queue timed out.
    case closed(code: Int, reason: String?)
}

/// Errors from the ElevenLabs product. None of them contains the API key.
public enum ElevenLabsError: Error, LocalizedError, Equatable {
    /// ElevenLabs refused the key: it is wrong or was revoked.
    case keyRefused
    /// The key works but may not use ElevenAgents. Holds the permission ElevenLabs named, if any.
    case noAgentAccess(String?)
    /// The agent does not exist, or the key's account cannot see it.
    case agentNotFound
    /// Nothing is connected.
    case notConnected
    /// ElevenLabs did not start the conversation in time.
    case timedOut
    /// ElevenLabs refused the photo. Holds the HTTP status.
    case uploadFailed(Int)
    /// ElevenLabs answered with something the kit could not read.
    case unexpectedReply
    /// Another refusal from ElevenLabs, in its words.
    case server(String)
    /// The user has not allowed the iPhone microphone (a conversation without glasses).
    case microphonePermissionDenied
    /// The iPhone microphone could not be started.
    case microphoneUnavailable

    /// A sentence a user can act on.
    public var errorDescription: String? {
        switch self {
        case .keyRefused: return "ElevenLabs refused the API key. Check it in Settings."
        case .noAgentAccess(let permission):
            return "This ElevenLabs API key is not allowed to use ElevenAgents"
                + (permission.map { " (it is missing the \($0) permission)" } ?? "")
                + ". Edit the key at elevenlabs.io and give it ElevenAgents access."
        case .microphonePermissionDenied: return "Microphone access is off. Turn it on in Settings > Privacy & Security > Microphone."
        case .microphoneUnavailable: return "The iPhone's microphone is not available right now."
        case .agentNotFound: return "ElevenLabs could not find the agent."
        case .notConnected: return "Not connected to ElevenLabs."
        case .timedOut: return "ElevenLabs did not answer in time."
        case .uploadFailed(let status): return "ElevenLabs did not accept the photo (\(status))."
        case .unexpectedReply: return "ElevenLabs sent an answer the app could not read."
        case .server(let message): return "ElevenLabs: \(message)"
        }
    }
}

/// HTTPS calls to ElevenLabs' API, with the key only in a header.
@MainActor
enum ElevenLabsHTTP {
    static func request(_ method: String, _ url: URL, apiKey: String?, json: Any? = nil,
                        body: Data? = nil, contentType: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey { request.setValue(apiKey, forHTTPHeaderField: "xi-api-key") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Turns a refusal into an `ElevenLabsError`, with the key cut out of any text.
    static func error(_ status: Int, _ body: Data, apiKey: String) -> ElevenLabsError {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let detail = object?["detail"] as? [String: Any]
        var message = (detail?["message"] as? String) ?? (object?["detail"] as? String) ?? "status \(status)"
        if !apiKey.isEmpty { message = message.replacingOccurrences(of: apiKey, with: "…") }
        switch status {
        case 401 where (detail?["status"] as? String) == "missing_permissions" || message.contains("permission"):
            let permission = message.range(of: #"convai_\w+"#, options: .regularExpression).map { String(message[$0]) }
            return .noAgentAccess(permission)
        case 401: return .keyRefused
        case 403: return .noAgentAccess(nil)
        case 404: return .agentNotFound
        default: return .server(message)
        }
    }
}
