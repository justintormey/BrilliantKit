import Foundation

/// A pair of glasses that can be chosen.
public struct DiscoveredGlasses: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public enum GlassesTransportEvent: Sendable {
    /// Bluetooth is off, refused or missing. The text is for the user.
    case unavailable(String)
    case discovered(DiscoveredGlasses)
    /// This phone no longer knows the glasses with this ID.
    case unknownGlasses(UUID)
    /// Connected, paired and ready for writes.
    case linked(BrilliantDeviceType)
    /// The link ended or never formed. Nil when there is no useful reason.
    case unlinked(String?)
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
}
