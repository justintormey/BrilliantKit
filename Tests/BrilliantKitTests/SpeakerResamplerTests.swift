import XCTest
@testable import BrilliantKit

final class SpeakerResamplerTests: XCTestCase {
    /// One second of a sine at 24 kHz, as Int16 little-endian bytes.
    private func sine(_ hz: Double, seconds: Double = 1, amplitude: Double = 12_000) -> Data {
        let count = Int(24_000 * seconds)
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let value = Int16(sin(2 * .pi * hz * Double(i) / 24_000) * amplitude)
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Fed in 50 ms chunks, the way Gemini's audio arrives.
    private func resample(_ pcm: Data, chunk: Int = 2400) -> [Int16] {
        let resampler = SpeakerResampler()
        var out: [Int16] = []
        var start = 0
        while start < pcm.count {
            out += resampler.convert(pcm.subdata(in: start..<min(pcm.count, start + chunk)))
            start += chunk
        }
        return out
    }

    private func rms(_ samples: ArraySlice<Int16>) -> Double {
        sqrt(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(1, samples.count)))
    }

    func testOneKilohertzStaysOneKilohertzAtTwoThirdsTheLength() {
        let out = resample(sine(1000))
        XCTAssertEqual(Double(out.count), 16_000, accuracy: 160)   // within one 10 ms frame
        // Zero crossings over the middle 0.8 s: 1600 for 1 kHz.
        let middle = out[1600..<14_400]
        let crossings = zip(middle.dropLast(), middle.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(Double(crossings), 1600, accuracy: 16)
        XCTAssertEqual(rms(middle), 12_000 / 2.squareRoot(), accuracy: 12_000 * 0.1)
    }

    func testTenKilohertzIsFilteredOutNotFoldedBack() {
        let input = sine(10_000)
        let out = resample(input)
        let inputRMS = 12_000 / 2.squareRoot()
        let outputRMS = rms(out[1600..<14_400])
        // A plain 2-of-3 decimation would fold it back to 6 kHz at full level.
        XCTAssertLessThan(20 * log10(max(outputRMS, 1) / inputRMS), -30, "output RMS \(outputRMS)")
    }

    func testResetStartsAFreshStream() {
        let resampler = SpeakerResampler()
        _ = resampler.convert(sine(1000, seconds: 0.1))
        resampler.reset()
        let out = resampler.convert(sine(1000, seconds: 0.5))
        XCTAssertEqual(Double(out.count), 8000, accuracy: 160)
        XCTAssertTrue(resampler.convert(Data()).isEmpty)
    }
}
