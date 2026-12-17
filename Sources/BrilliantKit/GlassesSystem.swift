import Foundation

// iPhone notifications (ANCS), sound effects and system readings on Halo.
// The wire formats are in docs/protocol.md (NOTIFICATIONS, SOUND, SYSTEM, ANCS, SYSTEM_INFO).

/// The firmware's built-in sound effects (sfxr presets, `frame.sound`).
public enum SoundEffect: String, CaseIterable, Sendable {
    case pickup, laser, explosion, powerup, hit, jump, blip
}

/// The SDK example's `TxSoundEffect`: a seed and a preset name, on code 0x20
/// (`TxSoundEffect.code`). The kit's program plays it as the example's does.
public struct TxSoundEffect: TxMessage, Equatable {
    public static let code: UInt8 = 0x20
    public var effect: String
    public var seed: UInt32

    public init(effect: String, seed: UInt32 = 0) {
        self.effect = effect
        self.seed = seed
    }

    public func pack() -> Data {
        var data = Data()
        withUnsafeBytes(of: seed.bigEndian) { data.append(contentsOf: $0) }
        return data + Data(effect.utf8)
    }
}

/// A notification on the paired iPhone, as Apple's Notification Center Service reports it.
public struct GlassesNotification: Sendable, Equatable {
    public enum Event: UInt8, Sendable { case added, modified, removed }
    public enum Category: UInt8, Sendable {
        case other, incomingCall, missedCall, voicemail, social, schedule, email, news,
             healthAndFitness, businessAndFinance, location, entertainment
    }

    /// The phone's number for it; pass it to `notificationText(_:)` and `perform(_:on:)`.
    public var uid: UInt32
    public var event: Event
    /// nil for a category newer than this kit (`categoryID` has the number).
    public var category: Category?
    public var categoryID: UInt8
    /// How many notifications of this category the phone holds.
    public var count: Int
    public var isSilent: Bool
    public var isImportant: Bool
    /// The phone held it before the glasses subscribed.
    public var wasThereBefore: Bool
    public var hasPositiveAction: Bool
    public var hasNegativeAction: Bool
    /// Events the glasses' queue dropped before this one.
    public var dropped: Int

    /// The ANCS report after its kind byte: [event][uid u32][category][count][flags][dropped].
    static func parse(_ body: Data) -> GlassesNotification? {
        let b = [UInt8](body)
        guard b.count >= 9, let event = Event(rawValue: b[0]) else { return nil }
        let flags = b[7]
        return GlassesNotification(
            uid: UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4]),
            event: event, category: Category(rawValue: b[5]), categoryID: b[5], count: Int(b[6]),
            isSilent: flags & 1 != 0, isImportant: flags & 2 != 0, wasThereBefore: flags & 4 != 0,
            hasPositiveAction: flags & 8 != 0, hasNegativeAction: flags & 16 != 0, dropped: Int(b[8]))
    }
}

/// A notification's text, as `notificationText(_:)` reads it from the phone.
/// The phone cuts the title and subtitle at 64 bytes and the message at 256.
public struct NotificationText: Sendable, Equatable {
    public var uid: UInt32
    public var appIdentifier: String?
    public var title: String?
    public var subtitle: String?
    public var message: String?
    /// As the phone sends it: `yyyyMMdd'T'HHmmSS`.
    public var date: String?
    public var positiveActionLabel: String?
    public var negativeActionLabel: String?

    /// Fields by their wire number: 1 app identifier, 2 title, 3 subtitle,
    /// 4 message, 5 date, 6 and 7 the action labels.
    init(uid: UInt32, fields: [UInt8: Data]) {
        func text(_ id: UInt8) -> String? { fields[id].map { String(decoding: $0, as: UTF8.self) } }
        self.uid = uid
        appIdentifier = text(1)
        title = text(2)
        subtitle = text(3)
        message = text(4)
        date = text(5)
        positiveActionLabel = text(6)
        negativeActionLabel = text(7)
    }
}

/// The two actions a notification may offer, such as Accept and Decline.
public enum NotificationAction: UInt8, Sendable {
    case positive = 0, negative = 1
}

/// Battery and memory readings from Halo (`frame.battery_voltage`, `frame.memory`).
public struct GlassesSystemInfo: Sendable, Equatable {
    /// Volts.
    public var batteryVoltage: Double
    public var batteryLevel: Int
    public var isCharging: Bool
    /// Bytes, both heaps together.
    public var memoryTotal: Int
    public var memoryFree: Int
    /// The biggest block that can be had in one piece.
    public var memoryLargestBlock: Int
    /// What the Lua program uses.
    public var luaMemory: Int

    /// SYSTEM_INFO after its code: [mV u16][level][charging][total][free][largest][lua], u32 each.
    static func parse(_ body: Data) -> GlassesSystemInfo? {
        let b = [UInt8](body)
        guard b.count >= 20 else { return nil }
        func u32(_ at: Int) -> Int { Int(b[at]) << 24 | Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3]) }
        return GlassesSystemInfo(batteryVoltage: Double(Int(b[0]) << 8 | Int(b[1])) / 1000, batteryLevel: Int(b[2]),
                                 isCharging: b[3] == 1, memoryTotal: u32(4), memoryFree: u32(8),
                                 memoryLargestBlock: u32(12), luaMemory: u32(16))
    }
}

/// SYSTEM's clock message: [1][UTC seconds u32][milliseconds u16][zone minutes i16].
func clockPayload(_ date: Date, _ timeZone: TimeZone) -> Data {
    let seconds = max(0, date.timeIntervalSince1970)
    let whole = UInt32(min(Double(UInt32.max), seconds.rounded(.down)))
    let millis = UInt16(min(999, ((seconds - Double(whole)) * 1000).rounded(.down)))
    let zone = Int16(timeZone.secondsFromGMT(for: date) / 60)
    var data = Data([1])
    withUnsafeBytes(of: whole.bigEndian) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: millis.bigEndian) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: zone.bigEndian) { data.append(contentsOf: $0) }
    return data
}
