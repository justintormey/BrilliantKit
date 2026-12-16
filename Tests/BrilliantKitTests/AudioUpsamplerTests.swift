import XCTest
@testable import BrilliantKit

final class AudioUpsamplerTests: XCTestCase {

    // MARK: - Helpers

    private func makePCM(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            let u = UInt16(bitPattern: s)
            data.append(UInt8(u & 0xFF))
            data.append(UInt8((u >> 8) & 0xFF))
        }
        return data
    }

    private func decodePCM(_ data: Data) -> [Int16] {
        let count = data.count / 2
        return (0..<count).map { i in
            let u = UInt16(data[i * 2]) | (UInt16(data[i * 2 + 1]) << 8)
            return Int16(bitPattern: u)
        }
    }

    // MARK: - Regression: empty input must NOT trap

    /// Guards an old crash: empty input made the
    /// upsample loop `0..<(sampleCount-1)` a negative range and trapped. A
    /// zero-length BLE audio chunk is a real runtime case.
    func testUpsampleEmptyInputDoesNotCrash() {
        XCTAssertTrue(AudioUpsampler.upsample8kTo16k(Data()).isEmpty)
    }

    func testDownsampleEmptyInputDoesNotCrash() {
        XCTAssertTrue(AudioUpsampler.downsample24kTo16k(Data()).isEmpty)
    }

    // MARK: - upsample8kTo16k

    func testUpsampleOutputSizeIsDoubled() {
        let input = makePCM([100, 200, 300, 400])
        XCTAssertEqual(AudioUpsampler.upsample8kTo16k(input).count, input.count * 2)
    }

    func testUpsampleSingleSample() {
        let output = AudioUpsampler.upsample8kTo16k(makePCM([1000]))
        let samples = decodePCM(output)
        XCTAssertEqual(samples, [1000, 1000])
    }

    func testUpsampleOriginalSamplesPreservedAtEvenIndices() {
        let output = AudioUpsampler.upsample8kTo16k(makePCM([0, 200, 400, 600]))
        let s = decodePCM(output)
        XCTAssertEqual(s[0], 0)
        XCTAssertEqual(s[2], 200)
        XCTAssertEqual(s[4], 400)
        XCTAssertEqual(s[6], 600)
    }

    func testUpsampleInterpolatedSamplesAreMidpoints() {
        let s = decodePCM(AudioUpsampler.upsample8kTo16k(makePCM([0, 200])))
        XCTAssertEqual(s[0], 0)
        XCTAssertEqual(s[1], 100)   // (0 + 200) / 2
        XCTAssertEqual(s[2], 200)
        XCTAssertEqual(s[3], 200)   // last duplicated
    }

    func testUpsampleNegativeValues() {
        let s = decodePCM(AudioUpsampler.upsample8kTo16k(makePCM([-100, -200, -300])))
        XCTAssertEqual(s[0], -100)
        XCTAssertEqual(s[1], -150)  // (-100 + -200) / 2
        XCTAssertEqual(s[2], -200)
    }

    func testUpsampleSilenceStaysSilent() {
        let s = decodePCM(AudioUpsampler.upsample8kTo16k(makePCM([0, 0, 0, 0])))
        XCTAssertTrue(s.allSatisfy { $0 == 0 })
    }

    // MARK: - downsample24kTo16k

    func testDownsampleOutputSizeIsApproximatelyTwoThirds() {
        let inputCount = 24
        let output = AudioUpsampler.downsample24kTo16k(makePCM([Int16](repeating: 100, count: inputCount)))
        let expected = Int(Double(inputCount) * (16000.0 / 24000.0))
        XCTAssertEqual(output.count / 2, expected, accuracy: 1)
    }

    func testDownsampleSilenceStaysSilent() {
        let s = decodePCM(AudioUpsampler.downsample24kTo16k(makePCM([Int16](repeating: 0, count: 60))))
        XCTAssertTrue(s.allSatisfy { $0 == 0 })
    }

    func testUpsample16kTo24kIsThreeHalvesAndInterpolates() {
        XCTAssertEqual(AudioUpsampler.upsample16kTo24k([]), Data())
        let out = decodePCM(AudioUpsampler.upsample16kTo24k([0, 300, 600, 900]))
        XCTAssertEqual(out, [0, 200, 400, 600, 800, 900])
    }
}
