import Foundation

/// Turns Halo's LC3 microphone sound back into 16 kHz PCM.
///
/// Sound arrives as whole 40-byte LC3 frames on `KitReport.micData`, as the SDK
/// sends it. When the glasses could not send some, they say how many frames were
/// lost (`KitReport.micGap`), and the codec fills the gap with concealment, which
/// keeps the timing right for whoever listens to the result.
struct LC3MicDecoder {
    /// The most concealment added for one gap: 300 ms. A longer gap is not worth
    /// covering with invented sound.
    static let maxConcealedFrames = 30

    private var decoder: LC3Decoder?

    /// The PCM (Int16, little-endian, 16 kHz mono) for whole LC3 frames. A part
    /// frame at the end is ignored; the glasses only send whole ones.
    mutating func decode(frames data: Data) -> Data {
        let frameBytes = LC3Configuration.halo.bytesPerFrame
        let count = data.count / frameBytes
        guard count > 0, let decoder = ready() else { return Data() }
        var pcm = Data()
        var at = data.startIndex
        for _ in 0..<count {
            pcm += Self.frame(decoder, Data(data[at..<at + frameBytes]))
            at += frameBytes
        }
        return pcm
    }

    /// Concealment for `frames` lost frames, at most `maxConcealedFrames`.
    mutating func conceal(frames: Int) -> Data {
        guard frames > 0, let decoder = ready() else { return Data() }
        var pcm = Data()
        for _ in 0..<min(frames, Self.maxConcealedFrames) { pcm += Self.frame(decoder, nil) }
        return pcm
    }

    /// Forgets the stream. Called at every microphone start and end, and when the link drops.
    mutating func reset() {
        decoder = nil
    }

    private mutating func ready() -> LC3Decoder? {
        if decoder == nil { decoder = try? LC3Decoder(LC3Configuration.halo) }
        return decoder
    }

    /// One frame, or silence if the codec fails, so the length stays right.
    private static func frame(_ decoder: LC3Decoder, _ data: Data?) -> Data {
        (try? decoder.decode(frameData: data))
            ?? Data(count: LC3Configuration.halo.samplesPerFrame * MemoryLayout<Int16>.size)
    }
}
