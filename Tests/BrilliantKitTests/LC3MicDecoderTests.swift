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

    private func packet(_ sequence: UInt8, _ frames: ArraySlice<Data>) -> Data {
        Data([sequence]) + frames.reduce(Data(), +)
    }

    func testSixFramesGive1920Bytes() throws {
        var decoder = LC3MicDecoder()
        let six = try frames(6, encoder: LC3Encoder())
        XCTAssertEqual(decoder.decode(packet: packet(0, six[...])).count, 1920)
        // A part frame at the end is not decoded, and nothing at all gives nothing.
        XCTAssertEqual(decoder.decode(packet: packet(1, six[0..<1]) + Data(count: 17)).count, 320)
        XCTAssertEqual(decoder.decode(packet: Data([2]) + Data(count: 39)).count, 0)
        XCTAssertEqual(decoder.decode(packet: Data()).count, 0)
    }

    func testMatchesAPlainDecoder() throws {
        let encoded = try frames(12, encoder: LC3Encoder())
        var decoder = LC3MicDecoder()
        let plain = try LC3Decoder()
        let expected = try encoded.map { try plain.decode(frameData: $0) }.reduce(Data(), +)
        let got = decoder.decode(packet: packet(0, encoded[0..<6])) + decoder.decode(packet: packet(1, encoded[6..<12]))
        XCTAssertEqual(got, expected)
    }

    func testALostPacketIsConcealedFrameForFrame() throws {
        let encoded = try frames(18, encoder: LC3Encoder())
        var decoder = LC3MicDecoder()
        XCTAssertEqual(decoder.decode(packet: packet(10, encoded[0..<6])).count, 1920)
        // Packet 11 was lost: its 6 frames come back as concealment ahead of packet 12.
        let after = decoder.decode(packet: packet(12, encoded[12..<18]))
        XCTAssertEqual(after.count, (6 + 6) * 320)
    }

    func testGapsWrapAndAreCapped() throws {
        let encoded = try frames(12, encoder: LC3Encoder())
        var decoder = LC3MicDecoder()
        _ = decoder.decode(packet: packet(254, encoded[0..<6]))
        // 255 and 0 lost: the sequence wraps, so the gap is 2 packets.
        XCTAssertEqual(decoder.decode(packet: packet(1, encoded[6..<7])).count, (12 + 1) * 320)
        // 99 lost one-frame packets: capped at 30 frames (300 ms).
        XCTAssertEqual(decoder.decode(packet: packet(101, encoded[7..<8])).count, (30 + 1) * 320)
        // The same packet again is not a gap.
        XCTAssertEqual(decoder.decode(packet: packet(101, encoded[8..<9])).count, 320)
    }

    func testResetAfterStopForgetsTheSequence() throws {
        let encoder = try LC3Encoder()
        var decoder = LC3MicDecoder()
        _ = decoder.decode(packet: packet(0, try frames(6, encoder: encoder)[...]))
        _ = decoder.decode(packet: packet(1, try frames(6, from: 6, encoder: encoder)[...]))
        decoder.reset()
        // A new stream starts again at 0: no gap, and a fresh codec state.
        let restarted = try frames(6, encoder: LC3Encoder())
        let fresh = try LC3Decoder()
        let expected = try restarted.map { try fresh.decode(frameData: $0) }.reduce(Data(), +)
        XCTAssertEqual(decoder.decode(packet: packet(0, restarted[...])), expected)
    }
}
