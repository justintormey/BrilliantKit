import CryptoKit
import Foundation

/// `halo_app.lua` as it is sent to the glasses.
struct HaloProgram {
    static let module = "halo_app"
    static let filename = "halo_app.lua"
    static let stampFilename = "halo_app.id"

    /// The source without comment lines, blank lines and indentation, which
    /// would otherwise be about a third of the upload.
    let code: String
    /// Identifies this exact code.
    let stamp: String

    init(source: String) {
        code = source
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("--") }
            .joined(separator: "\n")
        stamp = SHA256.hash(data: Data(code.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Prints 0 if the glasses already hold this code. The stamp is written
    /// last, so a broken upload never matches.
    var checkCommand: String {
        "local o,f=pcall(frame.file.open,'\(Self.stampFilename)','read');"
            + "local s=o and f:read();if o then f:close() end;print(s=='\(stamp)' and 0 or 1)"
    }
}
