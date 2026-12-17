import BrilliantKit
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

extension ReplyRoute {
    /// Where the next chunk of a reply plays. The glasses take it only once their
    /// speaker is open and the iPhone has nothing left to play: after a link drop
    /// the iPhone may still hold the rest of a reply, and playing the next words on
    /// the glasses meanwhile would play them early and over each other.
    static func chunkTarget(route: ReplyRoute, speakerArmed: Bool, phonePlaying: Bool) -> ReplyRoute {
        route == .glasses && speakerArmed && !phonePlaying ? .glasses : .phone
    }

    /// Whether microphone audio is held back while a reply plays: only when the
    /// iPhone's own loudspeaker plays it and the iPhone cannot cancel its echo,
    /// because the glasses' microphone cancels only the glasses' speaker.
    static func holdsMicrophone(
        route: ReplyRoute, isSpeaking: Bool, phonePlaying: Bool, phoneIsLoud: Bool, phoneCancelsEcho: Bool
    ) -> Bool {
        let phoneSpeaks = route == .phone ? isSpeaking : phonePlaying
        return phoneSpeaks && phoneIsLoud && !phoneCancelsEcho
    }
}
