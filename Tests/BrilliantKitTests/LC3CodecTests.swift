import XCTest
import Foundation
import CLC3
@testable import BrilliantKit

final class LC3CodecTests: XCTestCase {

    private func sine(_ hz: Double, frame f: Int, amplitude: Double = 10_000) -> [Int16] {
        (0..<160).map { i in Int16(amplitude * sin(2 * Double.pi * hz * Double(f * 160 + i) / 16_000)) }
    }

    private func bytes(_ samples: [Int16]) -> Data { samples.withUnsafeBytes { Data($0) } }

    func testHaloConstants() {
        XCTAssertEqual(LC3Configuration.halo.samplesPerFrame, 160)
        XCTAssertEqual(LC3Configuration.halo.bytesPerFrame, 40)
        XCTAssertEqual(LC3Configuration.halo.delaySamples, 40) // 2.5 ms
        XCTAssertEqual(lc3_resolve_bitrate(10_000, 40), 32_000)
        XCTAssertEqual(lc3_delay_samples(10_000, 16_000), 40)
        XCTAssertGreaterThan(lc3_encoder_size(10_000, 16_000), 0)
        XCTAssertGreaterThan(lc3_decoder_size(10_000, 16_000), 0)
    }

    func testEveryFrameIs40Bytes() throws {
        let enc = try LC3Encoder()
        for f in 0..<50 {
            // Tone, noise-like and silent frames.
            let pcm: [Int16]
            switch f % 3 {
            case 0: pcm = sine(440 + Double(f * 37), frame: f)
            case 1: pcm = (0..<160).map { Int16(truncatingIfNeeded: ($0 &* 7919 &+ f &* 104_729) % 20_000 - 10_000) }
            default: pcm = [Int16](repeating: 0, count: 160)
            }
            XCTAssertEqual(try enc.encode(pcm).count, 40)
        }
    }

    func testRoundTrip1kHzSine() throws {
        let enc = try LC3Encoder(), dec = try LC3Decoder()
        let frames = 100, delay = LC3Configuration.halo.delaySamples
        var input = [Int16](), output = [Int16]()
        for f in 0..<frames {
            let pcm = sine(1000, frame: f)
            input += pcm
            let out = try dec.decode(try enc.encode(pcm))
            XCTAssertEqual(out.count, 160)
            output += out
        }
        // Compare after the codec delay, skipping 10 warm-up frames.
        var sig = 0.0, err = 0.0
        for i in 1600..<(frames * 160 - delay) {
            let a = Double(input[i]), b = Double(output[i + delay])
            sig += a * a
            err += (a - b) * (a - b)
        }
        XCTAssertGreaterThan(10 * log10(sig / err), 20)
    }

    func testLostFrameIsConcealed() throws {
        let enc = try LC3Encoder(), dec = try LC3Decoder()
        XCTAssertEqual(try dec.decode(nil).count, 160)
        for f in 0..<5 { _ = try dec.decode(try enc.encode(sine(500, frame: f))) }
        let concealed = try dec.decode(nil)
        XCTAssertEqual(concealed.count, 160)
        XCTAssertEqual(try dec.decode(frameData: nil).count, 320)
    }

    func testWrongSampleCountThrows() throws {
        let enc = try LC3Encoder()
        XCTAssertThrowsError(try enc.encode([Int16](repeating: 0, count: 159))) { error in
            XCTAssertEqual(error as? LC3Error, .wrongSampleCount(expected: 160, got: 159))
        }
        XCTAssertThrowsError(try enc.encode(pcmData: Data(count: 318)))
    }

    func testDataOverloadsMatchArrays() throws {
        let encA = try LC3Encoder(), encD = try LC3Encoder()
        let decA = try LC3Decoder(), decD = try LC3Decoder()
        for f in 0..<20 {
            let pcm = sine(700, frame: f)
            let frameA = try encA.encode(pcm)
            // Odd offset into a bigger buffer: the unaligned path must give the same frame.
            let padded = Data([0]) + bytes(pcm)
            let frameD = try encD.encode(pcmData: f % 2 == 0 ? bytes(pcm) : padded.dropFirst())
            XCTAssertEqual(Data(frameA), frameD)
            XCTAssertEqual(bytes(try decA.decode(frameA)), try decD.decode(frameData: frameD))
        }
    }

    func testSilenceFrame() throws {
        XCTAssertEqual(LC3Encoder.silenceFrame.count, 40)
        XCTAssertEqual(LC3Encoder.silenceFrame, try LC3Encoder().encode([Int16](repeating: 0, count: 160)))
        let dec = try LC3Decoder()
        for _ in 0..<3 {
            XCTAssertTrue(try dec.decode(LC3Encoder.silenceFrame).allSatisfy { abs(Int($0)) < 8 })
        }
    }

    func testEncodesFasterThanRealTime() throws {
        let enc = try LC3Encoder()
        let pcm = (0..<160).map { Int16(truncatingIfNeeded: $0 &* 397) }
        let start = ContinuousClock.now
        for _ in 0..<1000 { _ = try enc.encode(pcm) } // 10 s of audio
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }
}
