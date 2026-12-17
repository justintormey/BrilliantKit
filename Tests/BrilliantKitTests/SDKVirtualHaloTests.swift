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
}
