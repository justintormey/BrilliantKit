import Network
import XCTest
@testable import BrilliantKit

/// BrilliantBle and BrilliantMsg used the way brilliant_sdk's examples use them,
/// against the virtual Halo `Tools/halo-emulator/run.sh` starts. Skipped without it.
@MainActor
final class SDKVirtualHaloTests: XCTestCase {
    private var msg: BrilliantMsg!
    private var printed: [String] = []

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIRTUAL_HALO"] != nil, "run Tools/halo-emulator/run.sh")
        msg = BrilliantMsg(ble: BrilliantBle(transport: EmulatorTransport(ports: [18765])))
        let name = try await msg.connect(name: EmulatorTransport.glasses(port: 18765).name)
        XCTAssertEqual(name, "Halo 18765")
        XCTAssertEqual(msg.ble.type, .halo)
    }

    override func tearDown() async throws {
        if msg?.isConnected == true {
            try? await msg.ble.sendBreakSignal()
            try? await msg.ble.sendResetSignal()
        }
        await msg?.disconnect()
        try await Task.sleep(for: .milliseconds(300))
    }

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

    private func until(_ what: String, seconds: Double = 8, _ check: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Never happened: \(what)")
    }

    /// brilliant_msg/examples/plain_text.py, line for line.
    func testTheSDKPlainTextExample() async throws {
        let firmware = try await msg.ble.sendLua("print(frame.FIRMWARE_VERSION)", awaitPrint: true)
        XCTAssertFalse(firmware?.isEmpty ?? true)
        try await msg.printShortText("Loading...")
        try await msg.uploadStdLuaLibs(["data", "plain_text"])
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/plain_text_frame_app.lua")
        try await msg.uploadFrameApp(app)
        try await msg.startFrameApp()
        msg.attachPrintResponseHandler { [unowned self] in printed.append($0.trimmingCharacters(in: .newlines)) }

        try await msg.sendMessage(0x0a, TxPlainText(text: "Ken", x: 150, y: 50, paletteOffset: 1))
        // The example draws at x 150, y 50, and 60 pixels a line: the lit box ("box") shows each line arrive.
        try await until("Ken on the lens") { (try await self.lens()["box"] as? [Int]).map { $0.count == 4 && $0[1] < 60 } ?? false }
        try await msg.sendMessage(0x0a, TxPlainText(text: "Vega\nSagat\nBalrog", x: 150, y: 50, paletteOffset: 4))
        try await until("three lines on the lens") { ((try await self.lens()["box"] as? [Int])?.last ?? 0) > 170 }
        try await msg.ble.waitForAcks()
        XCTAssertEqual(printed, [], "no Lua errors")

        msg.detachPrintResponseHandler()
        try await msg.stopFrameApp()
    }

    /// brilliant_msg/examples/compress_decompress.py: LZ4 sent, unpacked by frame.compression, printed back.
    func testTheSDKCompressDecompressExample() async throws {
        let app = """
            function decomp_func(data)
                print(data)
            end
            frame.compression.process_function(decomp_func)
            function ble_func(data)
                frame.compression.decompress(data, 1024)
            end
            frame.bluetooth.receive_callback(ble_func)
            """
        try await msg.ble.uploadFileFromString(app, framePath: "frame_app.lua")
        _ = try await msg.ble.sendLua("require('frame_app');print(0)", awaitPrint: true)
        msg.attachPrintResponseHandler { [unowned self] in printed.append($0.trimmingCharacters(in: .newlines)) }
        let original = Data(String(repeating: "B", count: 100).utf8)
        XCTAssertLessThan(LZ4.compressFrame(original).count, 40)
        try await msg.ble.sendCompressedData(original)
        try await until("the text back") { self.printed.contains(String(repeating: "B", count: 100)) }
        msg.detachPrintResponseHandler()
    }

    func testFortyKilobytesUploadAndReadBack() async throws {
        let line = "-- caf\u{e9} \u{2603} \"quoted\" 'single' back\\slash\ttab\n"
        let content = String(repeating: line, count: 40 * 1024 / line.utf8.count + 1)
        XCTAssertGreaterThan(content.utf8.count, 40 * 1024)
        try await msg.ble.uploadFileFromString(content, framePath: "big.txt")
        let files = try await msg.ble.listFiles("/")
        XCTAssertEqual(files.first { $0.name == "big.txt" }?.size, content.utf8.count)
        let readBack = try await msg.ble.readFile("big.txt")
        XCTAssertEqual(readBack, content)
        try await msg.ble.removeFile("big.txt")
        let after = try await msg.ble.listFiles("/")
        XCTAssertNil(after.first { $0.name == "big.txt" })
    }

    func testTenKilobytesThroughDataLua() async throws {
        try await msg.uploadStdLuaLibs(["data"])
        try await msg.uploadFrameApp(source: """
            local data = require('data.min')
            print('ready')
            while true do
                for _, item in ipairs(data.process_raw_items()) do
                    local sum = 0
                    for i = 1, #item[2] do sum = (sum * 31 + item[2]:byte(i)) % 1000000007 end
                    print(item[1] .. ':' .. #item[2] .. ':' .. sum)
                end
                frame.sleep(0.005)
            end
            """)
        msg.attachPrintResponseHandler { [unowned self] in printed.append($0.trimmingCharacters(in: .newlines)) }
        try await msg.startFrameApp()
        let bytes: [UInt8] = (0..<10_240).map { (i: Int) -> UInt8 in UInt8((i * 7 + 3) % 256) }
        let payload = Data(bytes)
        try await msg.sendMessage(0x42, payload)
        try await msg.ble.waitForAcks()
        let sum: Int = bytes.reduce(0) { (total: Int, byte: UInt8) -> Int in (total * 31 + Int(byte)) % 1_000_000_007 }
        try await until("the whole message arrived") { self.printed.contains("66:\(payload.count):\(sum)") }
    }

    // MARK: - Display (0.12.0)

    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    /// The SDK's examples clear nothing first; the fixture script cleared its fresh
    /// emulator the same way, so both start from the same lens.
    private func startExample(_ app: String, libs: [String]) async throws {
        _ = try await msg.ble.sendLua("frame.display.clear() frame.display.set_font(0, 8, 1)")
        try await msg.uploadStdLuaLibs(libs)
        try await msg.uploadFrameApp(Self.fixtures.appendingPathComponent(app))
        try await msg.startFrameApp()
        msg.attachPrintResponseHandler { [unowned self] in printed.append($0.trimmingCharacters(in: .newlines)) }
    }

    /// brilliant_msg/examples/sprite_ind_png.py with Swift sprites: the lens
    /// matches Python's render of the same picture pixel for pixel.
    func testTheSDKSpriteExampleShowsWhatPythonShows() async throws {
        let renders = try SDKDisplayTests.fixture().renders["sprite_frame_app"] ?? []
        XCTAssertEqual(renders.count, 4)
        try await startExample("sprite_frame_app.lua", libs: ["data", "sprite"])
        for render in renders {
            try await msg.sendMessage(0x20, TxSprite.fromIndexedPngBytes(SDKDisplayTests.image(render.name)))
            try await until("\(render.name) as Python shows it") {
                (try await self.lens()["sha256"] as? String) == render.framebufferSha256
            }
        }
        XCTAssertEqual(printed, [], "no Lua errors")
        msg.detachPrintResponseHandler()
        try await msg.stopFrameApp()
    }

    /// brilliant_msg/examples/compressed_sprite_ind_png.py: the kit's LZ4 strips,
    /// decompressed by the glasses, give Python's render.
    func testTheSDKCompressedSpriteExampleShowsWhatPythonShows() async throws {
        let renders = try SDKDisplayTests.fixture().renders["compressed_prog_sprite_frame_app"] ?? []
        XCTAssertEqual(renders.count, 3)
        try await startExample("compressed_prog_sprite_frame_app.lua", libs: ["data", "image_sprite_block"])
        for render in renders {
            let block = TxImageSpriteBlock(image: try TxSprite.fromIndexedPngBytes(SDKDisplayTests.image(render.name), compress: true))
            try await msg.sendMessage(0x20, block)
            for line in block.spriteLines { try await msg.sendMessage(0x20, line) }
            try await until("\(render.name) as Python shows it") {
                (try await self.lens()["sha256"] as? String) == render.framebufferSha256
            }
        }
        XCTAssertEqual(printed, [], "no Lua errors")
        msg.detachPrintResponseHandler()
        try await msg.stopFrameApp()
    }

    /// A circular TxTextPage through the SDK's text_page.lua: nothing lands outside the round lens.
    func testACircularTextPageThroughTheSDKsTextPageLibrary() async throws {
        _ = try await msg.ble.sendLua("frame.display.clear()")
        try await msg.uploadStdLuaLibs(["data", "text_page"])
        try await msg.uploadFrameApp(source: """
            local data = require('data.min')
            local text_page = require('text_page.min')
            local page = nil
            frame.display.power_save(false)
            print('ready')
            while true do
                for _, item in ipairs(data.process_raw_items()) do
                    page = text_page.parse_text_page(item[2], page)
                    if text_page.is_complete(page) then
                        frame.display.clear()
                        text_page.draw(page)
                        print('drawn ' .. page.num_lines)
                    end
                end
                frame.sleep(0.005)
            end
            """)
        msg.attachPrintResponseHandler { [unowned self] in printed.append($0.trimmingCharacters(in: .newlines)) }
        try await msg.startFrameApp()
        let pages = TxTextPage(layout: CircularTextLayout(fontSize: 22),
                               text: String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 12))
        let page = try XCTUnwrap(pages.rasterizeNextPage())
        try await msg.sendMessage(0x20, page.pack())
        for sprite in page.rasterizedSprites { try await msg.sendMessage(0x20, sprite) }
        try await until("the page drawn") { self.printed.contains("drawn \(page.rasterizedSprites.count)") }
        let lens = try await lens()
        XCTAssertGreaterThan(lens["lit"] as? Int ?? 0, 1000)
        XCTAssertEqual(lens["outside"] as? Int, 0, "no line crosses the round edge")
        XCTAssertTrue(pages.hasMoreText, "the rest goes to the next page")
    }
}
