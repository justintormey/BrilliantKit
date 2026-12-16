import Foundation

/// Audio resampling utilities for Brilliant Labs glasses + Gemini.
///
/// `upsample8kTo16k` is a Swift port of CitizenOneX's `audio_upsampler.dart`
/// (BSD-3-Clause, see THIRD_PARTY_NOTICES.md). Frame's microphone outputs 8 kHz PCM16; Halo's mic
/// is configurable (16 kHz observed in the SDK tests). Gemini's Multimodal Live
/// API requires ≥16 kHz input and replies at 24 kHz.
///
/// Despite the name it converts both ways: up (8 to 16 kHz, 16 to 24 kHz) and
/// down (24 to 16 kHz). All functions are static and take or return 16-bit
/// little-endian mono PCM.
public struct AudioUpsampler {
    /// Upsample 8 kHz PCM to 16 kHz using linear interpolation.
    /// Input/output: 16-bit signed little-endian PCM.
    public static func upsample8kTo16k(_ input: Data) -> Data {
        let sampleCount = input.count / 2
        // Empty/odd-byte input → nothing to do. Guards the `0..<(sampleCount-1)`
        // loop below, which would trap on a negative range when sampleCount == 0.
        guard sampleCount > 0 else { return Data() }
        var inputSamples: [Int16] = []
        inputSamples.reserveCapacity(sampleCount)

        for i in 0..<sampleCount {
            let offset = i * 2
            let low = input[offset]
            let high = input[offset + 1]

            // Combine bytes to form Int16 (little-endian), preserving sign.
            let unsigned = UInt16(low) | (UInt16(high) << 8)
            let sample = Int16(bitPattern: unsigned)

            inputSamples.append(sample)
        }

        // Upsample by 2x using linear interpolation.
        var outputSamples: [Int16] = []
        outputSamples.reserveCapacity(sampleCount * 2)

        for i in 0..<(sampleCount - 1) {
            let current = inputSamples[i]
            let next = inputSamples[i + 1]

            outputSamples.append(current)

            let interpolated = (Int32(current) + Int32(next)) / 2
            outputSamples.append(Int16(interpolated))
        }

        // Add last sample twice to keep the 2x length exact.
        if let lastSample = inputSamples.last {
            outputSamples.append(lastSample)
            outputSamples.append(lastSample)
        }

        return encode(outputSamples)
    }

    /// Upsample 16 kHz samples to 24 kHz PCM (16-bit little-endian) by linear
    /// interpolation, as when sound meant for the glasses plays on the iPhone.
    public static func upsample16kTo24k(_ samples: [Int16]) -> Data {
        guard !samples.isEmpty else { return Data() }
        let count = samples.count * 3 / 2
        var output: [Int16] = []
        output.reserveCapacity(count)
        for j in 0..<count {
            let position = j * 2   // in thirds of an input sample
            let i = position / 3, fraction = Int32(position % 3)
            let a = Int32(samples[i]), b = Int32(samples[min(i + 1, samples.count - 1)])
            output.append(Int16(a + (b - a) * fraction / 3))
        }
        return encode(output)
    }

    /// Downsample 24 kHz PCM to 16 kHz (e.g. routing Gemini's reply to a
    /// 16 kHz sink). Approximate 2:3 resampler via fractional linear interpolation.
    public static func downsample24kTo16k(_ input: Data) -> Data {
        let sampleCount = input.count / 2
        guard sampleCount > 0 else { return Data() }
        var inputSamples: [Int16] = []
        inputSamples.reserveCapacity(sampleCount)

        for i in 0..<sampleCount {
            let offset = i * 2
            let low = input[offset]
            let high = input[offset + 1]

            let unsigned = UInt16(low) | (UInt16(high) << 8)
            let sample = Int16(bitPattern: unsigned)

            inputSamples.append(sample)
        }

        var outputSamples: [Int16] = []
        let ratio = 16000.0 / 24000.0
        let outputCount = Int(Double(sampleCount) * ratio)
        outputSamples.reserveCapacity(outputCount)

        for i in 0..<outputCount {
            let sourceIndex = Double(i) / ratio
            let index = Int(sourceIndex)
            let fraction = sourceIndex - Double(index)

            if index + 1 < sampleCount {
                let current = Double(inputSamples[index])
                let next = Double(inputSamples[index + 1])
                let interpolated = current + (next - current) * fraction
                outputSamples.append(Int16(interpolated))
            } else if index < sampleCount {
                outputSamples.append(inputSamples[index])
            }
        }

        return encode(outputSamples)
    }

    /// Encode an Int16 sample array back to little-endian PCM `Data`.
    private static func encode(_ samples: [Int16]) -> Data {
        var outputData = Data()
        outputData.reserveCapacity(samples.count * 2)

        for sample in samples {
            let unsigned = UInt16(bitPattern: sample)
            outputData.append(UInt8(unsigned & 0xFF))
            outputData.append(UInt8((unsigned >> 8) & 0xFF))
        }

        return outputData
    }
}
