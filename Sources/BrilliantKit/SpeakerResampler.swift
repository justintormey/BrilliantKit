import AVFoundation

/// Turns Gemini's 24 kHz mono 16-bit PCM into the 16 kHz the glasses' LC3
/// stream takes. A streaming `AVAudioConverter` with an anti-alias filter:
/// content above 8 kHz is removed rather than folded back as audible noise.
/// Keeps its filter state between chunks, so one reply is one stream.
///
/// Minimum phase: its filter holds back almost nothing, so the end of a reply
/// comes out with the reply. The linear-phase "mastering" filter at full quality
/// keeps about 36 ms back until more sound arrives.
final class SpeakerResampler {
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter
    private let ratio: Double

    init(from: Double = 24_000, to: Double = 16_000) {
        // Float32 inside: the converter filters best there.
        input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from, channels: 1, interleaved: false)!
        output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: to, channels: 1, interleaved: false)!
        converter = Self.makeConverter(input, output)
        ratio = to / from
    }

    private static func makeConverter(_ input: AVAudioFormat, _ output: AVAudioFormat) -> AVAudioConverter {
        let converter = AVAudioConverter(from: input, to: output)!
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_MinimumPhase
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        return converter
    }

    /// Converts one chunk of Int16 little-endian PCM, about two thirds as many samples out.
    func convert(_ pcm: Data) -> [Int16] {
        let count = pcm.count / 2
        guard count > 0, let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(count)),
              let samples = source.floatChannelData?[0] else { return [] }
        pcm.withUnsafeBytes { raw in
            for i in 0..<count {
                samples[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        source.frameLength = AVAudioFrameCount(count)

        let capacity = AVAudioFrameCount(Double(count) * ratio) + 256
        guard let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        var given = false
        var error: NSError?
        let status = converter.convert(to: target, error: &error) { _, state in
            if given {
                state.pointee = .noDataNow
                return nil
            }
            given = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, let out = target.floatChannelData?[0] else { return [] }
        return (0..<Int(target.frameLength)).map { i in
            Int16(max(-32768, min(32767, (out[i] * 32768).rounded())))
        }
    }

    /// Forgets the filter state, for a new reply after a flush.
    func reset() {
        converter.reset()
    }
}
