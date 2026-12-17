import XCTest
@testable import BrilliantKit
@testable import BrilliantGemini

@MainActor
final class ProtocolTests: XCTestCase {

    // MARK: - Tool calling

    func testFunctionDeclarationWithStringParams() {
        let decl = GeminiRealtimeClient.functionDeclaration(
            name: "checkOffItem",
            description: "Mark an item obtained.",
            parameters: ["name": "The item the user got."],
            required: ["name"]
        )
        XCTAssertEqual(decl["name"] as? String, "checkOffItem")
        XCTAssertEqual(decl["description"] as? String, "Mark an item obtained.")

        let schema = decl["parameters"] as? [String: Any]
        XCTAssertEqual(schema?["type"] as? String, "OBJECT")
        XCTAssertEqual(schema?["required"] as? [String], ["name"])

        let props = schema?["properties"] as? [String: Any]
        let nameProp = props?["name"] as? [String: Any]
        XCTAssertEqual(nameProp?["type"] as? String, "STRING")
        XCTAssertEqual(nameProp?["description"] as? String, "The item the user got.")
    }

    func testFunctionDeclarationWithoutParamsOmitsSchema() {
        let decl = GeminiRealtimeClient.functionDeclaration(name: "whatsLeft", description: "List remaining.")
        XCTAssertEqual(decl["name"] as? String, "whatsLeft")
        XCTAssertNil(decl["parameters"])
    }

    func testToolCallStringArg() {
        let call = GeminiToolCall(id: "abc", name: "checkOffItem", args: ["name": "milk", "qty": 2])
        XCTAssertEqual(call.stringArg("name"), "milk")
        XCTAssertNil(call.stringArg("qty"))      // not a string
        XCTAssertNil(call.stringArg("missing"))
    }

    // MARK: - Kit protocol codes

    func testCodesTheSDKUsesKeepTheirSDKMeaning() {
        // brilliant_sdk: audio.lua 0x05/0x06, camera.lua 0x07/0x08 and TxCaptureSettings 0x0d,
        // tap.lua 0x09, RxClick 0x0b, battery.lua 0x0c.
        XCTAssertEqual(KitReport.micData.rawValue, 0x05)
        XCTAssertEqual(KitReport.micEnd.rawValue, 0x06)
        XCTAssertEqual(KitReport.photoData.rawValue, 0x07)
        XCTAssertEqual(KitReport.photoEnd.rawValue, 0x08)
        XCTAssertEqual(KitReport.tap.rawValue, 0x09)
        XCTAssertEqual(KitReport.click.rawValue, 0x0B)
        XCTAssertEqual(KitReport.battery.rawValue, 0x0C)
        XCTAssertEqual(KitCommand.capture.rawValue, 0x0D)
        XCTAssertEqual(ClickType.single.rawValue, 1)
        XCTAssertEqual(ClickType.double.rawValue, 2)
        XCTAssertEqual(ClickType.long.rawValue, 3)
    }

    func testKitOwnCodesStayInTheReservedBlock() {
        // The SDK uses nothing at or above 0x80 (its examples stop at 0x70).
        let sdk: Set<UInt8> = [0x01, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x11, 0x12]
        for report in KitReport.allCases where !sdk.contains(report.rawValue) {
            XCTAssertTrue((0x90...0x9F).contains(report.rawValue), "\(report)")
        }
        // Frame programs' codes, and the SDK examples' camera codes camera.lua reads.
        let frameOnly: Set<KitCommand> = [.textDisplay, .hudBitmap, .capture, .manualExposure, .autoExposure,
                                          .autoExposureStep, .metering]
        for command in KitCommand.allCases where !frameOnly.contains(command) {
            XCTAssertTrue((0x80...0x8F).contains(command.rawValue), "\(command)")
        }
    }

    func testCodesMatchTheGlassesProgram() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/BrilliantKit/Resources/halo_app.lua")
        let lua = try String(contentsOf: url, encoding: .utf8)
        func code(_ name: String) -> UInt8? {
            // `local A, B = 0x05, 0x06` lines: find the name's position and the value at that position.
            for line in lua.split(separator: "\n") where line.hasPrefix("local ") && line.contains(" = 0x") {
                let parts = line.dropFirst(6).split(separator: "=", maxSplits: 1)
                let names = parts[0].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let values = parts[1].split(separator: "-")[0].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if let at = names.firstIndex(of: name), at < values.count {
                    return UInt8(values[at].dropFirst(2), radix: 16)
                }
            }
            return nil
        }
        let reports: [String: KitReport] = [
            "MIC_DATA": .micData, "MIC_END": .micEnd, "TAP": .tap, "CLICK": .click, "BATTERY": .battery,
            "READY": .ready, "NOTICE": .notice, "SPEAKER_STATS": .speakerStats, "STANDBY_ENTERED": .standbyEntered,
            "KEEPALIVE": .keepalive, "MIC_GAP": .micGap, "MIC_STARTED": .micStarted,
        ]
        for (name, report) in reports { XCTAssertEqual(code(name), report.rawValue, name) }
        let commands: [String: KitCommand] = [
            "TAKE_PHOTO": .capture, "SCREEN": .lensRows, "BUTTON_SEEN": .buttonSeen, "PAN": .displayPan,
            "MIC": .microphone, "SPEAKER": .speaker, "STANDBY": .standby, "WAKE": .wake,
        ]
        for (name, command) in commands { XCTAssertEqual(code(name), command.rawValue, name) }
        XCTAssertTrue(lua.contains("local PROTOCOL = \(kitProtocolVersion)"))
    }

    func testDeviceTypeDefaultUnknown() {
        XCTAssertEqual(BrilliantManager().deviceType, .unknown)
        XCTAssertFalse(BrilliantManager().isHalo)
    }
}
