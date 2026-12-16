import Foundation

/// Where Halo shows its picture in the wearer's view, in the firmware's own
/// steps (`frame.display.set_pan`). Each axis is kept to -50...50; 0, 0 is
/// the factory position.
public struct HaloPan: Sendable, Equatable {
    public static let limit = 50

    public var x: Int { didSet { x = Self.clamp(x) } }
    public var y: Int { didSet { y = Self.clamp(y) } }

    public init(x: Int, y: Int) {
        self.x = Self.clamp(x)
        self.y = Self.clamp(y)
    }

    /// The PAN message payload: `[x + 50][y + 50]`.
    var payload: Data { Data([UInt8(x + Self.limit), UInt8(y + Self.limit)]) }

    private static func clamp(_ value: Int) -> Int { min(limit, max(-limit, value)) }
}
