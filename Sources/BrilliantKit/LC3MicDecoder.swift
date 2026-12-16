import Foundation

/// Turns Halo's LC3 microphone packets back into 16 kHz PCM.
///
/// A packet is `[sequence][N × 40-byte LC3 frames]`. The sequence goes up by one
/// per packet, wrapping at 256, and also when the glasses dropped the packet, so
/// a gap means lost sound. The codec fills a gap with concealment, which keeps
/// the timing right for whoever listens to the result.
struct LC3MicDecoder {
    /// The most concealment added for one gap: 300 ms. A longer gap is not worth
    /// covering with invented sound.
    static let maxConcealedFrames = 30

    private var decoder: LC3Decoder?
    private var lastSequence: UInt8?
    private var lastFramesPerPacket = 1

    /// The PCM (Int16, little-endian, 16 kHz mono) for one packet, after any concealment
    /// for packets lost before it. Empty for a packet with no whole frame.
    mutating func decode(packet: Data) -> Data {
        let configuration = LC3Configuration.halo
        let frameBytes = configuration.bytesPerFrame
        guard let sequence = packet.first else { return Data() }
        let body = packet.dropFirst()
        let frames = body.count / frameBytes
        guard frames > 0 else { return Data() }
        if decoder == nil { decoder = try? LC3Decoder(configuration) }
        guard let decoder else { return Data() }

        var pcm = Data()
        if let last = lastSequence {
            // A step backwards (more than half the range) is not a gap.
            let gap = Int(sequence &- last &- 1)
            if gap > 0, gap < 128 {
                for _ in 0..<min(gap * lastFramesPerPacket, Self.maxConcealedFrames) {
                    pcm += Self.frame(decoder, nil)
                }
            }
        }
        lastSequence = sequence
        lastFramesPerPacket = frames

        var at = body.startIndex
        for _ in 0..<frames {
            pcm += Self.frame(decoder, Data(body[at..<at + frameBytes]))
            at += frameBytes
        }
        return pcm
    }

    /// Forgets the stream. Called at every microphone start and end, and when the link drops.
    mutating func reset() {
        decoder = nil
        lastSequence = nil
        lastFramesPerPacket = 1
    }

    /// One frame, or silence if the codec fails, so the length stays right.
    private static func frame(_ decoder: LC3Decoder, _ data: Data?) -> Data {
        (try? decoder.decode(frameData: data))
            ?? Data(count: LC3Configuration.halo.samplesPerFrame * MemoryLayout<Int16>.size)
    }
}
