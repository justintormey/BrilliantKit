import XCTest
@testable import BrilliantKit
@testable import BrilliantKitGemini

@MainActor
final class GeminiKeyTests: XCTestCase {
    /// Apps log errors, and a URLSession error carries the whole address.
    func testAFailedConnectionDoesNotCarryTheKey() async {
        let client = GeminiRealtimeClient()
        client.endpoint = URL(string: "ws://127.0.0.1:9")!   // Nothing listens here.
        var events = ""
        client.onEvent = { events += $0 }
        do {
            try await client.connect(apiKey: "made-up-key", voice: .aoede, systemInstruction: "")
            XCTFail("should have thrown")
        } catch {
            XCTAssertFalse("\(error) \((error as NSError).userInfo)".contains("made-up-key"))
        }
        XCTAssertFalse(events.contains("made-up-key"))
    }
}
