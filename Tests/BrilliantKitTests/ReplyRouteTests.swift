import XCTest
@testable import BrilliantKit
@testable import BrilliantVoiceCore

/// Where replies play: the glasses' speaker only with echo cancelling.
final class ReplyRouteTests: XCTestCase {
    private let both: HaloCapabilities = [.speaker, .echoCancelling]

    func testSpeakerAndEchoCancellingPlayOnTheGlasses() {
        XCTAssertEqual(ReplyRoute.resolve(allowsGlasses: true, speaksReplies: true, hasSpeaker: true, caps: both), .glasses)
        XCTAssertEqual(
            ReplyRoute.resolve(allowsGlasses: true, speaksReplies: true, hasSpeaker: true, caps: both.union(.standby)),
            .glasses
        )
    }

    func testNoEchoCancellingStaysOnThePhone() {
        XCTAssertEqual(ReplyRoute.resolve(allowsGlasses: true, speaksReplies: true, hasSpeaker: true, caps: [.speaker]), .phone)
        XCTAssertEqual(
            ReplyRoute.resolve(allowsGlasses: true, speaksReplies: true, hasSpeaker: true, caps: [.echoCancelling]), .phone
        )
        XCTAssertEqual(ReplyRoute.resolve(allowsGlasses: true, speaksReplies: true, hasSpeaker: true, caps: []), .phone)
    }

    func testTextOnlyRepliesUseNoSpeaker() {
        XCTAssertEqual(ReplyRoute.resolve(allowsGlasses: true, speaksReplies: false, hasSpeaker: true, caps: both), .phone)
    }

    func testThePhoneSettingWins() {
        XCTAssertEqual(ReplyRoute.resolve(allowsGlasses: false, speaksReplies: true, hasSpeaker: true, caps: both), .phone)
    }

    func testFrameHasNoSpeaker() {
        XCTAssertEqual(ReplyRoute.resolve(allowsGlasses: true, speaksReplies: true, hasSpeaker: false, caps: both), .phone)
    }
}

/// Which chunk plays where, and when the microphone is held back.
final class ReplyChunkTests: XCTestCase {
    func testTheGlassesTakeChunksOnlyOnceTheIPhoneIsDone() {
        XCTAssertEqual(ReplyRoute.chunkTarget(route: .glasses, speakerArmed: true, phonePlaying: false), .glasses)
        // Back from a link drop with the rest of a reply still playing on the iPhone.
        XCTAssertEqual(ReplyRoute.chunkTarget(route: .glasses, speakerArmed: true, phonePlaying: true), .phone)
        XCTAssertEqual(ReplyRoute.chunkTarget(route: .glasses, speakerArmed: false, phonePlaying: false), .phone)
        XCTAssertEqual(ReplyRoute.chunkTarget(route: .phone, speakerArmed: true, phonePlaying: false), .phone)
    }

    func testTheMicrophoneIsHeldOnlyWhileTheIPhoneLoudspeakerPlays() {
        func held(_ route: ReplyRoute, speaking: Bool, phone: Bool, loud: Bool = true, cancels: Bool = false) -> Bool {
            ReplyRoute.holdsMicrophone(
                route: route, isSpeaking: speaking, phonePlaying: phone, phoneIsLoud: loud, phoneCancelsEcho: cancels
            )
        }
        // The glasses' own speaker: the user can talk over it.
        XCTAssertFalse(held(.glasses, speaking: true, phone: false))
        // The iPhone still plays the rest of a reply after a link drop: its sound is not cancelled.
        XCTAssertTrue(held(.glasses, speaking: true, phone: true))
        XCTAssertTrue(held(.glasses, speaking: false, phone: true))
        // The iPhone route, as before.
        XCTAssertTrue(held(.phone, speaking: true, phone: false))
        XCTAssertFalse(held(.phone, speaking: false, phone: true))
        XCTAssertFalse(held(.phone, speaking: true, phone: true, loud: false))
        XCTAssertFalse(held(.phone, speaking: true, phone: true, cancels: true))
    }
}
