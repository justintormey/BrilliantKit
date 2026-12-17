import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// The SDK's display messages: sprites, image blocks and text, for the SDK's
// sprite.lua, image_sprite_block.lua, text_sprite_block.lua and text_page.lua.
// Pillow's work (decoding, quantizing, drawing text) is done with ImageIO,
// CoreGraphics and CoreText, so text and quantized photos look alike but not
// bit for bit; indexed PNGs pack to exactly the SDK's bytes.

public enum SpriteError: Error, Equatable {
    /// `fromIndexedPngBytes` needs a palette PNG using 16 colours or fewer.
    case notIndexed
    /// The image could not be read.
    case unreadable
}

/// An indexed-colour picture (`TxSprite`): 2, 4 or 16 colours with their own palette.
public struct TxSprite: TxMessage, Equatable {
    public var width: Int
    public var height: Int
    /// 2, 4 or 16.
    public var numColors: Int
    /// RGB, 3 bytes per colour.
    public var paletteData: Data
    /// One palette index per pixel, rows top to bottom.
    public var pixelData: Data
    /// LZ4-compress the pixels; the glasses program must then decompress them
    /// with `frame.compression` (the SDK's compressed examples do).
    public var compress: Bool

    public init(width: Int, height: Int, numColors: Int, paletteData: Data, pixelData: Data, compress: Bool = false) {
        self.width = width
        self.height = height
        self.numColors = numColors
        self.paletteData = paletteData
        self.pixelData = pixelData
        self.compress = compress
    }

    /// Bits per pixel: 1, 2 or 4.
    public var bpp: Int { numColors <= 2 ? 1 : (numColors <= 4 ? 2 : 4) }

    /// `[width u16][height u16][compressed][bpp][colours][palette][pixels]`, pixels packed MSB first
    /// and, with `compress`, as one LZ4 frame.
    public func pack() -> Data {
        var packed = Self.packPixels(pixelData, bpp: bpp)
        if compress { packed = LZ4.compressFrame(packed) }
        var out = Data([UInt8(width >> 8 & 0xFF), UInt8(width & 0xFF), UInt8(height >> 8 & 0xFF), UInt8(height & 0xFF),
                        compress ? 1 : 0, UInt8(bpp), UInt8(numColors & 0xFF)])
        out.append(paletteData)
        out.append(packed)
        return out
    }

    static func packPixels(_ pixels: Data, bpp: Int) -> Data {
        let perByte = 8 / bpp
        let mask = UInt8((1 << bpp) - 1)
        var packed = [UInt8](repeating: 0, count: (pixels.count + perByte - 1) / perByte)
        for (i, value) in pixels.enumerated() {
            packed[i / perByte] |= (value & mask) << UInt8(8 - bpp * (i % perByte + 1))
        }
        return Data(packed)
    }

    /// An indexed PNG as it is, with its own palette (`from_indexed_png_bytes`).
    /// Larger than 640 x 400 is shrunk to fit, nearest neighbour.
    public static func fromIndexedPngBytes(_ data: Data, compress: Bool = false) throws -> TxSprite {
        guard let png = try? IndexedPNG(data) else { throw SpriteError.notIndexed }
        var used = Set<UInt8>()
        for index in png.indices { used.insert(index) }
        guard used.count <= 16 else { throw SpriteError.notIndexed }
        var width = png.width, height = png.height, pixels = png.indices
        if width > 640 || height > 400 {
            let size = thumbnailSize(width: width, height: height, box: (640, 400))
            pixels = nearest(pixels, width: width, height: height, to: size)
            (width, height) = size
        }
        // Pillow reports no bit depth for PNGs, so the SDK sizes the palette from the colours used.
        let numColors = used.count <= 2 ? 2 : (used.count <= 4 ? 4 : 16)
        return TxSprite(width: width, height: height, numColors: numColors,
                        paletteData: png.palette.prefix(numColors * 3), pixelData: Data(pixels), compress: compress)
    }

    /// Any image ImageIO reads, scaled to fit `maxPixels` and 640 x 400 and
    /// quantized to 16 colours (`from_image_bytes`). Index 0 is black, which the
    /// glasses leave see-through.
    public static func fromImageBytes(_ data: Data, maxPixels: Int = 48000, compress: Bool = false) throws -> TxSprite {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw SpriteError.unreadable }
        return fromImage(image, maxPixels: maxPixels, compress: compress)
    }

    /// `fromImageBytes` for an image already decoded.
    public static func fromImage(_ image: CGImage, maxPixels: Int = 48000, compress: Bool = false) -> TxSprite {
        var width = image.width, height = image.height
        if width * height > maxPixels {
            let scale = (Double(maxPixels) / Double(width * height)).squareRoot()
            width = max(1, Int(Double(width) * scale))
            height = max(1, Int(Double(height) * scale))
        }
        if width > 640 || height > 400 {
            (width, height) = thumbnailSize(width: width, height: height, box: (640, 400))
        }
        let rgb = rgbPixels(image, width: width, height: height)
        let (palette, indices) = MedianCut.quantize(rgb, colors: 16)
        // Lightest first, as Pillow's palette comes; then the SDK's swap puts the
        // darkest at 0 and paints it black so it is see-through.
        var colours = palette.map { $0 }
        while colours.count < 16 { colours.append((0, 0, 0)) }
        colours.swapAt(0, 15)
        colours[0] = (0, 0, 0)
        let pixels = indices.map { $0 == 0 ? UInt8(15) : ($0 == 15 ? 0 : $0) }
        var paletteData = Data()
        for colour in colours { paletteData.append(contentsOf: [colour.0, colour.1, colour.2]) }
        return TxSprite(width: width, height: height, numColors: 16, paletteData: paletteData,
                        pixelData: Data(pixels), compress: compress)
    }

    /// Pillow's `thumbnail` size: fits the box, keeps the aspect, at least 1 x 1.
    static func thumbnailSize(width: Int, height: Int, box: (Int, Int)) -> (Int, Int) {
        let aspect = Double(width) / Double(height)
        var (x, y) = box
        func roundAspect(_ number: Double, _ key: (Int) -> Double) -> Int {
            let lo = Int(number.rounded(.down)), hi = Int(number.rounded(.up))
            return max(key(lo) <= key(hi) ? lo : hi, 1)
        }
        if Double(x) / Double(y) >= aspect {
            x = roundAspect(Double(y) * aspect) { abs(aspect - Double($0) / Double(y)) }
        } else {
            let xx = x
            y = roundAspect(Double(x) / aspect) { $0 == 0 ? 0 : abs(aspect - Double(xx) / Double($0)) }
        }
        return (min(x, width), min(y, height))
    }

    static func nearest(_ pixels: [UInt8], width: Int, height: Int, to size: (Int, Int)) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(size.0 * size.1)
        for y in 0 ..< size.1 {
            let sy = min(height - 1, Int((Double(y) + 0.5) * Double(height) / Double(size.1)))
            for x in 0 ..< size.0 {
                let sx = min(width - 1, Int((Double(x) + 0.5) * Double(width) / Double(size.0)))
                out.append(pixels[sy * width + sx])
            }
        }
        return out
    }

    static func rgbPixels(_ image: CGImage, width: Int, height: Int) -> [(UInt8, UInt8, UInt8)] {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return (0 ..< width * height).map { (rgba[$0 * 4], rgba[$0 * 4 + 1], rgba[$0 * 4 + 2]) }
    }
}

/// Median cut to at most `colors` colours, palette lightest first.
enum MedianCut {
    static func quantize(_ pixels: [(UInt8, UInt8, UInt8)], colors: Int) -> ([(UInt8, UInt8, UInt8)], [UInt8]) {
        var counts: [UInt32: Int] = [:]
        for p in pixels { counts[UInt32(p.0) << 16 | UInt32(p.1) << 8 | UInt32(p.2), default: 0] += 1 }
        typealias Entry = (r: Int, g: Int, b: Int, n: Int)
        var boxes: [[Entry]] = [counts.map { (Int($0.key >> 16), Int($0.key >> 8 & 0xFF), Int($0.key & 0xFF), $0.value) }]
        func range(_ box: [Entry]) -> (Int, Int) {
            var lo = [255, 255, 255], hi = [0, 0, 0]
            for e in box {
                for (c, v) in [e.r, e.g, e.b].enumerated() {
                    lo[c] = min(lo[c], v)
                    hi[c] = max(hi[c], v)
                }
            }
            let spans = (0 ..< 3).map { hi[$0] - lo[$0] }
            let axis = spans.firstIndex(of: spans.max()!)!
            return (axis, spans[axis])
        }
        while boxes.count < colors {
            // Split the most populous box that still has more than one colour.
            guard let pick = boxes.indices.filter({ boxes[$0].count > 1 })
                .max(by: { boxes[$0].reduce(0) { $0 + $1.n } < boxes[$1].reduce(0) { $0 + $1.n } }) else { break }
            let (axis, _) = range(boxes[pick])
            let sorted = boxes[pick].sorted { [$0.r, $0.g, $0.b][axis] < [$1.r, $1.g, $1.b][axis] }
            let total = sorted.reduce(0) { $0 + $1.n }
            var running = 0, cut = 1
            for (i, e) in sorted.enumerated() {
                running += e.n
                if running * 2 >= total {
                    cut = min(max(i + 1, 1), sorted.count - 1)
                    break
                }
            }
            boxes[pick] = Array(sorted[..<cut])
            boxes.append(Array(sorted[cut...]))
        }
        var palette: [(UInt8, UInt8, UInt8)] = boxes.map { box in
            let n = max(1, box.reduce(0) { $0 + $1.n })
            func mean(_ f: (Entry) -> Int) -> UInt8 { UInt8((box.reduce(0) { $0 + f($1) * $1.n } + n / 2) / n) }
            return (mean { $0.r }, mean { $0.g }, mean { $0.b })
        }
        func luma(_ c: (UInt8, UInt8, UInt8)) -> Int { 299 * Int(c.0) + 587 * Int(c.1) + 114 * Int(c.2) }
        palette.sort { luma($0) > luma($1) }
        var cache: [UInt32: UInt8] = [:]
        let indices: [UInt8] = pixels.map { p in
            let key = UInt32(p.0) << 16 | UInt32(p.1) << 8 | UInt32(p.2)
            if let hit = cache[key] { return hit }
            var best = 0, bestDistance = Int.max
            for (i, c) in palette.enumerated() {
                let dr = Int(p.0) - Int(c.0), dg = Int(p.1) - Int(c.1), db = Int(p.2) - Int(c.2)
                let d = dr * dr + dg * dg + db * db
                if d < bestDistance { (best, bestDistance) = (i, d) }
            }
            cache[key] = UInt8(best)
            return UInt8(best)
        }
        return (palette, indices)
    }
}

/// Where a sprite goes (`TxSpriteCoords`), for the SDK's `sprite_coords.lua`.
public struct TxSpriteCoords: TxMessage, Equatable {
    public var code: Int
    /// 1 to 640.
    public var x: Int
    /// 1 to 400.
    public var y: Int
    /// Palette offset 0 to 15.
    public var offset: Int

    public init(code: Int, x: Int, y: Int, offset: Int = 0) {
        self.code = code
        self.x = x
        self.y = y
        self.offset = offset
    }

    /// `[code][x u16][y u16][offset]`
    public func pack() -> Data {
        Data([UInt8(code & 0xFF), UInt8(x >> 8 & 0xFF), UInt8(x & 0xFF), UInt8(y >> 8 & 0xFF), UInt8(y & 0xFF),
              UInt8(offset & 0xFF)])
    }
}

/// A picture cut into strips sent one after another (`TxImageSpriteBlock`),
/// for the SDK's `image_sprite_block.lua`. Send `pack()` first, then each of
/// `spriteLines`, all on the same code.
public struct TxImageSpriteBlock: TxMessage, Equatable {
    public let image: TxSprite
    /// Rows per strip. With a compressed image it is whatever fits 4 KB packed.
    public let spriteLineHeight: Int
    public let progressiveRender: Bool
    public let updatable: Bool
    public let spriteLines: [TxSprite]

    public init(image: TxSprite, spriteLineHeight: Int = 16, progressiveRender: Bool = true, updatable: Bool = true) {
        self.image = image
        self.progressiveRender = progressiveRender
        self.updatable = updatable
        let height: Int
        if image.compress {
            let perByte = 8 / image.bpp
            height = 4096 / ((image.width + perByte - 1) / perByte)
        } else {
            height = spriteLineHeight
        }
        self.spriteLineHeight = height
        var lines: [TxSprite] = []
        let pixels = image.pixelData
        func strip(from row: Int, rows: Int) -> TxSprite {
            let start = pixels.startIndex + row * image.width
            return TxSprite(width: image.width, height: rows, numColors: image.numColors, paletteData: image.paletteData,
                            pixelData: pixels[start ..< start + rows * image.width], compress: image.compress)
        }
        for i in 0 ..< image.height / height { lines.append(strip(from: i * height, rows: height)) }
        let rest = image.height % height
        if rest > 0 { lines.append(strip(from: image.height - rest, rows: rest)) }
        spriteLines = lines
    }

    /// `[0xFF][width u16][height u16][strip height u16][progressive][updatable]`
    public func pack() -> Data {
        Data([0xFF, UInt8(image.width >> 8 & 0xFF), UInt8(image.width & 0xFF), UInt8(image.height >> 8 & 0xFF),
              UInt8(image.height & 0xFF), UInt8(spriteLineHeight >> 8 & 0xFF), UInt8(spriteLineHeight & 0xFF),
              progressiveRender ? 1 : 0, updatable ? 1 : 0])
    }
}

/// Lines of text drawn on the phone and sent as 1-bit sprites
/// (`TxTextSpriteBlock`), for the SDK's `text_sprite_block.lua`.
public struct TxTextSpriteBlock: TxMessage, Equatable {
    public var width: Int
    public var lineHeight: Int
    public var fontSize: Int
    public var maxDisplayLines: Int
    /// A font file's path or a font's name; nil is the system font.
    public var fontFamily: String?

    public init(width: Int = 200, lineHeight: Int = 16, fontSize: Int = 12, maxDisplayLines: Int = 3,
                fontFamily: String? = nil) {
        self.width = width
        self.lineHeight = lineHeight
        self.fontSize = fontSize
        self.maxDisplayLines = maxDisplayLines
        self.fontFamily = fontFamily
    }

    /// One sprite per line of `text` that has ink, each cut tight around it.
    public func createTextSprites(_ text: String) -> [TxSprite] {
        let font = TextFont(family: fontFamily, size: fontSize)
        let canvasHeight = lineHeight * maxDisplayLines
        var sprites: [TxSprite] = []
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            guard let ink = font.inkBounds(line) else { continue }
            let top = i * lineHeight
            // The canvas is the block; ink outside it is cut off, as with Pillow's crop.
            let gray = font.draw(line, width: width, height: canvasHeight, x: 0, top: top)
            let left = max(0, ink.minX), right = ink.maxX, upper = top + ink.minY, lower = top + ink.maxY
            guard right > left, lower > upper else { continue }
            var pixels = Data(capacity: (right - left) * (lower - upper))
            for y in upper ..< lower {
                for x in left ..< right {
                    let inside = x < width && y >= 0 && y < canvasHeight
                    pixels.append(inside && gray[y * width + x] > 127 ? 1 : 0)
                }
            }
            sprites.append(TxSprite(width: right - left, height: lower - upper, numColors: 2,
                                    paletteData: Data([0, 0, 0, 255, 255, 255]), pixelData: pixels))
        }
        return sprites
    }

    /// `[0xFF][width u16][line height u16][max lines]`
    public func pack() -> Data {
        Data([0xFF, UInt8(width >> 8 & 0xFF), UInt8(width & 0xFF), UInt8(lineHeight >> 8 & 0xFF),
              UInt8(lineHeight & 0xFF), UInt8(maxDisplayLines & 0xFF)])
    }
}

// MARK: - Pages of text

public enum TextAlign: String, Sendable {
    case left, center, right
}

/// The shape text is laid out in (`TextLayout`).
public protocol TextLayout: Sendable {
    var width: Int { get }
    var height: Int { get }
    var fontSize: Int { get }
    var fontFamily: String? { get }
    var textAlign: TextAlign { get }
    /// Where the first line goes.
    var startY: Double { get }
    /// The width and left edge of a line at `lineY`, or nil when it does not fit.
    func lineLayout(lineY: Double, lineHeight: Double) -> (width: Int, xOffset: Int)?
}

/// A rectangle, as on Frame (`RectangularTextLayout`).
public struct RectangularTextLayout: TextLayout {
    public let width: Int, height: Int, fontSize: Int
    public let fontFamily: String?
    public let textAlign: TextAlign
    public var startY: Double { 0 }

    public init(width: Int, height: Int, fontSize: Int, fontFamily: String? = nil, textAlign: TextAlign = .left) {
        self.width = width
        self.height = height
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.textAlign = textAlign
    }

    public func lineLayout(lineY: Double, lineHeight: Double) -> (width: Int, xOffset: Int)? {
        lineY < 0 || lineY + lineHeight > Double(height) ? nil : (width, 0)
    }
}

/// A circle inside the box, inset by `circleMargin`, for Halo's round lens
/// (`CircularTextLayout`). Each line is as wide as the circle at its middle.
public struct CircularTextLayout: TextLayout {
    public let width: Int, height: Int, fontSize: Int
    public let fontFamily: String?
    public let textAlign: TextAlign
    public let circleMargin: Double
    public let radius: Double
    public let centerX: Double
    public let centerY: Double

    public init(width: Int = 256, height: Int = 256, fontSize: Int, circleMargin: Double = 15,
                fontFamily: String? = nil, textAlign: TextAlign = .center) {
        self.width = width
        self.height = height
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.textAlign = textAlign
        self.circleMargin = circleMargin
        radius = Double(min(width, height)) / 2 - circleMargin
        centerX = Double(width) / 2
        centerY = Double(height) / 2
    }

    public var startY: Double { centerY - radius }

    public func lineLayout(lineY: Double, lineHeight: Double) -> (width: Int, xOffset: Int)? {
        let fromCenter = lineY + lineHeight / 2 - centerY
        guard abs(fromCenter) <= radius else { return nil }
        let half = (radius * radius - fromCenter * fromCenter).squareRoot()
        let lineWidth = Int((half * 2).rounded(.down))
        guard lineWidth >= fontSize else { return nil }
        return (lineWidth, Int((centerX - half).rounded(.down)))
    }
}

/// One page of measured text (`PageData`): call `rasterize()`, send `pack()`,
/// then every sprite in `rasterizedSprites`, all on the same code.
public final class PageData: @unchecked Sendable {
    struct Line {
        var text: String
        var width: Int
        var xOffset: Int
        var yOffset: Int
        var lineHeight: Int
    }

    public let layout: TextLayout
    private var lines: [Line]
    public private(set) var rasterizedSprites: [TxSprite] = []

    init(lines: [Line], layout: TextLayout) {
        self.lines = lines
        self.layout = layout
    }

    public var isEmpty: Bool { lines.isEmpty }
    public var isRasterized: Bool { !rasterizedSprites.isEmpty }
    public var lineTexts: [String] { lines.map(\.text) }
    /// Each line's top-left on the lens, 0-based, as `pack()` sends it.
    public var lineOffsets: [(x: Int, y: Int)] { lines.map { ($0.xOffset, $0.yOffset) } }

    /// One tight 1-bit sprite per line, alignment folded into its x.
    public func rasterize() {
        guard !isRasterized else { return }
        let font = TextFont(family: layout.fontFamily, size: layout.fontSize)
        var kept: [Line] = []
        for var line in lines where !line.text.isEmpty && line.lineHeight > 0 {
            let textWidth = Int(font.length(line.text).rounded(.up))
            guard textWidth > 0 else { continue }
            let align: Double = switch layout.textAlign {
            case .center: Double(line.width - textWidth) / 2
            case .right: Double(line.width - textWidth)
            case .left: 0
            }
            let gray = font.draw(line.text, width: textWidth, height: line.lineHeight, x: 0, top: 0)
            line.xOffset = Int(Double(line.xOffset) + align)
            line.width = textWidth
            kept.append(line)
            rasterizedSprites.append(TxSprite(width: textWidth, height: line.lineHeight, numColors: 2,
                                              paletteData: Data([0, 0, 0, 255, 255, 255]),
                                              pixelData: Data(gray.map { $0 >= 128 ? 1 : 0 })))
        }
        lines = kept
    }

    /// `[0xFF][width u16][height u16][lines]` then each line's `[x u16][y u16]`. Rasterizes first if needed.
    public func pack() -> Data {
        rasterize()
        var out = Data([0xFF, UInt8(layout.width >> 8 & 0xFF), UInt8(layout.width & 0xFF),
                        UInt8(layout.height >> 8 & 0xFF), UInt8(layout.height & 0xFF),
                        UInt8(rasterizedSprites.count & 0xFF)])
        for line in lines {
            out.append(contentsOf: [UInt8(line.xOffset >> 8 & 0xFF), UInt8(line.xOffset & 0xFF),
                                    UInt8(line.yOffset >> 8 & 0xFF), UInt8(line.yOffset & 0xFF)])
        }
        return out
    }

    /// The whole page as one PNG (white text, see-through elsewhere), for checking.
    public func pngData() -> Data? {
        rasterize()
        let w = layout.width, h = layout.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for (line, sprite) in zip(lines, rasterizedSprites) {
            for (i, lit) in sprite.pixelData.enumerated() where lit != 0 {
                let x = line.xOffset + i % sprite.width, y = line.yOffset + i / sprite.width
                guard x >= 0, x < w, y >= 0, y < h else { continue }
                rgba.replaceSubrange((y * w + x) * 4 ..< (y * w + x) * 4 + 4, with: [255, 255, 255, 255])
            }
        }
        return rgba.withUnsafeMutableBytes { buffer -> Data? in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let image = context.makeImage() else { return nil }
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? out as Data : nil
        }
    }
}

/// Pages of text for any `TextLayout` (`TxTextPage`).
public final class TxTextPage: @unchecked Sendable {
    public let layout: TextLayout
    public let text: String
    public private(set) var remainingText: String

    public init(layout: TextLayout, text: String) {
        self.layout = layout
        self.text = text
        remainingText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var hasMoreText: Bool { !remainingText.isEmpty }

    /// The next page's lines, not yet drawn; nil when no text is left.
    public func measureNextPage() -> PageData? {
        guard !remainingText.isEmpty else { return nil }
        let font = TextFont(family: layout.fontFamily, size: layout.fontSize)
        let lineHeight = font.ascent + font.descent
        let estimated = Double(layout.fontSize) * 1.4
        var lines: [PageData.Line] = []
        var text = Substring(remainingText)
        var y = layout.startY
        while !text.isEmpty, y < Double(layout.height) {
            guard let first = layout.lineLayout(lineY: y, lineHeight: estimated) else { break }
            if y + Double(lineHeight) > Double(layout.height) { break }
            let (lineWidth, x) = layout.lineLayout(lineY: y, lineHeight: Double(lineHeight)) ?? first
            let end = Self.breakIndex(text, font: font, maxWidth: lineWidth)
            let lineText = text.prefix(end).trimmingCharacters(in: .whitespacesAndNewlines)
            if !lineText.isEmpty {
                lines.append(.init(text: lineText, width: lineWidth, xOffset: x, yOffset: Int(y), lineHeight: lineHeight))
            }
            y += Double(lineHeight)
            text = text.dropFirst(end).drop { $0.isWhitespace }
        }
        if lines.isEmpty {
            // Not even one line fits: drop the text rather than return nil forever.
            remainingText = ""
            return nil
        }
        remainingText = String(text)
        return PageData(lines: lines, layout: layout)
    }

    /// `measureNextPage` and `rasterize` in one.
    public func rasterizeNextPage() -> PageData? {
        let page = measureNextPage()
        page?.rasterize()
        return page
    }

    /// Characters on the first line: up to a newline, else the longest prefix
    /// that fits, moved back to a space when it would split a word.
    static func breakIndex(_ text: Substring, font: TextFont, maxWidth: Int) -> Int {
        let newline = text.firstIndex(of: "\n")
        let segment = Array(newline.map { text[..<$0] } ?? text)
        if font.length(String(segment)) <= Double(maxWidth) {
            return segment.count + (newline == nil ? 0 : 1)
        }
        var lo = 1, hi = segment.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if font.length(String(segment[..<mid])) <= Double(maxWidth) { lo = mid } else { hi = mid - 1 }
        }
        if lo < segment.count, !segment[lo].isWhitespace,
           let space = segment[..<lo].lastIndex(of: " "), space > 0 {
            return space + 1
        }
        return lo
    }
}

/// A CoreText font measured and drawn the way the SDK uses Pillow's:
/// lengths are advance widths, a line box is ascent + descent, the baseline
/// sits `ascent` below the top.
final class TextFont: @unchecked Sendable {
    let font: CTFont
    let ascent: Int
    let descent: Int

    init(family: String?, size: Int) {
        let size = CGFloat(size)
        if let family, FileManager.default.fileExists(atPath: family),
           let descriptors = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: family) as CFURL)
           as? [CTFontDescriptor], let first = descriptors.first {
            font = CTFontCreateWithFontDescriptor(first, size, nil)
        } else if let family {
            font = CTFontCreateWithName(family as CFString, size, nil)
        } else {
            font = CTFontCreateUIFontForLanguage(.system, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        }
        ascent = Int(CTFontGetAscent(font).rounded(.up))
        descent = Int(CTFontGetDescent(font).rounded(.up))
    }

    private func line(_ text: String) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    func length(_ text: String) -> Double {
        text.isEmpty ? 0 : CTLineGetTypographicBounds(line(text), nil, nil, nil)
    }

    /// The inked box relative to the line's top-left, or nil for no ink.
    func inkBounds(_ text: String) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
        guard !text.isEmpty else { return nil }
        let bounds = CTLineGetBoundsWithOptions(line(text), .useGlyphPathBounds)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return (Int(bounds.minX.rounded(.down)), ascent - Int(bounds.maxY.rounded(.up)),
                Int(bounds.maxX.rounded(.up)), ascent - Int(bounds.minY.rounded(.down)))
    }

    /// White text on black, 8-bit gray, rows top to bottom; the line's top at `top`.
    func draw(_ text: String, width: Int, height: Int, x: Int, top: Int) -> [UInt8] {
        var gray = [UInt8](repeating: 0, count: width * height)
        guard width > 0, height > 0 else { return gray }
        gray.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setFillColor(gray: 1, alpha: 1)
            context.textPosition = CGPoint(x: CGFloat(x), y: CGFloat(height - top - ascent))
            CTLineDraw(line(text), context)
        }
        return gray
    }
}
