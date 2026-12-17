import XCTest
@testable import BrilliantKit

/// The HUD draws the same way on iOS (UIKit) and macOS (AppKit).
final class HUDRendererTests: XCTestCase {
    private func lit(_ bitmap: FrameBitmap, columns: Range<Int>) -> Int {
        let rowBytes = (bitmap.width + 7) / 8
        var count = 0
        for y in 0..<bitmap.height {
            for x in columns where bitmap.packed[y * rowBytes + x / 8] & UInt8(0x80 >> (x % 8)) != 0 { count += 1 }
        }
        return count
    }

    func testIconsLightTheirOwnSide() {
        let both = HUDRenderer.render(mic: .listening, camera: .idle)
        XCTAssertEqual(both.packed.count, 30 * 96)
        XCTAssertGreaterThan(lit(both, columns: 0..<120), 300, "the microphone on the left")
        XCTAssertGreaterThan(lit(both, columns: 120..<240), 300, "the camera on the right")

        let micOnly = HUDRenderer.render(mic: .listening, camera: .hidden)
        XCTAssertEqual(lit(micOnly, columns: 120..<240), 0)
        XCTAssertEqual(lit(HUDRenderer.render(mic: .hidden, camera: .hidden), columns: 0..<240), 0)

        // A slash adds light: the crossed-out camera lights more than the plain one.
        let off = HUDRenderer.render(mic: .hidden, camera: .off)
        XCTAssertGreaterThan(lit(off, columns: 120..<240), lit(both, columns: 120..<240))
        XCTAssertNotEqual(HUDRenderer.render(mic: .muted, camera: .hidden).packed, micOnly.packed)
    }

    /// Row 0 is the top: the icons sit in the middle rows, not at the edges.
    func testTopRowFirst() {
        let bitmap = HUDRenderer.render(mic: .listening, camera: .capturing)
        let rowBytes = 30
        let topRow = bitmap.packed.prefix(rowBytes)
        let middleRow = bitmap.packed[(48 * rowBytes)..<(49 * rowBytes)]
        XCTAssertTrue(topRow.allSatisfy { $0 == 0 })
        XCTAssertTrue(middleRow.contains { $0 != 0 })
    }
}
