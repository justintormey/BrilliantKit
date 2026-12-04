import XCTest
@testable import BrilliantKit

final class LuaUploadEncoderTests: XCTestCase {

    private let awkward = """
    \nlocal s = "quoted \\"text\\" and \\\\ slash"
    \tprint('tab', [[long ]] .. [==[ bracket ]==])\r
    -- accents: caf\u{00E9}, \u{4F60}\u{597D}, \u{1F453}, e\u{0301}
    """ + "\u{0000}7\u{0003}9\u{007F}\n"

    func testNoCommandContainsARawNewlineOrControlByte() throws {
        let commands = try LuaUploadEncoder.writeCommands(
            filename: "app.lua", content: awkward, maxCommandLength: 185)
        for command in commands {
            XCTAssertFalse(command.utf8.contains { $0 < 0x20 }, command)
        }
    }

    func testContentSurvivesAtEveryPacketSize() throws {
        let content = String(repeating: awkward, count: 12)
        for limit in [100, 182, 185, 244, 247, 512, 515, 517] {
            let commands = try LuaUploadEncoder.writeCommands(
                filename: "app.lua", content: content, maxCommandLength: limit)
            var written: [UInt8] = []
            for (index, command) in commands.enumerated() {
                XCTAssertLessThanOrEqual(command.utf8.count, limit)
                let prefix = "local f=frame.file.open(\"app.lua\",\"\(index == 0 ? "write" : "append")\");f:write(\""
                let suffix = "\");f:close();print(0)"
                // Compare bytes: a leading combining accent would merge with the quote.
                XCTAssertTrue(command.utf8.starts(with: prefix.utf8))
                XCTAssertTrue(command.utf8.reversed().starts(with: suffix.utf8.reversed()))
                written += try unescape(Array(command.utf8.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)))
            }
            XCTAssertEqual(written, Array(content.utf8), "limit \(limit)")
        }
    }

    func testEmptyContentSendsNothing() throws {
        XCTAssertEqual(
            try LuaUploadEncoder.writeCommands(filename: "a.lua", content: "", maxCommandLength: 185), [])
    }

    func testPacketTooSmallThrows() {
        XCTAssertThrowsError(
            try LuaUploadEncoder.writeCommands(filename: "a.lua", content: "x", maxCommandLength: 20))
    }

    /// Reads a quoted Lua string body the way Lua does. Fails on a split escape.
    private func unescape(_ bytes: [UInt8]) throws -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            guard bytes[i] == UInt8(ascii: "\\") else { out.append(bytes[i]); i += 1; continue }
            let next = try XCTUnwrap(i + 1 < bytes.count ? bytes[i + 1] : nil)
            switch next {
            case UInt8(ascii: "n"): out.append(10); i += 2
            case UInt8(ascii: "r"): out.append(13); i += 2
            case UInt8(ascii: "t"): out.append(9); i += 2
            case UInt8(ascii: "\\"), UInt8(ascii: "\""): out.append(next); i += 2
            default:
                let digits = String(decoding: bytes[(i + 1)..<min(i + 4, bytes.count)], as: UTF8.self)
                XCTAssertEqual(digits.count, 3)
                out.append(try XCTUnwrap(UInt8(digits))); i += 4
            }
        }
        return out
    }
}
