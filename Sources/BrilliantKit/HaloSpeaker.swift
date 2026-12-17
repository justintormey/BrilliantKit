import Foundation

/// The glasses' speaker counters, from `HaloSpeaker.stats()`.
public struct HaloSpeakerStats: Sendable, Equatable {
    /// Bytes the glasses took from the audio characteristic.
    public var bleBytes: UInt32
    /// Bytes refused because the glasses' 8 KB ring was full.
    public var bleRejectedBytes: UInt32
    /// Frames the glasses decoded.
    public var framesDecoded: UInt32
    /// Frames the decoder had to make up (packet-loss concealment).
    public var framesPLC: UInt32
    /// Bytes that did not line up with a frame.
    public var bytesMisaligned: UInt32

    /// `>I4 I4 I4 I4 I4`, the payload of message 0x0F.
    init?(_ payload: Data) {
        guard payload.count >= 20 else { return nil }
        let bytes = Array(payload.prefix(20))
        func word(_ at: Int) -> UInt32 { bytes[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        bleBytes = word(0)
        bleRejectedBytes = word(4)
        framesDecoded = word(8)
        framesPLC = word(12)
        bytesMisaligned = word(16)
    }
}

/// Plays replies through Halo's own speaker.
///
/// One LC3 stream (16 kHz, 10 ms, 32 kbps) is opened per conversation with `arm`
/// and closed with `disarm`. Gemini's 24 kHz PCM is resampled, cut into 160-sample
/// frames and encoded on the phone, then written to the audio characteristic by a
/// 10 ms timer that keeps about 100 ms ahead of what the glasses play
/// (`SpeakerPacer`). Owned by `BrilliantManager` as `speaker`.
///
/// It is `@MainActor`. `GeminiSession` opens and closes the stream, and sets
/// `onDrained` and `onFailed` while a conversation plays replies on the glasses
/// (`end` sets them to nil).
@MainActor
public final class HaloSpeaker {
    /// How the speaker stream is opened.
    public struct Settings: Sendable, Equatable {
        /// 0 to 100.
        public var volume = 60
        /// Higher gain makes the frame buzz into the microphone.
        public var gain = 3
        /// 0, or 10-100. Never changed mid-stream: that restarts it and drops queued sound.
        public var budget = 50
        /// Makes settings. Values out of range are kept in range when the stream opens.
        public init(volume: Int = 60, gain: Int = 3, budget: Int = 50) {
            self.volume = volume
            self.gain = gain
            self.budget = budget
        }
    }

    /// Short tones `playCue(_:)` can play.
    public enum Cue: Sendable {
        /// 880 Hz, 120 ms: listening.
        case listening
        /// 1320 Hz, 80 ms: a photo.
        case photo
    }

    /// The speaker stream is open and takes sound from `play(_:)`.
    public private(set) var isArmed = false
    /// A reply is queued or may still be playing.
    public var isSpeaking: Bool { pacer.isSpeechPlaying(at: .now) }
    /// The pacer is writing: sound is queued or the closing silence is going out.
    public var isTransmitting: Bool { pacer.isTransmitting }
    /// Frames waiting here to go out.
    var queuedFrames: Int { pacer.queuedFrames }
    /// The last frame of speech has played (estimated).
    public var onDrained: (() -> Void)?
    /// The link stopped taking sound or dropped, or the glasses' speaker failed or
    /// stopped, while a reply played. Play the rest on the iPhone: what was still
    /// queued here waits in `takeUnplayed()`.
    public var onFailed: ((String) -> Void)?

    private let transport: GlassesTransport
    /// Sends a SPEAKER (0x31) message through the manager's write chain.
    var sendControl: (Data) async throws -> Void = { _ in throw BrilliantError.notConnected }
    var log: (String) -> Void = { _ in }

    private var pacer = SpeakerPacer()
    private let resampler = SpeakerResampler()
    private var encoder: LC3Encoder?
    /// Resampled samples short of a whole frame.
    private var carry: [Int16] = []
    private var timer: DispatchSourceTimer?
    private var wasSpeaking = false
    private var holdRelease: Task<Void, Never>?
    private var statsWaiters: [UUID: CheckedContinuation<HaloSpeakerStats, Error>] = [:]
    private var failedText: String?
    /// Counts paced writes, so `yieldSlot` can tell when one has gone out.
    private var writesOut = 0
    /// Changes whenever the stream stops here, so an `arm` still under way can tell.
    private var streamID = 0
    private var arming = false
    /// What the glasses answer with 0x0F, in the order they were asked.
    private enum Answer { case flush, stats }
    private var answersOwed: [Answer] = []
    /// Speech that was queued here when the stream failed: LC3 frames, then 16 kHz samples.
    private var unplayed: (frames: [[UInt8]], samples: [Int16]) = ([], [])
    /// When reply audio last came in.
    private var lastPlay: ContinuousClock.Instant?

    /// How long `arm` waits for the glasses to report a failed start. Tests shorten it.
    var armSettle: Duration = .milliseconds(300)
    var flushHoldLimit: Duration = .milliseconds(300)
    /// No reply audio for this long after the queue ran dry: the reply has ended.
    /// Less than `SpeakerPacer.deviceLatency`, so the padded part frame is queued
    /// before the end of the speech is reported.
    static let endOfReplyGap: Duration = .milliseconds(150)
    /// Samples short of a whole frame, waiting for more.
    var carriedSamples: Int { carry.count }

    init(transport: GlassesTransport) {
        self.transport = transport
    }

    // MARK: - Opening and closing the stream

    /// Starts the glasses' speaker stream, then writes 200 ms of silence so the
    /// first reply does not start on an empty ring.
    /// Armed only once all that is done: reply audio meanwhile is not taken (it
    /// plays on the iPhone), so it cannot mix with the silence.
    package func arm(_ settings: Settings) async throws {
        let budget = settings.budget == 0 ? 0 : max(10, min(100, settings.budget))
        stopLocally()
        unplayed = ([], [])
        failedText = nil
        let id = streamID
        arming = true
        defer { if streamID == id { arming = false } }
        try await sendControl(Data([
            1, UInt8(max(0, min(100, settings.volume))), UInt8(max(0, min(12, settings.gain))), UInt8(budget)
        ]))
        // Straight to the link, not through the pacer, whose prebuffer would hold them back.
        let silence = Data(Array(repeating: LC3Encoder.silenceFrame, count: 4).joined())
        for _ in 0..<5 {
            try await waitForRoom(stream: id)
            transport.writeSpeakerNow(silence)
        }
        try await Task.sleep(for: armSettle)
        if let failedText { throw BrilliantError.speakerFailed(failedText) }
        // Dropped, disarmed or armed again meanwhile.
        guard streamID == id else { throw BrilliantError.notConnected }
        isArmed = true
        log("Speaker on")
    }

    /// Stops the stream on the glasses.
    package func disarm() async {
        let wasArmed = isArmed || arming
        arming = false
        stopLocally()
        if wasArmed {
            try? await sendControl(Data([0]))
            log("Speaker off")
        }
    }

    /// The link dropped, the glasses went to standby or their program started
    /// again: their stream is gone, so nothing is written. A reply cut short goes
    /// to `onFailed`, with what was left of it in `takeUnplayed()`.
    func linkDropped() {
        arming = false
        let cutShort = isArmed && (wasSpeaking || isSpeaking)
        stopLocally(keepingUnplayed: cutShort)
        if cutShort { onFailed?("The glasses' speaker stream ended.") }
    }

    /// The speech that was still queued when the stream failed or dropped, as 24 kHz
    /// mono 16-bit PCM, ready for the iPhone. Emptied by reading, and by `arm`.
    public func takeUnplayed() -> Data {
        defer { unplayed = ([], []) }
        guard !unplayed.frames.isEmpty || !unplayed.samples.isEmpty,
              let decoder = try? LC3Decoder() else { return Data() }
        var samples: [Int16] = []
        samples.reserveCapacity(unplayed.frames.count * 160 + unplayed.samples.count)
        for frame in unplayed.frames {
            if let pcm = try? decoder.decode(frame) { samples += pcm }
        }
        samples += unplayed.samples
        return AudioUpsampler.upsample16kTo24k(samples)
    }

    private func stopLocally(keepingUnplayed: Bool = false) {
        if keepingUnplayed { unplayed = (pacer.queuedSpeech(), carry) }
        streamID &+= 1
        isArmed = false
        answersOwed = []
        lastPlay = nil
        pacer.clear()
        pacer.holdUntilAck = false
        holdRelease?.cancel()
        holdRelease = nil
        stopTimer()
        newStream()
        wasSpeaking = false
        let waiters = statsWaiters.values
        statsWaiters = [:]
        waiters.forEach { $0.resume(throwing: BrilliantError.notConnected) }
    }

    private func newStream() {
        carry = []
        resampler.reset()
        encoder = try? LC3Encoder()
    }

    private func waitForRoom(stream id: Int) async throws {
        for _ in 0..<200 {
            guard streamID == id else { throw BrilliantError.notConnected }
            if transport.canWriteSpeaker { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw BrilliantError.timeout
    }

    // MARK: - Sound

    /// Queues 24 kHz mono 16-bit PCM from Gemini. Ignored unless armed.
    public func play(_ pcm24k: Data) {
        guard isArmed else { return }
        enqueueSpeech(resampler.convert(pcm24k))
    }

    /// Queues 16 kHz mono 16-bit PCM, the rate the glasses' LC3 stream takes, so it
    /// goes out unresampled (a voice service that speaks at 16 kHz). Ignored unless armed.
    package func play(pcm16k: Data) {
        guard isArmed else { return }
        let samples = pcm16k.withUnsafeBytes { raw in
            (0..<pcm16k.count / 2).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
        enqueueSpeech(samples)
    }

    private func enqueueSpeech(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        if !pacer.isTransmitting {
            // 200 ms of lead-in, so the first word is not clipped.
            pacer.enqueue(Array(repeating: LC3Encoder.silenceFrame, count: 20), kind: .silence, now: .now)
        }
        carry += samples
        lastPlay = .now
        pacer.enqueue(encodeWholeFrames(), kind: .speech, now: .now)
        startTimer()
    }

    /// Plays a short tone at once, without waiting for the prebuffer.
    public func playCue(_ cue: Cue) {
        guard isArmed else { return }
        let (hz, ms): (Double, Int) = switch cue {
        case .listening: (880, 120)
        case .photo: (1320, 80)
        }
        let count = 16 * ms, fade = 160
        let tone: [Int16] = (0..<count).map { i in
            let edge = min(1, Double(min(i, count - 1 - i)) / Double(fade))
            return Int16(sin(2 * .pi * hz * Double(i) / 16_000) * edge * 9_000)
        }
        let frames = stride(from: 0, to: count, by: 160).compactMap { start -> [UInt8]? in
            try? encoder?.encode(Array(tone[start..<start + 160]))
        }
        pacer.enqueue(frames, kind: .cue, now: .now)
        startTimer()
    }

    /// Hush or talking over a reply: drops what is queued here and on the glasses.
    /// Nothing more is written until the glasses confirm (0x0F) or 300 ms pass, so
    /// the next reply is not flushed with the old one.
    public func flush() async {
        guard dropQueued() else { return }
        await sendFlush()
    }

    /// `flush()` without waiting: the sound queued here is gone before this returns,
    /// so reply audio that arrives next cannot slip in ahead of the flush.
    public func interrupt() {
        guard dropQueued() else { return }
        Task { await sendFlush() }
    }

    private func dropQueued() -> Bool {
        guard isArmed else { return false }
        pacer.clear()
        pacer.holdUntilAck = true
        newStream()
        wasSpeaking = false
        lastPlay = nil
        holdRelease?.cancel()
        let limit = flushHoldLimit
        holdRelease = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self else { return }
            // An answer that never came is not waited for again.
            answersOwed.removeAll { $0 == .flush }
            releaseHold()
        }
        return true
    }

    private func sendFlush() async {
        let stream = streamID
        answersOwed.append(.flush)   // before sending: the answer can come back first
        do {
            try await sendControl(Data([2]))
        } catch {
            guard streamID == stream else { return }
            if let index = answersOwed.lastIndex(of: .flush) { answersOwed.remove(at: index) }
            if !answersOwed.contains(.flush) { releaseHold() }
        }
    }

    private func releaseHold() {
        holdRelease?.cancel()
        holdRelease = nil
        guard pacer.holdUntilAck else { return }
        pacer.holdUntilAck = false
        tick()
    }

    /// The glasses' speaker counters. Waits up to 1 s for the answer.
    public func stats() async throws -> HaloSpeakerStats {
        let id = UUID()
        // Waiting before asking, so an answer that comes back quickly is not missed.
        return try await withCheckedThrowingContinuation { continuation in
            statsWaiters[id] = continuation
            let stream = streamID
            answersOwed.append(.stats)
            Task { [weak self] in
                do {
                    try await self?.sendControl(Data([3]))
                } catch {
                    if let self, streamID == stream, let index = answersOwed.lastIndex(of: .stats) {
                        answersOwed.remove(at: index)
                    }
                    self?.statsWaiters.removeValue(forKey: id)?.resume(throwing: error)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
                self?.statsWaiters.removeValue(forKey: id)?.resume(throwing: BrilliantError.timeout)
            }
        }
    }

    /// Waits until no speech is playing, for at most `max`.
    func waitForSpeechGap(max: Duration = .milliseconds(2500)) async {
        let end = ContinuousClock.now + max
        while isSpeaking, ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// What a write to the glasses' command characteristic is for.
    enum WriteClass: Sendable {
        /// Microphone, speaker and other small messages.
        case control
        case lens
        case photo
    }

    /// Lets the next sound write go out before a write on the command link, so the
    /// two do not compete for the same connection event. Returns at once unless
    /// sound is going out. Waits until the pacer has written once more, or at most
    /// 60 ms with plenty queued (35 frames or more), 120 ms with little queued, and
    /// 200 ms when only the closing silence is left. Control messages wait 60 ms at most.
    /// Returns false at once, without waiting, when no sound is going out.
    @discardableResult
    func yieldSlot(for kind: WriteClass) async -> Bool {
        guard isArmed, pacer.isTransmitting, !pacer.holdUntilAck, timer != nil else { return false }
        let depth = pacer.queuedFrames
        var (limit, step) = depth >= 35 ? (60, 10) : depth > 0 ? (120, 12) : (200, 16)
        if kind == .control { limit = min(limit, 60) }
        let before = writesOut
        var waited = 0
        while waited < limit, writesOut == before, isArmed, pacer.isTransmitting {
            try? await Task.sleep(for: .milliseconds(step))
            waited += step
        }
        return true
    }

    // MARK: - From the glasses

    /// Message 0x0F: the answer to a flush or a stats request. The hold after a
    /// flush ends only with the answer to the latest flush.
    func received(stats payload: Data) {
        if !answersOwed.isEmpty { answersOwed.removeFirst() }
        if !answersOwed.contains(.flush) { releaseHold() }
        guard let stats = HaloSpeakerStats(payload) else { return }
        let waiters = statsWaiters.values
        statsWaiters = [:]
        waiters.forEach { $0.resume(returning: stats) }
    }

    /// NOTICE 4: the glasses could not start or restart their speaker.
    func failed(_ text: String) {
        failedText = text
        guard isArmed else { return }
        log("Speaker failed: \(text)")
        stopLocally(keepingUnplayed: true)
        onFailed?(text)
    }

    /// There is room on the link again: wake a timer that is waiting for work.
    func roomAvailable() {
        if timer == nil, pacer.isTransmitting { startTimer() }
    }

    // MARK: - Pacing

    private func encodeWholeFrames() -> [[UInt8]] {
        guard let encoder else { return [] }
        let whole = carry.count - carry.count % 160
        guard whole > 0 else { return [] }
        let frames = stride(from: 0, to: whole, by: 160).compactMap { start in
            try? encoder.encode(Array(carry[start..<start + 160]))
        }
        carry.removeFirst(whole)
        return frames
    }

    isolated deinit {
        timer?.cancel()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .nanoseconds(0))
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = source
        source.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        let now = ContinuousClock.now
        // The last part frame of a reply goes out padded once the queue has run dry
        // and no more audio has come for a while: a late chunk mid-reply carries on
        // from the part frame instead of after a few milliseconds of padding.
        if pacer.queuedFrames == 0, !carry.isEmpty, !pacer.holdUntilAck,
           lastPlay.map({ now - $0 >= Self.endOfReplyGap }) ?? true {
            carry += Array(repeating: 0, count: 160 - carry.count % 160)
            pacer.enqueue(encodeWholeFrames(), kind: .speech, now: now)
        }
        if let data = pacer.tick(now: now, canWrite: transport.canWriteSpeaker, maxWriteLength: transport.maxWriteLength) {
            transport.writeSpeakerNow(data)
            writesOut &+= 1
        }
        if pacer.linkLost {
            log("Speaker: the link stopped taking sound")
            stopLocally(keepingUnplayed: true)
            onFailed?("The glasses stopped taking sound.")
            return
        }
        let speaking = pacer.isSpeechPlaying(at: now)
        if wasSpeaking, !speaking { onDrained?() }
        wasSpeaking = speaking
        if pacer.finished, !speaking, !pacer.holdUntilAck { stopTimer() }
    }
}
