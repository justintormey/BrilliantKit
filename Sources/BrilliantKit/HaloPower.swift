import Foundation

/// What woke Halo from standby, from its keepalive message (0xFE).
public enum HaloWakeSource: UInt8, Sendable {
    /// Not a wake: the glasses are still in standby and say so every 15 seconds.
    case heartbeat = 0
    /// A voice or another loud sound (sound wake).
    case sound
    case button
    /// Not sent by the kit's program: taps do not wake the glasses.
    case tap
    /// A Bluetooth write or a phone connecting, or anything else (the charger too).
    case bluetooth
    /// Not sent by the kit's program: a charger wake is reported as `.bluetooth`.
    case charger
}

/// Where Halo is between awake and standby, as far as the phone knows.
public enum HaloPowerState: Sendable {
    case awake
    /// Asked to sleep; waiting for the glasses to say they have.
    case enteringStandby
    /// Display, microphone and speaker off. Any write wakes them.
    case standby
    /// Woken by the phone; waiting for the glasses to say they are awake.
    case waking
}

/// When the glasses put themselves to sleep, and what wakes them. The glasses
/// keep this policy themselves, so it holds while the phone is locked and the
/// app suspended.
public struct HaloStandbyPolicy: Sendable, Equatable {
    /// Standby after this long with nothing going on (5 to 255 seconds).
    public var idleAfter: Duration
    /// A voice wakes the glasses (not while they charge).
    public var soundWake: Bool
    /// After a sound or button wake the glasses start their microphone, so the
    /// first words can be kept. It stops by itself after 5 seconds unless the
    /// app asks for it (`BrilliantManager.setMicrophoneEnabled(true)`).
    public var listenOnWake: Bool

    public init(idleAfter: Duration = .seconds(30), soundWake: Bool = true, listenOnWake: Bool = true) {
        self.idleAfter = idleAfter
        self.soundWake = soundWake
        self.listenOnWake = listenOnWake
    }
}
