import XCTest
@testable import BrilliantKit

/// The speaker pacer against a fake clock: nothing here waits for real time.
final class SpeakerPacerTests: XCTestCase {
    private let t0 = ContinuousClock.now

    private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

    /// Frames numbered in their first byte (and second, past 255), so order can be checked.
    private func frames(_ count: Int, from first: Int = 0) -> [[UInt8]] {
        (first..<first + count).map { n in [UInt8(n & 0xFF), UInt8(n >> 8)] + [UInt8](repeating: 7, count: 38) }
    }

    /// Frames written per tick at 10 ms steps, from `start`.
    private func run(
        _ pacer: inout SpeakerPacer, ticks: Int, start: Int = 0, step: Int = 10, maxWrite: Int = 182
    ) -> [Int] {
        (0..<ticks).map { i in
            (pacer.tick(now: at(start + i * step), canWrite: true, maxWriteLength: maxWrite)?.count ?? 0) / 40
        }
    }

    func testNothingIsWrittenBeforeThePrebuffer() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(49), kind: .speech, now: at(0))
        XCTAssertEqual(run(&pacer, ticks: 70), [Int](repeating: 0, count: 70))   // 0 to 690 ms
        XCTAssertEqual(pacer.tick(now: at(700), canWrite: true, maxWriteLength: 182)?.count, 160)

        var full = SpeakerPacer()
        full.enqueue(frames(50), kind: .speech, now: at(0))
        XCTAssertEqual(full.tick(now: at(0), canWrite: true, maxWriteLength: 182)?.count, 160)
    }

    func testACueOpensThePrebufferAtOnce() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(12), kind: .cue, now: at(0))
        XCTAssertEqual(pacer.tick(now: at(10), canWrite: true, maxWriteLength: 182)?.count, 160)
    }

    func testFirstTicksBuildTheLeadThenOneFrameATick() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(300), kind: .speech, now: at(0))
        // 4 + 4 + 4 + 2 puts 10 frames ahead of what has played; then one a tick.
        XCTAssertEqual(run(&pacer, ticks: 20), [4, 4, 4, 2] + [Int](repeating: 1, count: 16))
        // A tick 40 ms late catches up, but by at most 4.
        XCTAssertEqual(pacer.tick(now: at(240), canWrite: true, maxWriteLength: 182)?.count, 160)
        XCTAssertEqual(run(&pacer, ticks: 5, start: 250), [2, 1, 1, 1, 1])
    }

    func testLeadNeverPassesThirtyFramesWhateverTheClockDoes() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(1000), kind: .speech, now: at(0))
        var sent = 0
        // The clock stops: the glasses play nothing, so at most 30 frames go out.
        for _ in 0..<100 {
            sent += (pacer.tick(now: at(0), canWrite: true, maxWriteLength: 512)?.count ?? 0) / 40
        }
        XCTAssertEqual(sent, 30)
        // It runs backwards: still nothing more.
        for ms in stride(from: 0, through: -500, by: -10) {
            XCTAssertNil(pacer.tick(now: at(ms), canWrite: true, maxWriteLength: 512))
        }
        // Each write is a whole number of frames, at most 12 and within the write limit.
        var other = SpeakerPacer()
        other.enqueue(frames(500), kind: .speech, now: at(0))
        for i in 0..<300 {
            let late = i % 7 == 0 ? 35 : 0
            if let data = other.tick(now: at(i * 10 + late), canWrite: true, maxWriteLength: 182) {
                XCTAssertEqual(data.count % 40, 0)
                XCTAssertLessThanOrEqual(data.count, 160)   // 182 B fits 4 frames
            }
        }
    }

    func testFramesGoOutInOrderAndTheOldestAreDroppedPastSixtySeconds() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(6001), kind: .speech, now: at(0))
        XCTAssertEqual(pacer.queuedFrames, 6000)
        var firsts: [Int] = []
        for i in 0..<10 {
            guard let data = pacer.tick(now: at(i * 10), canWrite: true, maxWriteLength: 182) else { continue }
            for start in stride(from: 0, to: data.count, by: 40) {
                firsts.append(Int(data[start]) | Int(data[start + 1]) << 8)
            }
        }
        XCTAssertEqual(firsts, Array(1...firsts.count))
    }

    func testBusyTicksAndTheLinkLoss() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(1000), kind: .speech, now: at(0))
        _ = run(&pacer, ticks: 10)   // lead 10
        // Three busy ticks, then the next writes catch up 4 at most, never a burst.
        for i in 10..<13 { XCTAssertNil(pacer.tick(now: at(i * 10), canWrite: false, maxWriteLength: 182)) }
        let after = run(&pacer, ticks: 4, start: 130)
        XCTAssertEqual(after, [4, 1, 1, 1])
        XCTAssertFalse(pacer.linkLost)

        for i in 0..<59 { _ = pacer.tick(now: at(200 + i * 10), canWrite: false, maxWriteLength: 182) }
        XCTAssertFalse(pacer.linkLost)
        _ = pacer.tick(now: at(800), canWrite: false, maxWriteLength: 182)
        XCTAssertTrue(pacer.linkLost)
    }

    func testAStallStartsCountingAgainInsteadOfCatchingUp() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(1000), kind: .speech, now: at(0))
        _ = run(&pacer, ticks: 20)
        // 300 ms with no tick at all: the glasses filled the gap with silence.
        XCTAssertEqual(run(&pacer, ticks: 6, start: 490), [4, 4, 4, 2, 1, 1])
    }

    func testAHeldPacerWritesNothingAndCountsNoBusyTicks() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(100), kind: .speech, now: at(0))
        pacer.holdUntilAck = true
        for i in 0..<100 {
            XCTAssertNil(pacer.tick(now: at(i * 10), canWrite: i % 2 == 0, maxWriteLength: 182))
        }
        XCTAssertFalse(pacer.linkLost)
        pacer.holdUntilAck = false
        XCTAssertNotNil(pacer.tick(now: at(1000), canWrite: true, maxWriteLength: 182))
    }

    func testComfortSilenceAfterTheQueueRunsDry() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(50), kind: .speech, now: at(0))
        var ms = 0
        while pacer.queuedFrames > 0 {
            _ = pacer.tick(now: at(ms), canWrite: true, maxWriteLength: 182)
            ms += 10
        }
        XCTAssertTrue(pacer.isSpeechPlaying(at: at(ms)))
        for i in 0..<80 {
            let data = pacer.tick(now: at(ms), canWrite: true, maxWriteLength: 182)
            XCTAssertEqual(data.map(Array.init), LC3Encoder.silenceFrame, "comfort tick \(i)")
            XCTAssertEqual(pacer.isTransmitting, i < 79)   // the last comfort tick ends the burst
            if i >= 20 { XCTAssertFalse(pacer.isSpeechPlaying(at: at(ms))) }
            ms += 10
        }
        XCTAssertTrue(pacer.finished)
        XCTAssertFalse(pacer.isTransmitting)
        XCTAssertNil(pacer.tick(now: at(ms), canWrite: true, maxWriteLength: 182))
    }

    func testClearEmptiesTheQueueAndTheNextFramesPrebufferAgain() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(100), kind: .speech, now: at(0))
        XCTAssertNotNil(pacer.tick(now: at(0), canWrite: true, maxWriteLength: 182))
        pacer.clear()
        XCTAssertEqual(pacer.queuedFrames, 0)
        XCTAssertFalse(pacer.isSpeechPlaying(at: at(10)))
        XCTAssertNil(pacer.tick(now: at(10), canWrite: true, maxWriteLength: 182))
        pacer.enqueue(frames(10), kind: .speech, now: at(20))
        XCTAssertEqual(run(&pacer, ticks: 69, start: 20), [Int](repeating: 0, count: 69))
        XCTAssertNotNil(pacer.tick(now: at(720), canWrite: true, maxWriteLength: 182))
    }

    func testWritesTooShortForAFrameCountAsBusy() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(100), kind: .speech, now: at(0))
        for i in 0..<59 { XCTAssertNil(pacer.tick(now: at(i * 10), canWrite: true, maxWriteLength: 20)) }
        XCTAssertFalse(pacer.linkLost)
        _ = pacer.tick(now: at(590), canWrite: true, maxWriteLength: 20)
        XCTAssertTrue(pacer.linkLost, "a link that can never take a frame would keep the timer running for ever")
    }

    func testQueuedSpeechLeavesOutSilenceAndCues() {
        var pacer = SpeakerPacer()
        pacer.enqueue(frames(3), kind: .silence, now: at(0))
        pacer.enqueue(frames(2, from: 3), kind: .speech, now: at(0))
        pacer.enqueue(frames(1, from: 5), kind: .cue, now: at(0))
        pacer.enqueue(frames(2, from: 6), kind: .speech, now: at(0))
        XCTAssertEqual(pacer.queuedSpeech().map { $0[0] }, [3, 4, 6, 7])
    }
}
