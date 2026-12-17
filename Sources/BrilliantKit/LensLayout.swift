import Foundation

/// The colours Halo's lens text can be drawn in.
public enum LensColor: UInt8, Sendable {
    case white = 0, blue, amber, red, grey
}

/// One line of text on the lens. Coordinates are in pixels from the top left.
/// Make rows with `LensLayout.message(_:color:)` and pass them to
/// `BrilliantManager.show(_:)`.
public struct LensRow: Equatable, Sendable {
    /// Pixels from the left edge, 0 to 255.
    public var x: Int
    /// Pixels from the top edge, 0 to 255.
    public var y: Int
    /// The text colour.
    public var color: LensColor
    /// Plain ASCII; see `LensLayout.plain(_:)`. One character is 16 pixels wide.
    public var text: String

    public init(x: Int, y: Int, color: LensColor = .white, text: String) {
        self.x = x
        self.y = y
        self.color = color
        self.text = text
    }
}

/// Fits text on Halo's round 256 x 256 screen.
///
/// The font is 16 pixels wide per character, plain ASCII only. Rows near the
/// top and bottom are shorter because the screen is a circle.
public enum LensLayout {
    static let characterWidth = 16
    static let rowHeight = 20
    /// The true edge is 128. The margin is for the lens, which nobody has looked through yet.
    static let radius = 122.0
    static let statusTop = 32
    static let bodyTops = [60, 84, 108, 132, 156, 180]

    /// How many characters fit in a row whose top edge is at `top`.
    static func capacity(top: Int) -> Int {
        let farthest = Double(max(abs(top - 128), abs(top + rowHeight - 128)))
        guard farthest < radius else { return 0 }
        return Int(2 * (radius * radius - farthest * farthest).squareRoot()) / characterWidth
    }

    static let bodyCapacities = bodyTops.map { capacity(top: $0) }

    /// The text as the font can draw it.
    public static func plain(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "\u{2018}", "\u{2019}": result += "'"
            case "\u{201C}", "\u{201D}": result += "\""
            case "\u{2013}", "\u{2014}", "\u{2212}": result += "-"
            case "\u{2026}": result += "..."
            case "\u{2192}", "\u{25B6}": result += ">"
            case "\u{2022}", "\u{2713}", "\u{2714}", "\u{2705}": result += "*"
            case "\u{00B0}": result += " deg"
            case "\u{20AC}": result += "EUR "
            case "\u{00A3}": result += "GBP "
            case "\n", "\r\n": result += "\n"
            case "\t": result += " "
            default:
                if let value = character.asciiValue {
                    if (0x20...0x7E).contains(value) { result.append(character) }
                } else {
                    let latin = String(character)
                        .applyingTransform(.toLatin, reverse: false)?
                        .applyingTransform(.stripDiacritics, reverse: false) ?? ""
                    let expanded = latin.applyingTransform(.init("Latin-ASCII"), reverse: false) ?? latin
                    result += expanded.filter { $0.asciiValue.map { (0x20...0x7E).contains($0) } ?? false }
                }
            }
        }
        return result
    }

    /// Breaks words into pages of rows. Adding words to the end never moves
    /// the earlier ones, so text can be revealed as it arrives.
    package static func pages(_ words: [String]) -> [[String]] {
        var pages: [[String]] = []
        var rows: [String] = []
        var row = ""

        func closeRow() {
            rows.append(row)
            row = ""
            if rows.count == bodyCapacities.count {
                pages.append(rows)
                rows = []
            }
        }

        for word in words {
            var rest = Substring(word)
            while !rest.isEmpty {
                let room = bodyCapacities[rows.count]
                let space = row.isEmpty ? 0 : 1
                if row.count + space + rest.count <= room {
                    row += (space == 1 ? " " : "") + rest
                    rest = ""
                } else if row.isEmpty {
                    // Longer than a whole row.
                    row = rest.prefix(room - 1) + "-"
                    rest = rest.dropFirst(room - 1)
                    closeRow()
                } else {
                    closeRow()
                }
            }
        }
        if !row.isEmpty { closeRow() }
        if !rows.isEmpty { pages.append(rows) }
        return pages
    }

    /// Left-aligned to each row's edge, so words stay put as more appear.
    package static func body(_ rows: [String], color: LensColor = .white) -> [LensRow] {
        zip(rows, bodyTops).compactMap { text, top in
            text.isEmpty ? nil : LensRow(
                x: 128 - capacity(top: top) * characterWidth / 2, y: top, color: color, text: text
            )
        }
    }

    static func centered(_ text: String, top: Int, color: LensColor) -> LensRow {
        let text = String(plain(text).prefix(capacity(top: top)))
        return LensRow(x: 128 - text.count * characterWidth / 2, y: top, color: color, text: text)
    }

    package static func status(_ text: String, color: LensColor) -> LensRow {
        centered(text, top: statusTop, color: color)
    }

    /// A short message in the middle of the lens. Keeps line breaks; shows as
    /// much as fits on one screen.
    public static func message(_ text: String, color: LensColor = .white) -> [LensRow] {
        var rows: [String] = []
        for line in plain(text).split(separator: "\n") {
            var row = ""
            for word in line.split(separator: " ") {
                // The narrowest row's width, so any row can hold any line.
                let room = bodyCapacities.min()!
                let word = String(word.prefix(room))
                if row.isEmpty {
                    row = word
                } else if row.count + 1 + word.count <= room {
                    row += " " + word
                } else {
                    rows.append(row)
                    row = word
                }
            }
            if !row.isEmpty { rows.append(row) }
        }
        rows = Array(rows.prefix(bodyTops.count))
        let first = (bodyTops.count - rows.count) / 2
        return rows.enumerated().map { index, text in
            centered(text, top: bodyTops[first + index], color: color)
        }
    }

    /// The bytes `halo_app.lua` reads: [x][y][color][length][text] per row.
    static func payload(_ rows: [LensRow]) -> Data {
        var data = Data()
        for row in rows {
            let text = Data(row.text.utf8)
            data.append(contentsOf: [UInt8(clamping: row.x), UInt8(clamping: row.y), row.color.rawValue, UInt8(text.count)])
            data.append(text)
        }
        return data
    }
}
