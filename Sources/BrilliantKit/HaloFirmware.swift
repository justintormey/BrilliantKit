import Foundation

/// A Halo firmware version such as "0.8.35" or "0.8.34-emulator".
public struct HaloFirmwareVersion: Comparable, Sendable, CustomStringConvertible {
    /// The first number.
    public let major: Int
    /// The second number.
    public let minor: Int
    /// The third number.
    public let patch: Int
    /// The text after the dash, such as "emulator". Nil when there is none.
    public let suffix: String?

    /// Nil unless the text is `major.minor.patch`, optionally followed by `-suffix`.
    public init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3,
              numbers.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let major = Int(numbers[0]), let minor = Int(numbers[1]), let patch = Int(numbers[2])
        else { return nil }
        var suffix: String?
        if parts.count == 2 {
            let text = String(parts[1])
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_."))
            guard !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else { return nil }
            suffix = text
        }
        (self.major, self.minor, self.patch, self.suffix) = (major, minor, patch, suffix)
    }

    /// Compares the numbers only; the suffix does not count.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// Compares the numbers only; the suffix does not count.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) == (rhs.major, rhs.minor, rhs.patch)
    }

    /// The version as text, such as "0.8.35-emulator".
    public var description: String {
        "\(major).\(minor).\(patch)" + (suffix.map { "-\($0)" } ?? "")
    }
}

/// Which Halo firmware this kit is tested with. Features are still detected
/// from `HaloCapabilities`, so older firmware keeps working, with a warning.
public enum HaloFirmware {
    /// The firmware this kit is tested with. Older firmware gets `advice(for:)`.
    public static let recommended = HaloFirmwareVersion("0.8.35")!

    /// True for a firmware older than `recommended`. False when the text is
    /// missing or cannot be read, so an odd version never nags.
    public static func needsUpdate(_ text: String?) -> Bool {
        guard let version = text.flatMap(HaloFirmwareVersion.init) else { return false }
        return version < recommended
    }

    /// What to tell the user about firmware `text`.
    public static func advice(for text: String) -> String {
        "Your glasses have firmware \(text). This app is tested with \(recommended) or newer. "
            + "To update: open Brilliant's Noa app and update the glasses there. "
            + "Then, in Noa, forget the glasses and close Noa, and come back here."
    }
}
