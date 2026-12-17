import XCTest
@testable import BrilliantKit
@testable import BrilliantVoiceCore

final class LensTests: XCTestCase {

    /// Every corner of every character cell is inside the true 128-pixel circle.
    private func assertInsideCircle(_ rows: [LensRow], file: StaticString = #filePath, line: UInt = #line) {
        for row in rows {
            for x in [row.x, row.x + row.text.count * 16] {
                for y in [row.y, row.y + 20] {
                    let distance = (pow(Double(x - 128), 2) + pow(Double(y - 128), 2)).squareRoot()
                    XCTAssertLessThanOrEqual(distance, 128, "\(row)", file: file, line: line)
                }
            }
        }
    }

    func testFullRowsStayInsideTheCircle() {
        let words = Array(repeating: "WWWWWWWWWWWWWWWWWWWWWWWW", count: 12)
        let pages = LensLayout.pages(words)
        XCTAssertGreaterThan(pages.count, 1)
        for page in pages { assertInsideCircle(LensLayout.body(page)) }
        assertInsideCircle([LensLayout.status("LISTENING", color: .blue)])
        XCTAssertEqual(LensLayout.status("LISTENING", color: .blue).text, "LISTENING")
        assertInsideCircle(LensLayout.message("Dairy 3/12\n> Whole milk\nEggs\nButter and a very long line indeed"))
    }

    func testEveryScreenFitsOneSmallBluetoothWrite() {
        for page in LensLayout.pages(Array(repeating: "WWWWWWWWWWWW", count: 60)) {
            let rows = [LensLayout.status("LISTENING", color: .blue)] + LensLayout.body(page)
            XCTAssertLessThanOrEqual(LensLayout.payload(rows).count, 182 - 4)
        }
    }

    func testPagesLoseNoWordsAndNeverMoveEarlierOnes() {
        let text = "The boiler part you want is a three quarter inch brass compression elbow, and the hardware store on "
            + "Grand closes at six, so if you leave in the next twenty minutes you should still make it comfortably."
        let words = text.split(separator: " ").map(String.init)
        XCTAssertEqual(LensLayout.pages(words).flatMap { $0 }.joined(separator: " "), text)

        var previous: [[String]] = []
        for count in 1...words.count {
            let pages = LensLayout.pages(Array(words.prefix(count)))
            let before = previous.flatMap { $0 }.joined(separator: "\n")
            XCTAssertTrue(pages.flatMap { $0 }.joined(separator: "\n").hasPrefix(before))
            previous = pages
        }
    }

    func testTextTheFontCannotDrawIsReplaced() {
        XCTAssertEqual(LensLayout.plain("Café “déjà vu” — 20°C…"), "Cafe \"deja vu\" - 20 degC...")
        XCTAssertEqual(LensLayout.plain("→ milk ✓"), "> milk *")
        XCTAssertEqual(LensLayout.plain("Straße 🎉"), "Strasse ")
        XCTAssertTrue(LensLayout.plain("Привет 東京").allSatisfy { $0.isASCII })
    }

    func testPagerShowsEveryWordOfALongAnswerAtReadingSpeed() {
        var pager = LensPager()
        let words = (1...120).map { "word\($0)" }
        pager.add(words.joined(separator: " "))
        pager.finish()

        var now = Date(timeIntervalSince1970: 0)
        var seen = Set<String>()
        var screens: [[String]] = []
        while !pager.isFinished {
            let rows = pager.rows(at: now)
            if rows != screens.last { screens.append(rows) }
            seen.formUnion(rows.joined(separator: " ").split(separator: " ").map(String.init))
            now.addTimeInterval(0.12)
        }
        XCTAssertEqual(seen, Set(words))
        let seconds = now.timeIntervalSince1970
        XCTAssertGreaterThan(seconds, 38)
        XCTAssertLessThan(seconds, 70)
        // The answer stays up after the last word.
        XCTAssertTrue(pager.rows(at: now.addingTimeInterval(60)).joined().contains("word120"))
    }

    func testPagerWaitsForTheRestOfASplitWord() {
        var pager = LensPager()
        let start = Date(timeIntervalSince1970: 0)
        pager.add("Hel")
        XCTAssertEqual(pager.rows(at: start), [])
        pager.add("lo the")
        XCTAssertEqual(pager.rows(at: start), ["Hello"])
        pager.add("re")
        pager.finish()
        XCTAssertEqual(pager.rows(at: start.addingTimeInterval(5)), ["Hello there"])
        pager.add("Next")
        pager.finish()
        XCTAssertEqual(pager.rows(at: start.addingTimeInterval(6)), ["Next"])
    }
}
