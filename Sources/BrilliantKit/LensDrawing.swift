import Foundation

/// A point on the lens, 1-based like `frame.display` (1, 1 is the top-left pixel).
public struct LensPoint: Sendable, Equatable {
    public var x: Int
    public var y: Int
    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

/// Halo's two built-in fonts.
public enum LensFont: UInt8, Sendable {
    case regular = 0
    case bold = 1
}

/// One drawing for `BrilliantManager.draw(_:)`, done with `frame.display` on Halo.
/// Positions are 1-based; colours are `0xRRGGBB`. Drawings stay until the next
/// `clear`, `show(_:)` or `clearDisplay()`; the next text rows start from a clear lens.
public enum LensDrawing: Sendable, Equatable {
    /// Everything black (see-through).
    case clear
    case pixel(LensPoint, color: UInt32)
    case line(from: LensPoint, to: LensPoint, color: UInt32)
    case rect(LensPoint, width: Int, height: Int, color: UInt32, filled: Bool = false)
    case circle(center: LensPoint, radius: Int, color: UInt32, filled: Bool = false)
    /// Three points fill a triangle, two draw a segment, four or more an outline (as on firmware). Up to 32 points.
    case polygon([LensPoint], color: UInt32)
    /// `size` is a multiple of 8; `scale` multiplies it.
    case text(String, at: LensPoint, color: UInt32 = 0xFFFFFF, font: LensFont = .regular, size: Int = 16, scale: Int = 1)
    /// Sets palette entry `index` (0-15) for bitmaps drawn without their own palette.
    case paletteColor(index: Int, red: UInt8, green: UInt8, blue: UInt8)
    /// An indexed picture with its own palette; index 0 is see-through. A compressed one is decompressed on the glasses.
    case sprite(TxSprite, at: LensPoint = LensPoint(x: 1, y: 1), paletteOffset: Int = 0)
    /// 0 to 100.
    case brightness(Int)

    /// This drawing as the kit program's DRAW bytes (`halo_app.lua`, `paint`).
    func pack() -> Data {
        var out = Data()
        func u16(_ values: Int...) {
            for value in values {
                let v = max(0, min(0xFFFF, value))
                out.append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xFF)])
            }
        }
        func rgb(_ colour: UInt32) { out.append(contentsOf: [UInt8(colour >> 16 & 0xFF), UInt8(colour >> 8 & 0xFF), UInt8(colour & 0xFF)]) }
        switch self {
        case .clear:
            out.append(0)
        case .pixel(let p, let color):
            out.append(1); u16(p.x, p.y); rgb(color)
        case .line(let a, let b, let color):
            out.append(2); u16(a.x, a.y, b.x, b.y); rgb(color)
        case .rect(let p, let width, let height, let color, let filled):
            out.append(3); u16(p.x, p.y, width, height); rgb(color); out.append(filled ? 1 : 0)
        case .circle(let c, let radius, let color, let filled):
            out.append(4); u16(c.x, c.y, radius); rgb(color); out.append(filled ? 1 : 0)
        case .polygon(let points, let color):
            let kept = points.prefix(32)
            out.append(5); out.append(UInt8(kept.count))
            for p in kept { u16(p.x, p.y) }
            rgb(color)
        case .text(let text, let p, let color, let font, let size, let scale):
            let bytes = Data(text.utf8).prefix(0xFFFF)
            out.append(6); u16(p.x, p.y); rgb(color)
            out.append(contentsOf: [font.rawValue, UInt8(max(8, min(248, size / 8 * 8))), UInt8(max(1, min(255, scale)))])
            u16(bytes.count); out.append(bytes)
        case .paletteColor(let index, let red, let green, let blue):
            out.append(contentsOf: [7, UInt8(max(0, min(15, index))), red, green, blue])
        case .sprite(let sprite, let p, let offset):
            let packed = sprite.pack()
            out.append(8); u16(p.x, p.y); out.append(UInt8(max(0, min(15, offset)))); u16(packed.count); out.append(packed)
        case .brightness(let value):
            out.append(contentsOf: [9, UInt8(max(0, min(100, value)))])
        }
        return out
    }
}
