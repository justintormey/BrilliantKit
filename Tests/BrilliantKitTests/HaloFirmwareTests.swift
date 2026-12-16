import XCTest
@testable import BrilliantKit

final class HaloFirmwareTests: XCTestCase {
    func testWhichVersionsNeedAnUpdate() {
        XCTAssertTrue(HaloFirmware.needsUpdate("0.8.33"))
        XCTAssertTrue(HaloFirmware.needsUpdate("0.8.34-emulator"))
        XCTAssertTrue(HaloFirmware.needsUpdate("0.7.99"))
        XCTAssertFalse(HaloFirmware.needsUpdate("0.8.35"))
        XCTAssertFalse(HaloFirmware.needsUpdate("0.8.36"))
        XCTAssertFalse(HaloFirmware.needsUpdate("0.10.0"))
        XCTAssertFalse(HaloFirmware.needsUpdate("1.0.0-beta.2"))
        XCTAssertFalse(HaloFirmware.needsUpdate("garbage"))
        XCTAssertFalse(HaloFirmware.needsUpdate(""))
        XCTAssertFalse(HaloFirmware.needsUpdate(nil))
    }

    func testParsing() throws {
        let version = try XCTUnwrap(HaloFirmwareVersion("0.8.34-emulator"))
        XCTAssertEqual([version.major, version.minor, version.patch], [0, 8, 34])
        XCTAssertEqual(version.suffix, "emulator")
        XCTAssertEqual(version.description, "0.8.34-emulator")
        XCTAssertNil(HaloFirmwareVersion("0.8.35").flatMap(\.suffix))
        for bad in ["0.8", "0.8.35.1", "a.b.c", "0.8.35-", "0..35", "v0.8.35", "0.8.35-bad suffix", "0.8.-1"] {
            XCTAssertNil(HaloFirmwareVersion(bad), bad)
        }
        // The suffix does not count when comparing.
        XCTAssertEqual(HaloFirmwareVersion("0.8.35-rc1"), HaloFirmware.recommended)
        XCTAssertLessThan(HaloFirmwareVersion("0.8.9")!, HaloFirmwareVersion("0.8.10")!)
    }

    func testAdviceNamesBothVersionsAndHowToUpdate() {
        let advice = HaloFirmware.advice(for: "0.8.33")
        XCTAssertTrue(advice.contains("firmware 0.8.33"))
        XCTAssertTrue(advice.contains("0.8.35 or newer"))
        XCTAssertTrue(advice.contains("Noa"))
        XCTAssertTrue(advice.contains("forget the glasses"))
    }
}
