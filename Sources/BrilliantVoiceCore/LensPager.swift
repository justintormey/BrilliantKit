import BrilliantKit
import Foundation

/// Reveals a reply on the lens at a pace people can read.
///
/// A voice service sends the words faster than it speaks them, so showing them as they
/// arrive would race past the voice and drop most of a long answer.
struct LensPager {
    var wordsPerSecond = 3.0
    /// Extra time on a full page before it turns.
    var pagePause: TimeInterval = 0.8

    private var text = ""
    private var complete = false
    private var shown = 0
    private var nextWordAt: Date?

    private var words: [String] {
        var all = LensLayout.plain(text).split(whereSeparator: \.isWhitespace).map(String.init)
        // The last word may still be arriving in pieces.
        if !complete, let last = text.last, !last.isWhitespace { all = all.dropLast() }
        return all
    }

    var isEmpty: Bool { text.isEmpty }
    var isFinished: Bool { complete && shown >= words.count }

    /// Text of a new reply, or more of the current one.
    mutating func add(_ more: String) {
        if complete { clear() }
        text += more
    }

    mutating func finish() {
        if !text.isEmpty { complete = true }
    }

    mutating func clear() {
        text = ""
        complete = false
        shown = 0
        nextWordAt = nil
    }

    /// The page to show now.
    mutating func rows(at now: Date) -> [String] {
        let words = self.words
        while shown < words.count, (nextWordAt ?? now) <= now {
            let due = nextWordAt ?? now
            let before = LensLayout.pages(Array(words.prefix(shown))).count
            shown += 1
            let next = LensLayout.pages(Array(words.prefix(shown + 1))).count
            let turnsPage = shown < words.count && next > max(before, 1)
            // Never lets a late start flash several pages past at once.
            let from = max(due, now.addingTimeInterval(-0.5))
            nextWordAt = from.addingTimeInterval(1 / wordsPerSecond + (turnsPage ? pagePause : 0))
        }
        return LensLayout.pages(Array(words.prefix(shown))).last ?? []
    }
}
