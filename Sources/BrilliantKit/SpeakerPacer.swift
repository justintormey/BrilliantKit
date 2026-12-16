import Foundation

/// Decides, every 10 ms, which LC3 frames go to the glasses' speaker.
///
/// Pure state with no timers and no Bluetooth, so it is tested with a fake clock.
/// Rules:
/// 0. While `holdUntilAck` (after a flush), nothing is written and no busy tick counts.
/// 1. A burst waits until 50 frames are queued, 700 ms have passed since its first
///    frame, or a cue is queued.
/// 2. The glasses play one frame per 10 ms from the start of the burst. The pacer keeps
///    `leadFrames` (100 ms) ahead of that, catching up by at most 4 frames a tick, and
///    never more than `maxLeadFrames` (1,200 B of the glasses' 8 KB ring).
/// 3. A tick with no room to write (or a write too short for one frame) counts as busy;
///    60 in a row means the link is lost.
/// 4. When the queue is empty, one silence frame a tick for 80 ticks, then `finished`.
/// 5. More than 50 ms behind (the phone stalled): start counting again from now, since the
///    glasses have already filled the gap with silence.
struct SpeakerPacer: Sendable {
    static let frameBytes = 40
    static let tick: Duration = .milliseconds(10)
    static let prebufferFrames = 50
    static let prebufferMaxWait: Duration = .milliseconds(700)
    static let maxCatchUp = 4
    static let maxFramesPerWrite = 12
    static let comfortTicks = 80
    static let busyTicksForLoss = 60
    /// 60 s: Gemini sends faster than real time.
    static let maxQueuedFrames = 6000
    static let leadFrames = 10
    static let maxLeadFrames = 30
    /// The lead, the amplifier's 4 DMA blocks and decoding.
    static let deviceLatency: Duration = .milliseconds(200)

    enum Kind: Sendable { case speech, cue, silence }

    private var queue: [(frame: [UInt8], kind: Kind)] = []
    private var head = 0
    private var speechQueued = 0
    private var cueQueued = 0

    /// The first frame of a burst that has not started yet arrived then.
    private var waitingSince: ContinuousClock.Instant?
    private var flowing = false
    private var streamStart: ContinuousClock.Instant?
    private var sent = 0
    private var comfortLeft = 0
    private var busy = 0
    private var lastSpeechWrite: ContinuousClock.Instant?

    /// Set by a flush; cleared when the glasses answer it.
    var holdUntilAck = false
    /// 60 busy ticks in a row.
    private(set) var linkLost = false
    /// Nothing queued and the comfort silence is over: the timer may stop.
    private(set) var finished = true

    var queuedFrames: Int { queue.count - head }
    /// Frames are queued, or the comfort silence is still being sent.
    var isTransmitting: Bool { queuedFrames > 0 || comfortLeft > 0 }

    /// Speech is queued, or the last speech frame may still be playing.
    func isSpeechPlaying(at now: ContinuousClock.Instant) -> Bool {
        if speechQueued > 0 { return true }
        guard let lastSpeechWrite else { return false }
        return now - lastSpeechWrite < Self.deviceLatency
    }

    mutating func enqueue(_ frames: [[UInt8]], kind: Kind, now: ContinuousClock.Instant) {
        guard !frames.isEmpty else { return }
        if !flowing, waitingSince == nil { waitingSince = now }
        finished = false
        for frame in frames {
            queue.append((frame, kind))
            count(kind, +1)
        }
        // The oldest go first when Gemini runs a minute ahead.
        let excess = queuedFrames - Self.maxQueuedFrames
        if excess > 0 {
            for index in head..<(head + excess) { count(queue[index].kind, -1) }
            head += excess
        }
        compact()
    }

    /// Bytes for one write this tick: whole frames, at most 12 and at most
    /// `maxWriteLength`, or nil when nothing should go out.
    mutating func tick(now: ContinuousClock.Instant, canWrite: Bool, maxWriteLength: Int) -> Data? {
        guard !finished, !holdUntilAck else { return nil }
        if !flowing {
            guard queuedFrames > 0, let waitingSince else { return nil }
            guard queuedFrames >= Self.prebufferFrames || cueQueued > 0
                    || now - waitingSince >= Self.prebufferMaxWait else { return nil }
            flowing = true
            streamStart = now
            sent = 0
            self.waitingSince = nil
        }
        // A link that cannot take one whole frame in a write is as good as busy.
        guard canWrite, maxWriteLength >= Self.frameBytes else {
            busy += 1
            if busy >= Self.busyTicksForLoss { linkLost = true }
            return nil
        }
        busy = 0

        // Frames the glasses have played since the burst began.
        let played = Int(((now - (streamStart ?? now)) / Self.tick).rounded(.down))
        var lead = sent - played
        if lead < -5 {
            streamStart = now
            sent = 0
            lead = 0
        }
        guard lead < Self.maxLeadFrames else { return nil }
        let room = min(Self.maxFramesPerWrite, maxWriteLength / Self.frameBytes, Self.maxLeadFrames - lead)
        guard room > 0 else { return nil }

        var data = Data()
        if queuedFrames > 0 {
            let wanted = min(1 + max(0, Self.leadFrames - lead), Self.maxCatchUp, room, queuedFrames)
            var speech = false
            for index in head..<(head + wanted) {
                let entry = queue[index]
                data.append(contentsOf: entry.frame)
                if entry.kind == .speech { speech = true }
                count(entry.kind, -1)
            }
            head += wanted
            compact()
            sent += wanted
            if speech { lastSpeechWrite = now }
            comfortLeft = queuedFrames == 0 ? Self.comfortTicks : 0
        } else if comfortLeft > 0 {
            data.append(contentsOf: LC3Encoder.silenceFrame)
            sent += 1
            comfortLeft -= 1
            if comfortLeft == 0 { endBurst() }
        } else {
            endBurst()
            return nil
        }
        return data
    }

    /// The speech frames not yet written, oldest first.
    func queuedSpeech() -> [[UInt8]] {
        queue[head...].filter { $0.kind == .speech }.map(\.frame)
    }

    /// Drops every queued frame; the next frame waits for the prebuffer again.
    mutating func clear() {
        queue = []
        head = 0
        speechQueued = 0
        cueQueued = 0
        lastSpeechWrite = nil
        busy = 0
        linkLost = false
        endBurst()
    }

    private mutating func endBurst() {
        flowing = false
        waitingSince = nil
        streamStart = nil
        sent = 0
        comfortLeft = 0
        finished = queuedFrames == 0
    }

    private mutating func count(_ kind: Kind, _ change: Int) {
        switch kind {
        case .speech: speechQueued += change
        case .cue: cueQueued += change
        case .silence: break
        }
    }

    private mutating func compact() {
        if head == queue.count {
            queue.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 1024 {
            queue.removeFirst(head)
            head = 0
        }
    }
}
