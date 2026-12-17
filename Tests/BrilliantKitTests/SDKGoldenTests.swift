import XCTest
@testable import BrilliantKit

/// BrilliantBle and the Tx messages against bytes recorded from brilliant_sdk's own
/// Python code (`Tools/sdk-golden/make_fixtures.py` writes `Fixtures/sdk_golden.json`).
@MainActor
final class SDKGoldenTests: XCTestCase {
    private struct Golden: Decodable {
        struct Message: Decodable { let device: String; let mtu: Int; let code: UInt8; let size: Int; let writes: [String] }
        struct Upload: Decodable { let mtu: Int; let path: String; let content: String; let writes: [String] }
        struct Tx: Decodable { let name: String; let fields: [String: Field]; let bytes: String }
        struct Wav: Decodable { let pcm: String; let rate: Int; let bits: Int; let wav: String }
        let sdk: String
        let bleWriteSize: [String: Int]
        let messages: [Message]
        let uploads: [Upload]
        let tx: [Tx]
        let wav: [Wav]
    }

    private enum Field: Decodable {
        case int(Int), bool(Bool), string(String)
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
            else if let int = try? value.decode(Int.self) { self = .int(int) }
            else { self = .string(try value.decode(String.self)) }
        }
        var int: Int { if case .int(let v) = self { return v }; return 0 }
        var bool: Bool { if case .bool(let v) = self { return v }; return false }
        var string: String { if case .string(let v) = self { return v }; return "" }
    }

    private func golden() throws -> Golden {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sdk_golden.json")
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }

    /// Records writes, and answers the way the fixture script's stand-in client did:
    /// data.lua's ACK for a data packet, "1" or "nil" for a Lua line.
    private final class Recorder: GlassesTransport {
        var onEvent: ((GlassesTransportEvent) -> Void)?
        let mtu: Int
        let device: BrilliantDeviceType
        var writes: [Data] = []
        init(mtu: Int, device: BrilliantDeviceType) { self.mtu = mtu; self.device = device }
        func startDiscovery() {}
        func stopDiscovery() {}
        func connect(to id: UUID) { onEvent?(.linked(device)) }
        func disconnect() {}
        var maxWriteLength: Int { mtu - 3 }
        func writeSpeaker(_ data: Data) async throws {}
        func write(_ data: Data, acknowledged: Bool) async throws {
            writes.append(data)
            let answer: [UInt8]
            if data[0] == 1 {
                answer = [1, 1, 0, 0]
            } else if data[0] >= 0x20 {
                answer = Array((data.suffix(10) == Data("print(nil)".utf8) ? "nil" : "1").utf8)
            } else { return }
            Task { @MainActor in self.onEvent?(.received(Data(answer))) }
        }
    }

    private func ble(mtu: Int, device: BrilliantDeviceType) -> (BrilliantBle, Recorder) {
        let recorder = Recorder(mtu: mtu, device: device)
        let ble = BrilliantBle(link: recorder)
        ble.link(to: DiscoveredGlasses(id: UUID(), name: "Golden"))
        return (ble, recorder)
    }

    private func payload(_ count: Int) -> Data {
        Data((0..<count).map { (i: Int) -> UInt8 in UInt8((i * 7 + 3) % 256) })
    }

    func testFixturesComeFromTheVendoredCommit() throws {
        let vendored = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/BrilliantKit/Resources/sdk-lua/VENDORED.md")
        let commit = try XCTUnwrap(try golden().sdk.split(separator: " ").last)
        XCTAssertTrue(try String(contentsOf: vendored, encoding: .utf8).contains(commit), "regenerate the fixtures at the vendored commit")
    }

    func testBleWriteSize() throws {
        for (max, size) in try golden().bleWriteSize {
            XCTAssertEqual(BrilliantBle.bleWriteSize(Int(max)!), size, "ble_write_size(\(max))")
        }
    }

    func testSendMessageWritesWhatTheSDKWrites() async throws {
        let messages = try golden().messages
        XCTAssertEqual(messages.count, 24)
        for message in messages {
            let (ble, recorder) = ble(mtu: message.mtu, device: message.device == "Halo" ? .halo : .frame)
            try await ble.sendMessage(message.code, payload(message.size))
            try await ble.waitForAcks()
            XCTAssertEqual(recorder.writes.map(\.hex), message.writes,
                           "\(message.device) mtu \(message.mtu) code \(message.code) size \(message.size)")
        }
    }

    func testUploadWritesWhatTheSDKWrites() async throws {
        for upload in try golden().uploads {
            let (ble, recorder) = ble(mtu: upload.mtu, device: .halo)
            try await ble.uploadFileFromString(upload.content, framePath: upload.path)
            XCTAssertEqual(recorder.writes.map { String(decoding: $0, as: UTF8.self) }, upload.writes, "mtu \(upload.mtu)")
        }
    }

    func testTxMessagesPackLikeTheSDK() throws {
        for tx in try golden().tx {
            let f = tx.fields
            let packed: Data
            switch tx.name {
            case "TxPlainText":
                packed = TxPlainText(text: f["text"]!.string, x: f["x"]!.int, y: f["y"]!.int,
                                     paletteOffset: f["palette_offset"]!.int, spacing: f["spacing"]!.int).pack()
            case "TxCode":
                packed = TxCode(value: f["value"]!.int).pack()
            case "TxCaptureSettings":
                packed = TxCaptureSettings(resolution: f["resolution"]!.int, qualityIndex: f["quality_index"]!.int,
                                           pan: f["pan"]!.int, raw: f["raw"]!.bool).pack()
            default:
                XCTFail(tx.name); continue
            }
            XCTAssertEqual(packed.hex, tx.bytes, "\(tx.name) \(f)")
        }
    }

    func testWavLikeTheSDK() throws {
        for wav in try golden().wav {
            XCTAssertEqual(RxAudio.toWavBytes(Data(hex: wav.pcm), sampleRate: wav.rate, bitsPerSample: wav.bits).hex, wav.wav)
        }
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
