import XCTest
@testable import BrilliantKit
@testable import BrilliantKitGemini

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

    // MARK: - BLE protocol constants

    func testButtonEventCodes() {
        XCTAssertEqual(BrilliantButtonEvent.singleClick.rawValue, 0x01)
        XCTAssertEqual(BrilliantButtonEvent.doubleClick.rawValue, 0x02)
        XCTAssertEqual(BrilliantButtonEvent.longClick.rawValue, 0x03)
        XCTAssertEqual(BrilliantButtonEvent.tap.rawValue, 0x04)
    }

    func testButtonEventFrameTypeDoesNotCollideWithRawDataPrefix() {
        // buttonEvent frames are sent as [0x01 prefix, 0x09 type, code]; the
        // type must not collide with the rawDataPrefix or other RX types.
        XCTAssertEqual(BrilliantMessageType.buttonEvent.rawValue, 0x09)
        XCTAssertNotEqual(BrilliantMessageType.buttonEvent.rawValue, BrilliantMessageType.rawDataPrefix.rawValue)
        XCTAssertNotEqual(BrilliantMessageType.buttonEvent.rawValue, BrilliantMessageType.audioDataNonFinal.rawValue)
        XCTAssertNotEqual(BrilliantMessageType.buttonEvent.rawValue, BrilliantMessageType.photoEnd.rawValue)
    }

    func testDeviceTypeDefaultUnknown() {
        XCTAssertEqual(BrilliantManager().deviceType, .unknown)
        XCTAssertFalse(BrilliantManager().isHalo)
    }
}
