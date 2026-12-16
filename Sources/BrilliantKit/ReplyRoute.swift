/// Where a conversation's spoken replies may play.
public enum ReplyOutput: Sendable, Equatable {
    /// The glasses' own speaker when they have one and can cancel its echo; else the iPhone.
    case automatic
    /// Always the iPhone (or whatever it is playing through).
    case phone
}

/// Where spoken replies play right now.
enum ReplyRoute: Sendable, Equatable {
    case phone
    case glasses

    /// The glasses' speaker only with echo cancelling: without it the glasses'
    /// microphone hears the reply and Gemini takes that as the user talking over it.
    static func resolve(
        output: ReplyOutput, speaksReplies: Bool, hasSpeaker: Bool, caps: HaloCapabilities
    ) -> ReplyRoute {
        guard output == .automatic, speaksReplies, hasSpeaker,
              caps.contains(.speaker), caps.contains(.echoCancelling) else { return .phone }
        return .glasses
    }
}
