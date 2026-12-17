import CoreGraphics
import CryptoKit
import ImageIO
import XCTest
@testable import BrilliantKit

/// The display messages against brilliant_sdk's Python, from
/// `Tools/sdk-golden/make_display_fixtures.py` (`Fixtures/sdk_display.json`).
final class SDKDisplayTests: XCTestCase {
    struct Fixture: Decodable {
        struct Sprite: Decodable {
            let name: String, width: Int, height: Int, numColors: Int, palette: String
            let packSha256: String, packLength: Int, packHead: String
        }
        struct Depth1: Decodable { let numColors: Int, palette: String, packSha256: String }
        struct Compressed: Decodable {
            let name: String, blockPack: String, lineHeight: Int, lines: Int
            let firstLinePack: String, firstLinePixels: String, lz4Frame: String
        }
        struct Block: Decodable { let lineHeight: Int, progressive: Bool, updatable: Bool, pack: String, lines: [String] }
        struct Circle: Decodable { let size: Int, margin: Double, font: Int, y: Int, height: Double, layout: [Int]? }
        struct Coords: Decodable { let code: Int, x: Int, y: Int, offset: Int, pack: String }
        struct TextBlock: Decodable { let width: Int, lineHeight: Int, maxLines: Int, pack: String }
        struct PixelPack: Decodable { let bpp: Int, pixels: String, packed: String }
        struct Render: Decodable { let name: String, framebufferSha256: String }
        let sdk: String
        let sprites: [Sprite]
        let depth1: Depth1
        let compressed: [Compressed]
        let blocks: [Block]
        let circle: [Circle]
        let coords: [Coords]
        let textBlocks: [TextBlock]
        let pixelPacks: [PixelPack]
        let renders: [String: [Render]]
    }

    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: fixtures.appendingPathComponent("sdk_display.json")))
    }

    static func image(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("sdk-images/\(name).png"))
    }

    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func testIndexedPNGsPackToTheSDKsBytes() throws {
        let fixture = try Self.fixture()
        XCTAssertEqual(fixture.sprites.count, 4)
        for expected in fixture.sprites {
            let sprite = try TxSprite.fromIndexedPngBytes(Self.image(expected.name))
            XCTAssertEqual(sprite.width, expected.width, expected.name)
            XCTAssertEqual(sprite.height, expected.height, expected.name)
            XCTAssertEqual(sprite.numColors, expected.numColors, expected.name)
            XCTAssertEqual(sprite.paletteData.hex, expected.palette, expected.name)
            let packed = sprite.pack()
            XCTAssertEqual(packed.prefix(64).hex, expected.packHead, expected.name)
            XCTAssertEqual(packed.count, expected.packLength, expected.name)
            XCTAssertEqual(Self.sha(packed), expected.packSha256, expected.name)
        }
        let depth1 = try TxSprite.fromIndexedPngBytes(Self.image("rings_depth1"))
        XCTAssertEqual(depth1.numColors, fixture.depth1.numColors)
        XCTAssertEqual(depth1.paletteData.hex, fixture.depth1.palette)
        XCTAssertEqual(Self.sha(depth1.pack()), fixture.depth1.packSha256)
    }

    func testANonPalettePNGIsRefused() throws {
        let rgb = try XCTUnwrap(pngData(width: 4, height: 4) { _, _ in (10, 200, 30) })
        XCTAssertThrowsError(try TxSprite.fromIndexedPngBytes(rgb)) { XCTAssertEqual($0 as? SpriteError, .notIndexed) }
    }

    func testPixelPackingAndSmallHeaders() throws {
        let fixture = try Self.fixture()
        for pack in fixture.pixelPacks {
            XCTAssertEqual(TxSprite.packPixels(Data(hex: pack.pixels), bpp: pack.bpp).hex, pack.packed, "bpp \(pack.bpp)")
        }
        for c in fixture.coords {
            XCTAssertEqual(TxSpriteCoords(code: c.code, x: c.x, y: c.y, offset: c.offset).pack().hex, c.pack)
        }
        for b in fixture.textBlocks {
            XCTAssertEqual(TxTextSpriteBlock(width: b.width, lineHeight: b.lineHeight, maxDisplayLines: b.maxLines).pack().hex, b.pack)
        }
    }

    func testImageBlocksCutLikeTheSDK() throws {
        let fixture = try Self.fixture()
        let sprite = try TxSprite.fromIndexedPngBytes(Self.image("hotdog_4bit"))
        for expected in fixture.blocks {
            let block = TxImageSpriteBlock(image: sprite, spriteLineHeight: expected.lineHeight,
                                           progressiveRender: expected.progressive, updatable: expected.updatable)
            XCTAssertEqual(block.pack().hex, expected.pack)
            XCTAssertEqual(block.spriteLines.map { Self.sha($0.pack()) }, expected.lines, "height \(expected.lineHeight)")
        }
    }

    func testCompressedBlocksDecodeToTheSDKsPixels() throws {
        let fixture = try Self.fixture()
        for expected in fixture.compressed {
            let sprite = try TxSprite.fromIndexedPngBytes(Self.image(expected.name), compress: true)
            let block = TxImageSpriteBlock(image: sprite)
            XCTAssertEqual(block.pack().hex, expected.blockPack, expected.name)
            XCTAssertEqual(block.spriteLineHeight, expected.lineHeight, expected.name)
            XCTAssertEqual(block.spriteLines.count, expected.lines, expected.name)
            let header = 7 + sprite.paletteData.count
            // Python's lz4 frame decodes, with the kit's decoder, to the plain pixels...
            let python = Data(hex: expected.firstLinePack)
            XCTAssertEqual(try LZ4.decompressFrame(python.dropFirst(header)).hex, expected.firstLinePixels, expected.name)
            // ...and so does the kit's own frame, behind the same header.
            let swift = block.spriteLines[0].pack()
            XCTAssertEqual(swift.prefix(header).hex, python.prefix(header).hex, expected.name)
            XCTAssertEqual(try LZ4.decompressFrame(swift.dropFirst(header)).hex, expected.firstLinePixels, expected.name)
            XCTAssertLessThan(swift.count, python.count * 2, "it compresses")
        }
        let frame = Data(hex: fixture.compressed[0].lz4Frame)
        XCTAssertEqual(try LZ4.decompressFrame(frame), Data("hello hello hello hello hello".utf8))
        // The same frame header as lz4.frame, checksum byte included.
        XCTAssertEqual(LZ4.compressFrame(Data("hello hello hello hello hello".utf8)).prefix(15), frame.prefix(15))
    }

    func testLZ4RoundTrips() throws {
        XCTAssertEqual(LZ4.xxh32([]), 0x02CC_5D05)
        XCTAssertEqual(LZ4.xxh32(Array("abc".utf8)), 0x32D1_53FF)
        XCTAssertEqual(LZ4.xxh32(Array("Nobody inspects the spammish repetition".utf8)), 0xE229_3B2F)
        var generator = SystemRandomNumberGenerator()
        for size in [0, 1, 12, 13, 100, 4096, 70_000, 200_000] {
            let random = Data((0 ..< size).map { _ in UInt8.random(in: 0 ... 255, using: &generator) })
            let repetitive = Data((0 ..< size).map { UInt8(($0 / 7) % 5) })
            for data in [random, repetitive] {
                XCTAssertEqual(try LZ4.decompressFrame(LZ4.compressFrame(data)), data, "size \(size)")
            }
            if size >= 4096 { XCTAssertLessThan(LZ4.compressFrame(repetitive).count, size / 10) }
        }
        XCTAssertThrowsError(try LZ4.decompressFrame(Data([1, 2, 3, 4, 5])))
    }

    func testCircularLayoutMatchesTheSDK() throws {
        let fixture = try Self.fixture()
        XCTAssertGreaterThan(fixture.circle.count, 100)
        for c in fixture.circle {
            let layout = CircularTextLayout(width: c.size, height: c.size, fontSize: c.font, circleMargin: c.margin)
            let got = layout.lineLayout(lineY: Double(c.y), lineHeight: c.height).map { [$0.width, $0.xOffset] }
            XCTAssertEqual(got, c.layout, "size \(c.size) margin \(c.margin) y \(c.y) h \(c.height)")
        }
    }

    /// The scenario: a long text on the circular layout keeps every line inside
    /// the round lens and carries the rest to the next page.
    func testCircularPageStaysInsideTheLensAndCarriesOn() throws {
        let words = (1 ... 120).map { "word\($0)" }
        let pages = TxTextPage(layout: CircularTextLayout(fontSize: 22), text: words.joined(separator: " "))
        var seen: [String] = []
        var count = 0
        while let page = pages.rasterizeNextPage() {
            count += 1
            XCTAssertFalse(page.isEmpty)
            seen += page.lineTexts.flatMap { $0.split(separator: " ").map(String.init) }
            for (offset, sprite) in zip(page.lineOffsets, page.rasterizedSprites) {
                for (i, lit) in sprite.pixelData.enumerated() where lit != 0 {
                    let x = Double(offset.x + i % sprite.width) + 0.5, y = Double(offset.y + i / sprite.width) + 0.5
                    let distance = ((x - 128) * (x - 128) + (y - 128) * (y - 128)).squareRoot()
                    XCTAssertLessThanOrEqual(distance, 128, "page \(count): a lit pixel past the lens edge")
                }
            }
            XCTAssertEqual(page.pack().count, 6 + 4 * page.rasterizedSprites.count)
            XCTAssertNotNil(page.pngData())
        }
        XCTAssertGreaterThan(count, 1, "the text goes on to a second page")
        XCTAssertEqual(seen, words, "every word once, in order")
        XCTAssertFalse(pages.hasMoreText)
    }

    func testRectangularPagesBreakAtNewlinesAndAlign() throws {
        let layout = RectangularTextLayout(width: 300, height: 120, fontSize: 20, textAlign: .right)
        let page = try XCTUnwrap(TxTextPage(layout: layout, text: "One\nTwo three").rasterizeNextPage())
        XCTAssertEqual(page.lineTexts, ["One", "Two three"])
        for (offset, sprite) in zip(page.lineOffsets, page.rasterizedSprites) {
            XCTAssertEqual(offset.x + sprite.width, 300, accuracy: 1, "right aligned")
            XCTAssertTrue(sprite.pixelData.contains(1))
        }
        XCTAssertNil(TxTextPage(layout: RectangularTextLayout(width: 300, height: 5, fontSize: 20), text: "x").measureNextPage())
    }

    func testTextSpriteBlockMakesOneTightSpritePerLine() throws {
        let sprites = TxTextSpriteBlock(width: 300, lineHeight: 30, fontSize: 24, maxDisplayLines: 3)
            .createTextSprites("Hello\n\nworld")
        XCTAssertEqual(sprites.count, 2, "the empty line has no ink")
        for sprite in sprites {
            XCTAssertEqual(sprite.numColors, 2)
            XCTAssertTrue(sprite.pixelData.contains(1))
            XCTAssertLessThan(sprite.width, 120)
            XCTAssertLessThanOrEqual(sprite.height, 30)
        }
    }

    func testPhotosQuantizeToSixteenColoursWithBlackFirst() throws {
        let png = try XCTUnwrap(pngData(width: 400, height: 300) { x, y in
            (UInt8(x * 255 / 399), UInt8(y * 255 / 299), UInt8((x + y) % 256))
        })
        let sprite = try TxSprite.fromImageBytes(png, maxPixels: 48000)
        XCTAssertEqual(sprite.numColors, 16)
        XCTAssertLessThanOrEqual(sprite.width * sprite.height, 48000)
        XCTAssertEqual(Double(sprite.width) / Double(sprite.height), 4.0 / 3.0, accuracy: 0.02)
        XCTAssertEqual(sprite.paletteData.prefix(3), Data([0, 0, 0]))
        XCTAssertEqual(sprite.pixelData.count, sprite.width * sprite.height)
        XCTAssertGreaterThan(Set(sprite.pixelData).count, 10, "the gradient uses most of the palette")
        XCTAssertEqual(sprite.pack().count, 7 + 48 + sprite.width * sprite.height / 2)
    }

    private func pngData(width: Int, height: Int, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) -> Data? {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let c = colour(x, y)
                rgba.replaceSubrange((y * width + x) * 4 ..< (y * width + x) * 4 + 3, with: [c.0, c.1, c.2])
            }
        }
        return rgba.withUnsafeMutableBytes { buffer -> Data? in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let image = context.makeImage() else { return nil }
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? out as Data : nil
        }
    }
}
