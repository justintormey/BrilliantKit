import BrilliantKit
import Foundation
import Observation

/// WebSocket client for Google's Gemini Multimodal Live API (bidirectional
/// audio + vision). Began as a Swift port of CitizenOneX's `gemini_realtime.dart`
/// and `audio_data_extractor.dart` (BSD-3-Clause, see THIRD_PARTY_NOTICES.md).
///
/// It is `@MainActor`, and every callback runs on the main actor. The client
/// inside a `GeminiSession` (`GeminiSession.gemini`) has its callbacks set by the
/// session: do not replace them.
@MainActor
@Observable
public final class GeminiRealtimeClient {
    // Connection state

    /// The socket is open (or opening). False after `disconnect` or a dropped link.
    public private(set) var isConnected = false
    /// Gemini confirmed the setup message, so it is ready for sound.
    public private(set) var isSetupComplete = false
    private var isDisconnecting = false

    /// Gemini Live model. Override before calling `connect` to change models.
    public var model = GeminiRealtimeClient.defaultModel
    /// Not gemini-2.5-flash-native-audio: asked to look, it ignores the photo and makes something up.
    public nonisolated static let defaultModel = "gemini-4-live"

    /// Where the Live API is. Tests point this at a local stand-in.
    public var endpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!

    /// Keep one conversation going across Google's connection limits (about 10
    /// minutes a connection, 15 minutes of audio). Off unless the app asks.
    public var resumesSessions = false
    private(set) var resumptionHandle: String?

    // WebSocket
    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession?

    // Audio buffer for responses from Gemini (PCM data)
    private var audioResponseQueue: [Data] = []

    // Reconnection state
    private var lastAPIKey: String?
    private var lastVoice: GeminiVoice?
    private var lastSystemInstruction: String?
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private let maxReconnectAttempts = 5

    // Callbacks, all on the main actor.

    /// A line of the client's log, in plain words, for a debug screen.
    public var onEvent: ((String) -> Void)?
    /// Reply sound has arrived. Read it with `getResponseAudioChunk()` until that
    /// returns nil: 24 kHz mono 16-bit PCM.
    public var onAudioReady: (() -> Void)?
    /// Text parts of a reply (not the spoken transcript; see `onOutputTranscript`).
    public var onTextReceived: ((String) -> Void)?
    /// Gemini finished its turn: the whole reply has arrived.
    public var onTurnComplete: (() -> Void)?
    /// The user talked over Gemini. Queued reply sound has been dropped; stop
    /// playing what is left.
    public var onInterrupted: (() -> Void)?
    /// The connection dropped. The client is trying again.
    public var onConnectionLost: (() -> Void)?
    /// A dropped connection was opened again.
    public var onReconnected: (() -> Void)?
    /// The client stopped trying to reconnect after 5 attempts.
    public var onGaveUp: (() -> Void)?

    /// Function/tool declarations advertised to Gemini at setup. Set before
    /// `connect`. Build entries with `GeminiRealtimeClient.functionDeclaration(...)`.
    /// This is how conversational intent becomes action: Gemini decides *when*
    /// to call a function from natural speech — there are no trigger words.
    public var functionDeclarations: [[String: Any]] = []

    /// Lets Gemini use Google Search when it decides an answer needs it. Set before `connect`.
    public var searchesWeb = false
    /// Google's search suggestions for an answer that used search, as HTML. They arrive as the
    /// answer ends. Google's terms require showing them unchanged with the answer.
    public var onSearchSuggestions: ((String) -> Void)?

    /// Fired (on the main actor) when Gemini requests one or more tool calls.
    /// The handler should perform the side effect and reply via `sendToolResponse`.
    public var onToolCall: (([GeminiToolCall]) -> Void)?

    /// Incremental transcript of the USER's speech (when transcription enabled).
    public var onInputTranscript: ((String) -> Void)?
    /// Incremental transcript of GEMINI's spoken reply (when transcription enabled).
    public var onOutputTranscript: ((String) -> Void)?

    /// Makes a client. Nothing connects until `connect`.
    public init() {}

    // MARK: - Public API

    /// Connect to the Gemini Realtime API.
    public func connect(apiKey: String, voice: GeminiVoice, systemInstruction: String) async throws {
        if isConnected {
            logEvent("Already connected, skipping...")
            return
        }

        lastAPIKey = apiKey
        lastVoice = voice
        lastSystemInstruction = systemInstruction
        reconnectAttempt = 0
        resumptionHandle = nil
        isDisconnecting = false
        do {
            try await open(apiKey: apiKey, voice: voice, systemInstruction: systemInstruction)
        } catch {
            // Otherwise the next call finds a half-open socket and skips connecting.
            await disconnect()
            throw error
        }
    }

    private func open(apiKey: String, voice: GeminiVoice, systemInstruction: String) async throws {
        isSetupComplete = false
        logEvent("Connecting to Gemini Multimodal Live API...")

        // In a header, because URLSession errors carry the whole address.
        var request = URLRequest(url: endpoint)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        // This limits the whole life of the socket, so 300 cut every talk off at 5 minutes.
        configuration.timeoutIntervalForResource = 24 * 3600
        session = URLSession(configuration: configuration)

        webSocketTask = session?.webSocketTask(with: request)
        webSocketTask?.resume()

        isConnected = true
        // Start listening BEFORE sending setup so setupComplete isn't missed.
        startReceiving()

        do {
            // Waits for the socket to open. A ping would never return if the server refuses.
            try await sendSetup(voice: voice, systemInstruction: systemInstruction)
        } catch {
            // The reason can arrive just after the failed write.
            for _ in 0..<10 where closeReason == nil { try await Task.sleep(nanoseconds: 50_000_000) }
            throw closeReason.map { GeminiError.refused($0) } ?? error
        }
        logEvent("Setup sent, waiting for confirmation...")

        let startTime = Date()
        while !isSetupComplete && Date().timeIntervalSince(startTime) < 10 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if isDisconnecting { throw CancellationError() }
            if !isConnected { throw GeminiError.refused(closeReason) }
        }

        if !isSetupComplete {
            logEvent("Setup timeout - did not receive setupComplete")
            throw GeminiError.setupFailed
        }

        logEvent("Connection fully established!")
    }

    /// Gemini explains a bad key or model in the close message.
    private var closeReason: String? {
        webSocketTask?.closeReason.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Disconnect from Gemini.
    public func disconnect() async {
        logEvent("Disconnecting from Gemini...")
        isDisconnecting = true
        isConnected = false
        isSetupComplete = false

        reconnectTask?.cancel()
        reconnectTask = nil

        webSocketTask?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()

        webSocketTask = nil
        session = nil

        clearAudioQueue()
        logEvent("Disconnected")
    }

    /// Send audio data (PCM 16 kHz, 16-bit, mono).
    public func sendAudio(_ pcmData: Data) async throws {
        guard isConnected && isSetupComplete else { return }

        let base64Audio = pcmData.base64EncodedString()
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": ["mimeType": "audio/pcm;rate=16000", "data": base64Audio]
            ]
        ]
        try await sendJSON(payload)
    }

    /// Adds a photo (JPEG) to the live stream, for the model to notice if it comes up.
    /// To ask about a photo use `ask(about:_:)`; to answer a tool with one, `sendToolResponse`.
    public func sendPhoto(_ jpegData: Data) async throws {
        guard isConnected && isSetupComplete else {
            logEvent("Cannot send photo: not connected or setup incomplete")
            return
        }

        let base64Image = jpegData.base64EncodedString()
        let payload: [String: Any] = [
            "realtimeInput": [
                "video": ["mimeType": "image/jpeg", "data": base64Image]
            ]
        ]
        try await sendJSON(payload)
        logEvent("Photo sent to Gemini")
    }

    /// Asks about a photo. Sent as one turn, because a photo put in the live stream
    /// just before a question gets no answer.
    public func ask(about jpegData: Data, _ text: String) async throws {
        guard isConnected && isSetupComplete else { throw GeminiError.notConnected }
        let photo: [String: Any] = ["inlineData": ["mimeType": "image/jpeg", "data": jpegData.base64EncodedString()]]
        try await sendJSON(["clientContent": [
            "turns": [["role": "user", "parts": [photo, ["text": text]]]],
            "turnComplete": true
        ]])
        logEvent("Photo and question sent")
    }

    /// Send a text message to Gemini.
    public func sendText(_ text: String) async throws {
        guard isConnected && isSetupComplete else {
            logEvent("Cannot send text: not connected or setup incomplete")
            return
        }

        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    ["role": "user", "parts": [["text": text]]]
                ],
                "turnComplete": true
            ]
        ]
        try await sendJSON(payload)
        logEvent("Text sent: \(text.count) characters")
    }

    /// Say something to Gemini in the middle of a live conversation.
    public func sendRealtimeText(_ text: String) async throws {
        guard isConnected && isSetupComplete else { throw GeminiError.notConnected }
        try await sendJSON(["realtimeInput": ["text": text]])
    }

    /// Reply to a tool call so Gemini can incorporate the result into its turn.
    /// `result` is an arbitrary JSON object (e.g. `["status": "checked", "next": "eggs"]`).
    /// A `photo` (JPEG) travels inside the result, the only place the model sees it in time to answer.
    public func sendToolResponse(id: String, name: String, result: [String: Any], photo: Data? = nil) async throws {
        guard isConnected && isSetupComplete else { return }
        var functionResponse: [String: Any] = ["name": name, "response": result]
        if let photo {
            functionResponse["parts"] = [["inlineData": ["mimeType": "image/jpeg", "data": photo.base64EncodedString()]]]
        }
        if !id.isEmpty { functionResponse["id"] = id }
        let payload: [String: Any] = [
            "toolResponse": ["functionResponses": [functionResponse]]
        ]
        try await sendJSON(payload)
        logEvent("Tool response sent: \(name)")
    }

    /// Whether response audio is available.
    public func hasResponseAudio() -> Bool {
        return !audioResponseQueue.isEmpty
    }

    /// Next audio chunk for playback.
    public func getResponseAudioChunk() -> Data? {
        guard !audioResponseQueue.isEmpty else { return nil }
        return audioResponseQueue.removeFirst()
    }

    /// Drain all queued audio.
    public func getAllResponseAudio() -> Data {
        var combined = Data()
        for chunk in audioResponseQueue {
            combined.append(chunk)
        }
        audioResponseQueue.removeAll()
        return combined
    }

    /// Clear buffered response audio (barge-in).
    public func stopResponseAudio() {
        clearAudioQueue()
    }

    // MARK: - Private

    private func sendSetup(voice: GeminiVoice, systemInstruction: String) async throws {
        let setup = setupMessage(voice: voice, systemInstruction: systemInstruction)
        logEvent("Sending setup with voice: \(voice.rawValue), model: \(model), tools: \(functionDeclarations.count)")
        try await sendJSON(["setup": setup])
    }

    func setupMessage(voice: GeminiVoice, systemInstruction: String) -> [String: Any] {
        var setup: [String: Any] = [
            "model": "models/\(model)",
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": ["voiceName": voice.rawValue]
                    ]
                ]
            ],
            "systemInstruction": [
                "parts": [["text": systemInstruction]]
            ]
        ]

        // Advertise tools if any were declared. Gemini will emit `toolCall`
        // events when the conversation warrants a function call.
        var tools: [[String: Any]] = []
        if searchesWeb { tools.append(["googleSearch": [String: String]()]) }
        if !functionDeclarations.isEmpty { tools.append(["functionDeclarations": functionDeclarations]) }
        if !tools.isEmpty { setup["tools"] = tools }

        // Enable real transcripts of BOTH sides so the app can show the actual
        // dialogue (user speech + Gemini speech), not model text snippets.
        setup["inputAudioTranscription"] = [String: String]()
        setup["outputAudioTranscription"] = [String: String]()

        if resumesSessions {
            setup["sessionResumption"] = resumptionHandle.map { ["handle": $0] } ?? [:]
            setup["contextWindowCompression"] = ["slidingWindow": [String: String]()]
        }
        return setup
    }

    private func sendJSON(_ payload: [String: Any]) async throws {
        guard let webSocket = webSocketTask else {
            throw GeminiError.notConnected
        }

        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw GeminiError.encodingFailed
        }
        try await webSocket.send(.string(jsonString))
    }

    private func startReceiving() {
        receiveMessage()
    }

    private func receiveMessage() {
        let socket = webSocketTask
        socket?.receive { [weak self] result in
            Task { @MainActor in
                // A replaced socket still reports its own end.
                guard let self = self, socket === self.webSocketTask else { return }
                guard !self.isDisconnecting else { return }

                switch result {
                case .success(let message):
                    self.handleMessage(message)
                    if !self.isDisconnecting && self.webSocketTask != nil {
                        self.receiveMessage()
                    }

                case .failure(let error):
                    guard !self.isDisconnecting else { return }
                    self.logEvent("WebSocket receive error: \(error.localizedDescription)")
                    if self.isConnected {
                        // Before setup completes, `connect` reports the failure itself.
                        let wasRunning = self.isSetupComplete
                        self.isConnected = false
                        self.isSetupComplete = false
                        if wasRunning { self.lostConnection() }
                    }
                }
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            processGeminiEvent(text)
        case .data(let data):
            if let text = String(data: data, encoding: .utf8) {
                processGeminiEvent(text)
            }
        @unknown default:
            break
        }
    }

    private func lostConnection() {
        onConnectionLost?()
        Task { await scheduleReconnect() }
    }

    func processGeminiEvent(_ jsonString: String) {
        guard let jsonData = jsonString.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return
        }

        if event["setupComplete"] != nil {
            isSetupComplete = true
            logEvent("Setup complete - ready for voice interaction")
            return
        }

        if let update = event["sessionResumptionUpdate"] as? [String: Any] {
            if update["resumable"] as? Bool == true, let handle = update["newHandle"] as? String {
                resumptionHandle = handle
            }
            return
        }

        // Google is about to close this connection. The receive loop sees the
        // close and reconnects, so the current reply can finish first.
        if event["goAway"] != nil {
            logEvent("Gemini will close this connection soon")
            return
        }

        if let serverContent = event["serverContent"] as? [String: Any] {
            // Incremental transcripts (when enabled). Don't return — other
            // fields (audio, turnComplete) can arrive in the same message.
            if let it = serverContent["inputTranscription"] as? [String: Any],
               let t = it["text"] as? String, !t.isEmpty {
                onInputTranscript?(t)
            }
            if let ot = serverContent["outputTranscription"] as? [String: Any],
               let t = ot["text"] as? String, !t.isEmpty {
                onOutputTranscript?(t)
            }
            if let grounding = serverContent["groundingMetadata"] as? [String: Any],
               let entry = grounding["searchEntryPoint"] as? [String: Any],
               let html = entry["renderedContent"] as? String, !html.isEmpty {
                onSearchSuggestions?(html)
            }

            if serverContent["interrupted"] != nil {
                clearAudioQueue()
                logEvent("Interrupted by user")
                onInterrupted?()
                return
            }

            if serverContent["turnComplete"] != nil {
                logEvent("Gemini turn complete")
                onTurnComplete?()
                return
            }

            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {

                for part in parts {
                    if let inlineData = part["inlineData"] as? [String: Any],
                       let mimeType = inlineData["mimeType"] as? String,
                       mimeType.contains("audio/pcm"),
                       let base64Audio = inlineData["data"] as? String,
                       let audioData = Data(base64Encoded: base64Audio) {
                        audioResponseQueue.append(audioData)
                        onAudioReady?()
                    }

                    if let text = part["text"] as? String, !text.isEmpty {
                        logEvent("Gemini text: \(text.count) characters")
                        onTextReceived?(text)
                    }
                }
            }
            return
        }

        if let toolCall = event["toolCall"] as? [String: Any],
           let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
            let calls = functionCalls.map { fc in
                GeminiToolCall(
                    id: fc["id"] as? String ?? "",
                    name: fc["name"] as? String ?? "",
                    args: fc["args"] as? [String: Any] ?? [:]
                )
            }
            if !calls.isEmpty {
                logEvent("Tool call: \(calls.map { $0.name }.joined(separator: ", "))")
                onToolCall?(calls)
            }
            return
        }

        if let keys = (event as NSDictionary).allKeys as? [String] {
            let keyList = keys.joined(separator: ", ")
            if !keyList.isEmpty {
                logEvent("Unhandled event keys: \(keyList)")
            }
        }
    }

    private func scheduleReconnect() async {
        guard !isDisconnecting else {
            logEvent("Skipping reconnect - disconnect in progress")
            return
        }

        guard reconnectAttempt < maxReconnectAttempts else {
            logEvent("Max reconnection attempts reached (\(maxReconnectAttempts))")
            onGaveUp?()
            return
        }

        guard let apiKey = lastAPIKey,
              let voice = lastVoice,
              let instruction = lastSystemInstruction else {
            logEvent("Cannot reconnect - missing credentials")
            return
        }

        reconnectAttempt += 1

        let baseDelay = reconnectAttempt == 1 ? 500 : 1000
        let maxDelay = 16000
        let delay = min(baseDelay * (1 << (reconnectAttempt - 1)), maxDelay)
        let jitter = Int.random(in: 0...250)
        let totalDelay = delay + jitter

        logEvent("Reconnecting in \(totalDelay)ms (attempt \(reconnectAttempt)/\(maxReconnectAttempts))...")

        reconnectTask = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(totalDelay) * 1_000_000)
                guard !isDisconnecting && !Task.isCancelled else { return }

                webSocketTask?.cancel(with: .goingAway, reason: nil)
                session?.invalidateAndCancel()
                webSocketTask = nil
                session = nil
                isConnected = false
                isSetupComplete = false

                try await open(apiKey: apiKey, voice: voice, systemInstruction: instruction)
                guard !isDisconnecting else { return }
                reconnectAttempt = 0
                logEvent("Reconnected successfully")
                onReconnected?()
            } catch {
                guard !Task.isCancelled && !isDisconnecting else { return }
                logEvent("Reconnect failed: \(error.localizedDescription)")
                // An expired handle would fail every time.
                resumptionHandle = nil
                await scheduleReconnect()
            }
        }
    }

    private func clearAudioQueue() {
        audioResponseQueue.removeAll()
    }

    private func logEvent(_ message: String) {
        onEvent?(message)
    }
}

// MARK: - Tool calling

/// A single function call Gemini requested. `args` holds the decoded JSON
/// arguments; use `stringArg(_:)` for the common string-parameter case.
public struct GeminiToolCall {
    /// Gemini's ID for this call. Pass it back in `sendToolResponse`.
    public let id: String
    /// The name of the declared function Gemini wants called.
    public let name: String
    /// The arguments, decoded from JSON.
    public let args: [String: Any]

    /// Makes a call by hand, as for a test.
    public init(id: String, name: String, args: [String: Any]) {
        self.id = id
        self.name = name
        self.args = args
    }

    /// Convenience accessor for a string-typed argument.
    public func stringArg(_ key: String) -> String? {
        args[key] as? String
    }
}

/// Helpers for building tool declarations.
public extension GeminiRealtimeClient {
    /// Build a Gemini function declaration whose parameters are all strings.
    /// Covers the common case (e.g. `checkOffItem(name:)`). `parameters` maps
    /// each parameter name to its human description; `required` lists the
    /// parameter names Gemini must supply.
    static func functionDeclaration(
        name: String,
        description: String,
        parameters: [String: String] = [:],
        required: [String] = []
    ) -> [String: Any] {
        var decl: [String: Any] = ["name": name, "description": description]
        if !parameters.isEmpty {
            var properties: [String: Any] = [:]
            for (param, desc) in parameters {
                properties[param] = ["type": "STRING", "description": desc]
            }
            var schema: [String: Any] = ["type": "OBJECT", "properties": properties]
            if !required.isEmpty { schema["required"] = required }
            decl["parameters"] = schema
        }
        return decl
    }
}

// MARK: - Supporting Types

/// The prebuilt Gemini voices. The raw value is the name Gemini expects.
public enum GeminiVoice: String, CaseIterable, Sendable {
    case puck = "Puck"
    case charon = "Charon"
    case kore = "Kore"
    case fenrir = "Fenrir"
    case aoede = "Aoede"

    /// The name with a one-word description, for a picker.
    public var displayName: String {
        switch self {
        case .puck: return "Puck (Friendly)"
        case .charon: return "Charon (Deep)"
        case .kore: return "Kore (Warm)"
        case .fenrir: return "Fenrir (Strong)"
        case .aoede: return "Aoede (Clear)"
        }
    }
}

/// Errors from `GeminiRealtimeClient`.
public enum GeminiError: Error, LocalizedError {
    /// The endpoint address is not valid. Not thrown today.
    case invalidURL
    /// A message could not be turned into JSON.
    case encodingFailed
    /// There is no open connection to send on.
    case notConnected
    /// A message from Gemini could not be read. Not thrown today.
    case decodingFailed
    /// Gemini did not confirm the setup in time.
    case setupFailed
    /// Gemini closed the connection, often for a bad API key. Holds Gemini's reason, if it gave one.
    case refused(String?)
    /// The connection timed out. Not thrown today: a timeout arrives as a
    /// `URLError` or as `setupFailed`.
    case timeout

    /// A sentence for the user.
    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid Gemini API URL"
        case .encodingFailed: return "Failed to encode message"
        case .notConnected: return "Not connected to Gemini"
        case .decodingFailed: return "Failed to decode response"
        case .setupFailed: return "Gemini did not answer in time."
        case .refused(let reason): return "Gemini refused the connection. " + (reason ?? "Check the API key in Settings.")
        case .timeout: return "Connection timed out"
        }
    }
}
