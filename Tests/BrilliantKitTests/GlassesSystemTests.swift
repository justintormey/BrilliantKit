import XCTest
@testable import BrilliantKit

final class GlassesSystemTests: XCTestCase {
    /// As the SDK example's tx_sound_effect.py packs it: struct.pack('>I', seed) + effect.encode().
    func testTxSoundEffectPacksLikeTheSDKExample() {
        XCTAssertEqual(TxSoundEffect(effect: "jump", seed: 123456).pack(),
                       Data([0x00, 0x01, 0xE2, 0x40]) + Data("jump".utf8))
        XCTAssertEqual(TxSoundEffect.code, 0x20)
        XCTAssertEqual(SoundEffect.allCases.map(\.rawValue),
                       ["pickup", "laser", "explosion", "powerup", "hit", "jump", "blip"])
    }

    func testClockPayload() {
        let payload = clockPayload(Date(timeIntervalSince1970: 1_800_000_000.25), TimeZone(secondsFromGMT: -5 * 3600)!)
        XCTAssertEqual([UInt8](payload), [1, 0x6B, 0x49, 0xD2, 0x00, 0x00, 0xFA, 0xFE, 0xD4])
    }

    func testNotificationEventParses() throws {
        let note = try XCTUnwrap(GlassesNotification.parse(Data([1, 0, 0, 1, 2, 4, 3, 10, 5] as [UInt8])))
        XCTAssertEqual(note.uid, 258)
        XCTAssertEqual(note.event, .modified)
        XCTAssertEqual(note.category, .social)
        XCTAssertEqual(note.count, 3)
        XCTAssertEqual([note.isSilent, note.isImportant, note.wasThereBefore, note.hasPositiveAction, note.hasNegativeAction],
                       [false, true, false, true, false])
        XCTAssertEqual(note.dropped, 5)
        XCTAssertNil(GlassesNotification.parse(Data([7, 0, 0, 0, 1, 0, 1, 0, 0])))   // no such event
        XCTAssertNil(GlassesNotification.parse(Data([0, 0, 0])))
        XCTAssertNil(try XCTUnwrap(GlassesNotification.parse(Data([0, 0, 0, 0, 1, 40, 1, 0, 0]))).category)
    }

    func testSystemInfoParses() throws {
        var body = Data([0x10, 0x04, 85, 1])
        for value: UInt32 in [1_000_000, 400_000, 300_000, 50_000] {
            withUnsafeBytes(of: value.bigEndian) { body.append(contentsOf: $0) }
        }
        let info = try XCTUnwrap(GlassesSystemInfo.parse(body))
        XCTAssertEqual(info, GlassesSystemInfo(batteryVoltage: 4.1, batteryLevel: 85, isCharging: true, memoryTotal: 1_000_000,
                                               memoryFree: 400_000, memoryLargestBlock: 300_000, luaMemory: 50_000))
        XCTAssertNil(GlassesSystemInfo.parse(body.prefix(19)))
    }
}
