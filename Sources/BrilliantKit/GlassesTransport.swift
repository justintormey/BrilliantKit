import Foundation

/// A pair of glasses that can be chosen.
public struct DiscoveredGlasses: Identifiable, Equatable, Sendable {
    /// The ID iOS gave this pair. Stays the same for this phone until the pair is forgotten.
    public let id: UUID
    /// The name the glasses advertise.
    public let name: String

    /// Makes a pair, as for a custom transport or a test.
    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

/// What a `GlassesTransport` reports to `BrilliantManager` through `onEvent`.
public enum GlassesTransportEvent: Sendable {
    /// Bluetooth is off, refused or missing. The text is for the user.
    case unavailable(String)
    /// A pair was found while looking.
    case discovered(DiscoveredGlasses)
    /// This phone no longer knows the glasses with this ID.
    case unknownGlasses(UUID)
    /// Connected, paired and ready for writes.
    case linked(BrilliantDeviceType)
    /// The link ended or never formed. Nil when there is no useful reason.
    case unlinked(String?)
    /// Bytes the glasses sent.
    case received(Data)
}

/// The link to the glasses. `BluetoothTransport` is the real one; the emulator
/// transport lets the same code drive a virtual Halo.
@MainActor
public protocol GlassesTransport: AnyObject {
    var onEvent: ((GlassesTransportEvent) -> Void)? { get set }

    func startDiscovery()
    func stopDiscovery()
    /// Connects to one pair, waiting as long as it takes for it to appear.
    func connect(to id: UUID)
    func disconnect()

    /// Largest single write, or 0 when not linked.
    var maxWriteLength: Int { get }
    /// `acknowledged` waits until the glasses confirm the write.
    func write(_ data: Data, acknowledged: Bool) async throws
    /// Raw sound for Halo's speaker.
    func writeSpeaker(_ data: Data) async throws

    /// A speaker write could go out now without waiting.
    var canWriteSpeaker: Bool { get }
    /// Writes to Halo's speaker at once, without a response, in call order.
    /// Only call it when `canWriteSpeaker` is true; otherwise the write may be lost.
    func writeSpeakerNow(_ data: Data)
    /// Called when there is room for speaker writes again.
    var onSpeakerRoom: (() -> Void)? { get set }

    /// Opens Halo's MCUmgr SMP channel for a firmware update; its notifications go to
    /// `onData`. Throws `notSupported` when the glasses offer no SMP service.
    func openSMP(onData: @escaping (Data) -> Void) async throws
    /// Writes one SMP packet, without response.
    func writeSMP(_ data: Data) async throws
    /// Stops the SMP notifications.
    func closeSMP()
}

/// So that other conformers keep compiling: no paced speaker by default.
public extension GlassesTransport {
    var canWriteSpeaker: Bool { false }
    func writeSpeakerNow(_ data: Data) {}
    var onSpeakerRoom: (() -> Void)? {
        get { nil }
        set {}
    }
    func openSMP(onData: @escaping (Data) -> Void) async throws { throw BrilliantError.notSupported }
    func writeSMP(_ data: Data) async throws { throw BrilliantError.notSupported }
    func closeSMP() {}
}
