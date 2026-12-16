import Foundation
import CLC3

/// Errors from the LC3 encoder and decoder.
public enum LC3Error: Error, Equatable {
    /// liblc3 cannot use this rate, frame length or bitrate.
    case unsupportedConfiguration
    /// The encoder was given a different number of samples than one frame holds.
    case wrongSampleCount(expected: Int, got: Int)
    /// liblc3 returned this error code.
    case codecFailed(Int32)
}

/// One LC3 stream setup. The Halo uses `.halo` in both directions:
/// 16 kHz mono, 10 ms frames, 32 kbps, so 160 samples and 40 bytes per frame.
public struct LC3Configuration: Sendable, Equatable {
    /// Samples per second.
    public var sampleRateHz: Int32
    /// Frame length in microseconds (7500 or 10000).
    public var frameDurationUs: Int32
    /// Bits per second.
    public var bitrate: Int32

    /// Makes a setup. The defaults are Halo's.
    public init(sampleRateHz: Int32 = 16_000, frameDurationUs: Int32 = 10_000, bitrate: Int32 = 32_000) {
        self.sampleRateHz = sampleRateHz
        self.frameDurationUs = frameDurationUs
        self.bitrate = bitrate
    }

    /// Halo's setup in both directions: 16 kHz, 10 ms, 32 kbps.
    public static let halo = LC3Configuration()

    /// Int16 samples in one frame (160 for `.halo`). 0 or less means the setup is not supported.
    public var samplesPerFrame: Int { Int(lc3_frame_samples(frameDurationUs, sampleRateHz)) }
    /// Encoded bytes in one frame (40 for `.halo`). 0 or less means the setup is not supported.
    public var bytesPerFrame: Int { Int(lc3_frame_bytes(frameDurationUs, bitrate)) }
    /// The codec's own delay, in samples (40, or 2.5 ms, for `.halo`).
    public var delaySamples: Int { Int(lc3_delay_samples(frameDurationUs, sampleRateHz)) }
}

/// Encodes 16-bit mono PCM into LC3 frames, using Google's liblc3.
/// Keeps state between frames, so use one encoder per stream, from one thread or actor at a time.
public final class LC3Encoder {
    /// The setup this encoder was made with.
    public let configuration: LC3Configuration
    private let mem: UnsafeMutableRawPointer
    private let handle: lc3_encoder_t

    /// Makes an encoder. Throws `LC3Error.unsupportedConfiguration` for a setup
    /// liblc3 cannot use.
    /// - Parameter disableLTPF: turns off the long-term postfilter.
    public init(_ configuration: LC3Configuration = .halo, disableLTPF: Bool = false) throws {
        let size = Int(lc3_encoder_size(configuration.frameDurationUs, configuration.sampleRateHz))
        guard size > 0, configuration.samplesPerFrame > 0, configuration.bytesPerFrame > 0 else {
            throw LC3Error.unsupportedConfiguration
        }
        mem = .allocate(byteCount: size, alignment: 16)
        guard let h = lc3_setup_encoder(configuration.frameDurationUs, configuration.sampleRateHz, 0, mem) else {
            mem.deallocate()
            throw LC3Error.unsupportedConfiguration
        }
        handle = h
        self.configuration = configuration
        if disableLTPF { lc3_encoder_disable_ltpf(h) }
    }

    deinit { mem.deallocate() }

    /// One `.halo` frame of silence (160 zero samples), encoded once by a fresh encoder.
    /// The speaker pacer writes it to keep the glasses' stream going between replies.
    public static let silenceFrame: [UInt8] = {
        guard let encoder = try? LC3Encoder(),
              let frame = try? encoder.encode([Int16](repeating: 0, count: encoder.configuration.samplesPerFrame))
        else { return [] }
        return frame
    }()

    /// Encodes exactly `samplesPerFrame` samples into one frame of `bytesPerFrame` bytes.
    public func encode(_ pcm: [Int16]) throws -> [UInt8] {
        try pcm.withUnsafeBufferPointer { try encode(samples: $0) }
    }

    /// Same as `encode(_:)`, for PCM held as bytes (Int16, little-endian, `2 × samplesPerFrame` bytes).
    public func encode(pcmData: Data) throws -> Data {
        let n = configuration.samplesPerFrame
        guard pcmData.count == n * 2 else {
            throw LC3Error.wrongSampleCount(expected: n, got: pcmData.count / 2)
        }
        let frame: [UInt8] = try pcmData.withUnsafeBytes { raw in
            if let base = raw.baseAddress, Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                return try encode(samples: raw.bindMemory(to: Int16.self))
            }
            // Unaligned slice: copy into an aligned buffer first.
            var copy = [Int16](repeating: 0, count: n)
            _ = copy.withUnsafeMutableBytes { raw.copyBytes(to: $0) }
            return try copy.withUnsafeBufferPointer { try encode(samples: $0) }
        }
        return Data(frame)
    }

    private func encode(samples: UnsafeBufferPointer<Int16>) throws -> [UInt8] {
        let n = configuration.samplesPerFrame, nbytes = configuration.bytesPerFrame
        guard samples.count == n else { throw LC3Error.wrongSampleCount(expected: n, got: samples.count) }
        var out = [UInt8](repeating: 0, count: nbytes)
        let rc = out.withUnsafeMutableBytes { o in
            lc3_encode(handle, LC3_PCM_FORMAT_S16, samples.baseAddress, 1, Int32(nbytes), o.baseAddress)
        }
        guard rc == 0 else { throw LC3Error.codecFailed(rc) }
        return out
    }
}

/// Decodes LC3 frames into 16-bit mono PCM, using Google's liblc3.
/// Keeps state between frames, so use one decoder per stream, from one thread or actor at a time,
/// and make a new one when the stream restarts.
public final class LC3Decoder {
    /// The setup this decoder was made with.
    public let configuration: LC3Configuration
    private let mem: UnsafeMutableRawPointer
    private let handle: lc3_decoder_t

    /// Makes a decoder. Throws `LC3Error.unsupportedConfiguration` for a setup
    /// liblc3 cannot use.
    public init(_ configuration: LC3Configuration = .halo) throws {
        let size = Int(lc3_decoder_size(configuration.frameDurationUs, configuration.sampleRateHz))
        guard size > 0, configuration.samplesPerFrame > 0 else { throw LC3Error.unsupportedConfiguration }
        mem = .allocate(byteCount: size, alignment: 16)
        guard let h = lc3_setup_decoder(configuration.frameDurationUs, configuration.sampleRateHz, 0, mem) else {
            mem.deallocate()
            throw LC3Error.unsupportedConfiguration
        }
        handle = h
        self.configuration = configuration
    }

    deinit { mem.deallocate() }

    /// Decodes one frame into `samplesPerFrame` samples. Pass `nil` for a lost frame: the codec
    /// then conceals the gap (packet-loss concealment). A damaged frame is concealed the same way.
    public func decode(_ frame: [UInt8]?) throws -> [Int16] {
        guard let frame else { return try decode(bytes: nil) }
        return try frame.withUnsafeBytes { try decode(bytes: $0) }
    }

    /// Same as `decode(_:)`, with the frame and the result as bytes (Int16, little-endian).
    public func decode(frameData: Data?) throws -> Data {
        let pcm: [Int16]
        if let frameData {
            pcm = try frameData.withUnsafeBytes { try decode(bytes: $0) }
        } else {
            pcm = try decode(bytes: nil)
        }
        return pcm.withUnsafeBytes { Data($0) }
    }

    private func decode(bytes: UnsafeRawBufferPointer?) throws -> [Int16] {
        var pcm = [Int16](repeating: 0, count: configuration.samplesPerFrame)
        let rc: Int32 = pcm.withUnsafeMutableBufferPointer { p in
            if let bytes, bytes.count > 0 {
                return lc3_decode(handle, bytes.baseAddress, Int32(bytes.count), LC3_PCM_FORMAT_S16, p.baseAddress, 1)
            }
            return lc3_decode(handle, nil, 0, LC3_PCM_FORMAT_S16, p.baseAddress, 1)
        }
        // 0: decoded; 1: concealed (lost or damaged frame), not an error.
        guard rc >= 0 else { throw LC3Error.codecFailed(rc) }
        return pcm
    }
}
