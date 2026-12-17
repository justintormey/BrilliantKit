import CryptoKit
import Foundation

/// The kit's glasses program as it is sent to Halo: `halo_app.lua` and the SDK
/// libraries it `require`s.
struct HaloProgram {
    static let module = "halo_app"
    static let stampFilename = "halo_app.id"
    /// The SDK libraries `halo_app.lua` requires, uploaded as `<name>.min.lua`.
    static let libraries = ["data", "camera", "imu"]

    struct File: Equatable {
        let name: String
        let content: String
    }

    /// Every file, in upload order: the libraries first, the program last.
    let files: [File]
    /// Identifies these exact files.
    let stamp: String

    /// `source` is `halo_app.lua`; `libraries` maps a library's name to its minified source.
    init(source: String, libraries: [String: String]) {
        // Without comment lines, blank lines and indentation, which would
        // otherwise be about a third of the upload.
        let code = source
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("--") }
            .joined(separator: "\n")
        files = Self.libraries.compactMap { name in libraries[name].map { File(name: "\(name).min.lua", content: $0) } }
            + [File(name: "\(Self.module).lua", content: code)]
        var hash = SHA256()
        for file in files {
            hash.update(data: Data(file.name.utf8))
            hash.update(data: Data([0]))
            hash.update(data: Data(file.content.utf8))
            hash.update(data: Data([0]))
        }
        stamp = hash.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The program in this package, with the vendored SDK libraries.
    static func bundled() throws -> HaloProgram {
        guard let url = Bundle.module.url(forResource: module, withExtension: "lua"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw BrilliantError.invalidData
        }
        var libs: [String: String] = [:]
        for name in libraries {
            guard let lib = BrilliantMsg.stdLuaLib(name) else { throw BrilliantError.invalidData }
            libs[name] = lib
        }
        return HaloProgram(source: source, libraries: libs)
    }

    /// Prints 0 if the glasses already hold these files. The stamp is written
    /// last, so a broken upload never matches.
    var checkCommand: String {
        "local o,f=pcall(frame.file.open,'\(Self.stampFilename)','read');"
            + "local s=o and f:read();if o then f:close() end;print(s=='\(stamp)' and 0 or 1)"
    }
}
