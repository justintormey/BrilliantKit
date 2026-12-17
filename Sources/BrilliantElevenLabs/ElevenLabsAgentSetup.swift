import CryptoKit
import Foundation

/// One of the app's own tools, in ElevenLabs' client-tool form. The agent calls
/// it when the conversation needs it; the app answers with text.
public struct ElevenLabsTool {
    /// The name the agent calls. Letters, digits and underscores.
    public var name: String
    /// When to use the tool and what it does, for the agent's LLM.
    public var description: String
    /// The arguments as a JSON Schema object, for example
    /// `["type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]]`.
    public var parameters: [String: Any]
    /// Whether the agent waits for the app's answer before going on.
    public var expectsResponse: Bool

    /// Makes a tool.
    public init(name: String, description: String,
                parameters: [String: Any] = ["type": "object", "properties": [String: Any]()],
                expectsResponse: Bool = true) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.expectsResponse = expectsResponse
    }

    var config: [String: Any] {
        ["type": "client", "name": name, "description": description,
         "parameters": parameters, "expects_response": expectsResponse]
    }

    /// Identifies this exact definition, so a changed tool is made anew.
    var fingerprint: String {
        let data = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Finds or creates, in the user's ElevenLabs account, the agent and client
/// tools a conversation needs, and remembers their ids. The cache is keyed by
/// a hash of the API key; the key itself is never stored.
@MainActor
struct ElevenLabsAgentSetup {
    static let agentName = "BrilliantKit"
    /// Events the kit reads. Interruptions are only sent when listed. The first
    /// nine were accepted in the live check; `agent_tool_response` (to tell the
    /// end call from the time limit) is documented but not yet live-checked.
    static let clientEvents = ["conversation_initiation_metadata", "ping", "audio", "interruption",
                               "user_transcript", "agent_response", "agent_response_correction",
                               "client_tool_call", "client_error", "agent_tool_response"]
    /// The kit agent's longest conversation, set explicitly so the session knows
    /// it: ElevenLabs' default, accepted on every plan. At the limit ElevenLabs
    /// closes normally and the session goes on in a new conversation.
    static let maxDurationSeconds = 600

    var apiBase: URL
    var defaults: UserDefaults
    var retentionDays: Int
    var llm: String

    /// The UserDefaults key for this API key: a hash of it, never the key. Internal for tests.
    func cacheKey(_ apiKey: String, _ suffix: String) -> String {
        let digest = SHA256.hash(data: Data(apiKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "BrilliantElevenLabs.\(digest).\(suffix)"
    }

    /// The id of the kit's agent in this account, made on first use. An agent
    /// found by name is used only if `suits` it; the cache is per retention, so a
    /// shorter `retentionDays` looks again.
    func agent(apiKey: String) async throws -> String {
        let key = cacheKey(apiKey, "agent.r\(retentionDays)")
        if let id = defaults.string(forKey: key) { return id }
        if let id = try await findAgent(apiKey: apiKey) {
            defaults.set(id, forKey: key)
            return id
        }
        let (body, status) = try await ElevenLabsHTTP.request(
            "POST", apiBase.appending(path: "v1/convai/agents/create"), apiKey: apiKey, json: agentDefinition())
        guard status == 200 || status == 201 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
        guard let id = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["agent_id"] as? String
        else { throw ElevenLabsError.unexpectedReply }
        defaults.set(id, forKey: key)
        return id
    }

    /// Forgets the cached agent and tools for this key, after ElevenLabs said the
    /// agent no longer exists (deleted in the dashboard).
    func forget(apiKey: String) {
        let prefix = cacheKey(apiKey, "")
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }


    private func findAgent(apiKey: String) async throws -> String? {
        var components = URLComponents(url: apiBase.appending(path: "v1/convai/agents"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "search", value: Self.agentName), URLQueryItem(name: "page_size", value: "30")]
        let (body, status) = try await ElevenLabsHTTP.request("GET", components.url!, apiKey: apiKey)
        guard status == 200 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
        let agents = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["agents"] as? [[String: Any]] ?? []
        // Someone else may have made an agent with this name, with other settings:
        // read each one back and use only one that keeps as little as the kit's would.
        for id in agents.filter({ $0["name"] as? String == Self.agentName }).compactMap({ $0["agent_id"] as? String }) {
            let (body, status) = try await ElevenLabsHTTP.request("GET", apiBase.appending(path: "v1/convai/agents/\(id)"), apiKey: apiKey)
            guard status == 200 else { continue }
            if let agent = try? JSONSerialization.jsonObject(with: body) as? [String: Any], suits(agent) { return id }
        }
        return nil
    }

    /// Whether an existing agent has the settings the kit would give its own:
    /// no voice recording, retention no longer than `retentionDays`, auth on, the
    /// overrides a session sends, the kit's events, audio formats, file input,
    /// time limit and end-call tool. Internal for tests.
    func suits(_ agent: [String: Any]) -> Bool {
        func dict(_ value: Any?, _ path: String...) -> [String: Any]? {
            path.reduce(value as? [String: Any]) { $0?[$1] as? [String: Any] }
        }
        let platform = dict(agent, "platform_settings")
        let privacy = dict(platform, "privacy")
        guard privacy?["record_voice"] as? Bool == false,
              let days = privacy?["retention_days"] as? Int, (0...retentionDays).contains(days),
              dict(platform, "auth")?["enable_auth"] as? Bool == true else { return false }
        let allowed = dict(platform, "overrides", "conversation_config_override")
        let allowedAgent = dict(allowed, "agent"), allowedPrompt = dict(allowed, "agent", "prompt")
        guard allowedAgent?["first_message"] as? Bool == true, allowedAgent?["language"] as? Bool == true,
              allowedPrompt?["prompt"] as? Bool == true, allowedPrompt?["llm"] as? Bool == true,
              allowedPrompt?["tool_ids"] as? Bool == true,
              dict(allowed, "tts")?["voice_id"] as? Bool == true else { return false }
        let config = dict(agent, "conversation_config")
        let conversation = dict(config, "conversation")
        let events = conversation?["client_events"] as? [String] ?? []
        return Set(Self.clientEvents).isSubset(of: events)
            && dict(conversation, "file_input")?["enabled"] as? Bool == true
            && conversation?["max_duration_seconds"] as? Int == Self.maxDurationSeconds
            && dict(config, "asr")?["user_input_audio_format"] as? String == "pcm_16000"
            && dict(config, "tts")?["agent_output_audio_format"] as? String == "pcm_16000"
            && dict(config, "agent", "prompt", "built_in_tools", "end_call") != nil
    }

    /// Ids for these tools, creating any that are missing or changed. Old
    /// versions are left in the account: the kit never deletes there.
    func tools(_ tools: [ElevenLabsTool], apiKey: String) async throws -> [String] {
        var ids: [String] = []
        var listed: [[String: Any]]?
        for tool in tools {
            let key = cacheKey(apiKey, "tool.\(tool.name).\(tool.fingerprint)")
            if let id = defaults.string(forKey: key) { ids.append(id); continue }
            if listed == nil { listed = try await listTools(apiKey: apiKey) }
            if let id = listed?.first(where: { Self.sameTool($0, tool) })?["id"] as? String {
                defaults.set(id, forKey: key)
                ids.append(id)
                continue
            }
            let (body, status) = try await ElevenLabsHTTP.request(
                "POST", apiBase.appending(path: "v1/convai/tools"), apiKey: apiKey, json: ["tool_config": tool.config])
            guard status == 200 || status == 201 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
            guard let id = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["id"] as? String
            else { throw ElevenLabsError.unexpectedReply }
            defaults.set(id, forKey: key)
            ids.append(id)
        }
        return ids
    }

    /// Attaches these tools to the agent, keeping any it has. ElevenLabs lets a
    /// conversation name only tools attached to its agent: others close it with
    /// 1008 ("Tool IDs not attached to this agent"). Remembers what it attached.
    func attach(_ toolIDs: [String], to agentID: String, apiKey: String) async throws {
        guard !toolIDs.isEmpty else { return }
        let key = cacheKey(apiKey, "attached.\(agentID).\(Self.digest(toolIDs.sorted().joined(separator: ",")))")
        if defaults.bool(forKey: key) { return }
        let url = apiBase.appending(path: "v1/convai/agents/\(agentID)")
        let (body, status) = try await ElevenLabsHTTP.request("GET", url, apiKey: apiKey)
        guard status == 200 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
        let agent = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let prompt = ((agent?["conversation_config"] as? [String: Any])?["agent"] as? [String: Any])?["prompt"] as? [String: Any]
        let attached = prompt?["tool_ids"] as? [String] ?? []
        let missing = toolIDs.filter { !attached.contains($0) }
        if !missing.isEmpty {
            // A partial update: ElevenLabs merges it, keeping the prompt, LLM and end-call tool.
            let (body, status) = try await ElevenLabsHTTP.request(
                "PATCH", url, apiKey: apiKey,
                json: ["conversation_config": ["agent": ["prompt": ["tool_ids": attached + missing]]]])
            guard status == 200 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
        }
        defaults.set(true, forKey: key)
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func listTools(apiKey: String) async throws -> [[String: Any]] {
        let (body, status) = try await ElevenLabsHTTP.request("GET", apiBase.appending(path: "v1/convai/tools"), apiKey: apiKey)
        guard status == 200 else { throw ElevenLabsHTTP.error(status, body, apiKey: apiKey) }
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    }

    private static func sameTool(_ listed: [String: Any], _ tool: ElevenLabsTool) -> Bool {
        guard let config = listed["tool_config"] as? [String: Any],
              config["type"] as? String == "client",
              config["name"] as? String == tool.name,
              config["description"] as? String == tool.description else { return false }
        let a = try? JSONSerialization.data(withJSONObject: config["parameters"] ?? [:], options: [.sortedKeys])
        let b = try? JSONSerialization.data(withJSONObject: tool.parameters, options: [.sortedKeys])
        return a == b
    }

    /// The agent the kit makes: 16 kHz PCM both ways, photos allowed, its own
    /// end-call tool, the overrides a session sends, no voice recording and
    /// short retention. Internal so tests can check it.
    func agentDefinition() -> [String: Any] {
        [
            "name": Self.agentName,
            "tags": ["brilliantkit"],
            "conversation_config": [
                "asr": ["user_input_audio_format": "pcm_16000"],
                "tts": ["agent_output_audio_format": "pcm_16000"],
                "conversation": [
                    "client_events": Self.clientEvents,
                    "max_duration_seconds": Self.maxDurationSeconds,
                    "file_input": ["enabled": true, "max_files_in_memory": 10, "max_files_per_conversation": 50],
                ],
                "agent": [
                    "first_message": "",
                    "prompt": [
                        "prompt": "You are a helpful voice assistant.",
                        "llm": llm,
                        "built_in_tools": ["end_call": [
                            "name": "end_call", "type": "system", "description": "",
                            "params": ["system_tool_type": "end_call"],
                        ]],
                    ],
                ],
            ],
            "platform_settings": [
                "auth": ["enable_auth": true],
                "privacy": ["record_voice": false, "retention_days": retentionDays],
                "overrides": ["conversation_config_override": [
                    "agent": ["first_message": true, "language": true,
                              "prompt": ["prompt": true, "llm": true, "tool_ids": true]],
                    "tts": ["voice_id": true],
                ]],
            ],
        ]
    }
}
