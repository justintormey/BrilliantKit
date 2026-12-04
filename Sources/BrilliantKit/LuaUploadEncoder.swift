import Foundation

/// Builds the Lua commands that write a file to the glasses.
///
/// Halo's firmware splits every REPL write on the newline byte and runs each
/// piece on its own, so a command must never contain a raw newline. File
/// content is therefore sent as an escaped, quoted Lua string. Frame accepts
/// the same form.
enum LuaUploadEncoder {

    /// Commands to send in order. The first replaces the file, the rest append.
    /// No command is longer than `maxCommandLength` bytes, and no escape or
    /// UTF-8 character is split between two commands.
    static func writeCommands(
        filename: String,
        content: String,
        maxCommandLength: Int
    ) throws -> [String] {
        var commands: [String] = []
        var body = ""
        var mode = "write"

        func command(_ body: String) -> String {
            "local f=frame.file.open(\"\(filename)\",\"\(mode)\");f:write(\"\(body)\");f:close();print(0)"
        }

        var room = maxCommandLength - command("").utf8.count
        var used = 0

        for scalar in content.unicodeScalars {
            let piece = escape(scalar)
            let size = piece.utf8.count

            if used + size > room {
                guard used > 0 else { throw BrilliantError.payloadTooLarge }
                commands.append(command(body))
                mode = "append"
                room = maxCommandLength - command("").utf8.count
                body = ""
                used = 0
                guard size <= room else { throw BrilliantError.payloadTooLarge }
            }
            body += piece
            used += size
        }

        if used > 0 {
            commands.append(command(body))
        }
        return commands
    }

    private static func escape(_ scalar: Unicode.Scalar) -> String {
        switch scalar {
        case "\\": return "\\\\"
        case "\"": return "\\\""
        case "\n": return "\\n"
        case "\r": return "\\r"
        case "\t": return "\\t"
        default:
            // Always three digits, so a digit that follows is not absorbed.
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return String(format: "\\%03d", scalar.value)
            }
            return String(scalar)
        }
    }
}
