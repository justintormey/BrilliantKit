import ImageIO
import Network
import XCTest
@testable import BrilliantKit

/// `BrilliantManager`'s drawing calls with the kit's own program, against the
/// virtual Halo `Tools/halo-emulator/run.sh` starts. Skipped without it.
@MainActor
final class DisplayVirtualHaloTests: XCTestCase {
    private var manager: BrilliantManager!
    private var events: [String] = []

    private func lens() async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["lens": true]) + Data("\n".utf8)
        let link = NWConnection(host: "127.0.0.1", port: 19765, using: .tcp)
        link.start(queue: .global())
        defer { link.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            link.send(content: body, completion: .contentProcessed { $0.map(done.resume(throwing:)) ?? done.resume() })
        }
        var reply = Data()
        while reply.last != 0x0A {
            reply += try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, Error>) in
                link.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let data { done.resume(returning: data) } else { done.resume(throwing: error ?? BrilliantError.timeout) }
                }
            }
        }
        return try JSONSerialization.jsonObject(with: reply) as? [String: Any] ?? [:]
    }

    /// The lens as RGB rows, decoded from the bridge's PNG (the area outside the circle is grey).
    private func pixel(_ x: Int, _ y: Int) async throws -> (UInt8, UInt8, UInt8) {
        let reply = try await lens()
        let png = try XCTUnwrap((reply["png"] as? String).flatMap { Data(base64Encoded: $0) })
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var rgba = [UInt8](repeating: 0, count: 256 * 256 * 4)
        rgba.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        }
        let at = (y * 256 + x) * 4
        return (rgba[at], rgba[at + 1], rgba[at + 2])
    }

    private func until(_ what: String, seconds: Double = 8, _ check: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Never happened: \(what)")
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIRTUAL_HALO"] != nil, "run Tools/halo-emulator/run.sh")
        manager = BrilliantManager(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                   transport: EmulatorTransport(ports: [18765]))
        manager.settleTime = .milliseconds(200)
        manager.onEvent = { [unowned self] in events.append($0) }
        await manager.connectAndPrepare(timeout: 20)   // one pair: no choosing
        XCTAssertEqual(manager.connectionState, .ready, manager.problem ?? "")
    }

    override func tearDown() async throws {
        manager?.disconnect()
        try await Task.sleep(for: .milliseconds(300))
    }

    func testShapesTextAndSpritesDraw() async throws {
        try await manager.draw([
            .clear,
            .rect(LensPoint(x: 41, y: 41), width: 30, height: 20, color: 0xFF0000, filled: true),
            .circle(center: LensPoint(x: 181, y: 81), radius: 12, color: 0x00FF00, filled: true),
            .line(from: LensPoint(x: 60, y: 200), to: LensPoint(x: 200, y: 200), color: 0x0000FF),
            .text("Hi", at: LensPoint(x: 100, y: 120), font: .bold, size: 16),
        ])
        try await until("the red box") { try await self.pixel(50, 50) == (255, 0, 0) }
        let green = try await pixel(180, 80)
        XCTAssertTrue(green == (0, 255, 0))
        let blue = try await pixel(120, 199)
        XCTAssertTrue(blue == (0, 0, 255))
        let sprite = try TxSprite.fromIndexedPngBytes(SDKDisplayTests.image("hotdog_4bit"), compress: true)
        try await manager.showSprite(sprite, at: LensPoint(x: 65, y: 65))
        try await until("the hot dog") { (try await self.lens()["lit"] as? Int ?? 0) > 6000 }
        XCTAssertFalse(events.contains { $0.contains("notice 6") }, events.description)
    }

    /// The scenario: an app sets brightness to 50 and the glasses report 50.
    func testBrightnessIsSetAndReadBack() async throws {
        try await manager.setBrightness(50)
        let fifty = try await manager.brightness()
        XCTAssertEqual(fifty, 50)
        try await manager.setBrightness(80)
        let eighty = try await manager.brightness()
        XCTAssertEqual(eighty, 80)
    }

    func testATextPageThenRowsStartFromAClearLens() async throws {
        let pages = TxTextPage(layout: CircularTextLayout(fontSize: 20), text: String(repeating: "Lorem ipsum dolor sit amet. ", count: 10))
        try await manager.showTextPage(try XCTUnwrap(pages.rasterizeNextPage()))
        try await until("the page") { (try await self.lens()["lit"] as? Int ?? 0) > 1500 }
        let page = try await lens()
        XCTAssertEqual(page["outside"] as? Int, 0)
        try await manager.show([LensRow(x: 40, y: 84, color: .white, text: "ROW")])
        try await until("only the row") { (try await self.lens()["rows"] as? [Int]) == [84] }
    }

    func testHUDBitmapDrawsOnHalo() async throws {
        let bitmap = HUDRenderer.render(mic: .listening, camera: .idle)
        try await manager.displayBitmap(bitmap, x: 9, y: 81)
        try await until("the icons") { (try await self.lens()["lit"] as? Int ?? 0) > 200 }
        let box = try await lens()["box"] as? [Int] ?? []
        XCTAssertGreaterThanOrEqual(box.first ?? 0, 8)
        XCTAssertGreaterThanOrEqual(box.dropFirst().first ?? 0, 80)
    }

    func testOneDrawingTooBigIsRefusedBeforeSending() async throws {
        let huge = TxSprite(width: 400, height: 400, numColors: 16, paletteData: Data(count: 48),
                            pixelData: Data(count: 400 * 400))
        do {
            try await manager.draw([.sprite(huge)])
            XCTFail("expected payloadTooLarge")
        } catch BrilliantError.payloadTooLarge {}
    }
}
