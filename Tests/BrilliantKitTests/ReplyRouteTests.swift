import XCTest
@testable import BrilliantKit

/// Where replies play: the glasses' speaker only with echo cancelling.
final class ReplyRouteTests: XCTestCase {
    private let both: HaloCapabilities = [.speaker, .echoCancelling]

    func testSpeakerAndEchoCancellingPlayOnTheGlasses() {
        XCTAssertEqual(ReplyRoute.resolve(output: .automatic, speaksReplies: true, hasSpeaker: true, caps: both), .glasses)
        XCTAssertEqual(
            ReplyRoute.resolve(output: .automatic, speaksReplies: true, hasSpeaker: true, caps: both.union(.standby)),
            .glasses
        )
    }

    func testNoEchoCancellingStaysOnThePhone() {
        XCTAssertEqual(ReplyRoute.resolve(output: .automatic, speaksReplies: true, hasSpeaker: true, caps: [.speaker]), .phone)
        XCTAssertEqual(
            ReplyRoute.resolve(output: .automatic, speaksReplies: true, hasSpeaker: true, caps: [.echoCancelling]), .phone
        )
        XCTAssertEqual(ReplyRoute.resolve(output: .automatic, speaksReplies: true, hasSpeaker: true, caps: []), .phone)
    }

    func testTextOnlyRepliesUseNoSpeaker() {
        XCTAssertEqual(ReplyRoute.resolve(output: .automatic, speaksReplies: false, hasSpeaker: true, caps: both), .phone)
    }

    func testThePhoneSettingWins() {
        XCTAssertEqual(ReplyRoute.resolve(output: .phone, speaksReplies: true, hasSpeaker: true, caps: both), .phone)
    }

    func testFrameHasNoSpeaker() {
        XCTAssertEqual(ReplyRoute.resolve(output: .automatic, speaksReplies: true, hasSpeaker: false, caps: both), .phone)
    }
}
