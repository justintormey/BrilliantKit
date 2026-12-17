import XCTest
@testable import BrilliantKit

final class LC3MicDecoderTests: XCTestCase {
    /// `count` frames of a 440 Hz tone, encoded as the glasses would.
    private func frames(_ count: Int, from start: Int = 0, encoder: LC3Encoder) throws -> [Data] {
        try (start..<start + count).map { f in
            let pcm = (0..<160).map { i in Int16(8000 * sin(2 * Double.pi * 440 * Double(f * 160 + i) / 16_000)) }
            return Data(try encoder.encode(pcm))
        }
    }

    func testSixFramesGive1920Bytes() throws {
        var decoder = LC3MicDecoder()
        let six = try frames(6, encoder: LC3Encoder())
        XCTAssertEqual(decoder.decode(frames: six.reduce(Data(), +)).count, 1920)
        // A part frame at the end is not decoded, and nothing at all gives nothing.
        XCTAssertEqual(decoder.decode(frames: six[0] + Data(count: 17)).count, 320)
        XCTAssertEqual(decoder.decode(frames: Data(count: 39)).count, 0)
        XCTAssertEqual(decoder.decode(frames: Data()).count, 0)
    }

    func testMatchesAPlainDecoder() throws {
        let encoded = try frames(12, encoder: LC3Encoder())
        var decoder = LC3MicDecoder()
        let plain = try LC3Decoder()
        let expected = try encoded.map { try plain.decode(frameData: $0) }.reduce(Data(), +)
        let got = decoder.decode(frames: encoded[0..<6].reduce(Data(), +)) + decoder.decode(frames: encoded[6..<12].reduce(Data(), +))
        XCTAssertEqual(got, expected)
    }

    func testLostFramesAreConcealedAndCapped() throws {
        let encoded = try frames(6, encoder: LC3Encoder())
        var decoder = LC3MicDecoder()
        XCTAssertEqual(decoder.decode(frames: encoded.reduce(Data(), +)).count, 1920)
        XCTAssertEqual(decoder.conceal(frames: 6).count, 6 * 320)
        // More than 30 frames (300 ms) is capped.
        XCTAssertEqual(decoder.conceal(frames: 99).count, 30 * 320)
        XCTAssertEqual(decoder.conceal(frames: 0).count, 0)
    }

    func testResetStartsAFreshCodec() throws {
        let encoder = try LC3Encoder()
        var decoder = LC3MicDecoder()
        _ = decoder.decode(frames: try frames(6, encoder: encoder).reduce(Data(), +))
        decoder.reset()
        let restarted = try frames(6, encoder: LC3Encoder())
        let fresh = try LC3Decoder()
        let expected = try restarted.map { try fresh.decode(frameData: $0) }.reduce(Data(), +)
        XCTAssertEqual(decoder.decode(frames: restarted.reduce(Data(), +)), expected)
    }
}
