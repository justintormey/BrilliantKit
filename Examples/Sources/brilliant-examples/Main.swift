import BrilliantKit
import Foundation

// brilliant_sdk's Python examples (brilliant_ble/examples, brilliant_msg/examples), ported
// to Swift. Each keeps its Python file's name and does what it does, in the same order.
//
//   swift run brilliant-examples list
//   swift run brilliant-examples hello_world                    # the first glasses found
//   swift run brilliant-examples hello_world --name "Halo AB"
//   swift run brilliant-examples hello_world --emulator 18765   # the virtual Halo (Tools/halo-emulator)
//
// EXAMPLES_TIME_SCALE=0.1 shortens every wait, as Examples/run-all.sh does.

struct Options {
    var name: String?
    var emulatorPort: Int?
    var arguments: [String] = []
}

struct Example {
    let summary: String
    /// Needs something the virtual Halo does not have; run-all.sh skips it.
    var realGlassesOnly = false
    let run: @MainActor (Options) async throws -> Void
}

enum ExampleFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { if case .failed(let why) = self { return why }; return "" }
}

@MainActor
enum Kit {
    static func ble(_ options: Options) -> BrilliantBle {
        BrilliantBle(transport: options.emulatorPort.map { EmulatorTransport(ports: [UInt16($0)]) })
    }

    static func msg(_ options: Options) -> BrilliantMsg { BrilliantMsg(ble: ble(options)) }

    /// The examples' first lines: name, firmware, git tag and battery.
    static func header(_ ble: BrilliantBle, _ name: String) async throws {
        let fw = try await ble.sendLua("print(frame.FIRMWARE_VERSION)", awaitPrint: true).trimmed
        let tag = try await ble.sendLua("print(frame.GIT_TAG == '' and 'untagged' or frame.GIT_TAG)", awaitPrint: true).trimmed
        let batt = try await ble.sendLua("print(frame.battery_level())", awaitPrint: true).trimmed
        print("\(name) | firmware \(fw) | git \(tag) | battery \(batt)%")
    }

    static func batteryAndMemory(_ ble: BrilliantBle) async throws {
        let batteryMemory = try await ble.sendLua("print(frame.battery_level() .. \" / \" .. collectgarbage(\"count\"))", awaitPrint: true)
        print("Battery Level/Memory used: \(batteryMemory.trimmed)")
    }

    /// sendLua for a line that may not fit one write. The Python examples assume a
    /// desktop link (up to 512 bytes a write); an iPhone link, and the virtual Halo,
    /// carry 182. A longer line is built up in a global in pieces, then run with load().
    @discardableResult
    static func lua(_ ble: BrilliantBle, _ line: String, awaitPrint: Bool = true) async throws -> String? {
        let room = try ble.maxLuaPayload()
        if line.utf8.count <= room { return try await ble.sendLua(line, awaitPrint: awaitPrint) }
        precondition(!line.contains("]==]"), "the line closes the long bracket it is sent in")
        _ = try await ble.sendLua("_line='' print(0)", awaitPrint: true)
        var rest = Substring(line)
        let piece = room - "_line=_line..[==[]==] print(0)".utf8.count
        while !rest.isEmpty {
            _ = try await ble.sendLua("_line=_line..[==[\(rest.prefix(piece))]==] print(0)", awaitPrint: true)
            rest = rest.dropFirst(piece)
        }
        return try await ble.sendLua("local f=_line _line=nil load(f)()", awaitPrint: awaitPrint)
    }

    /// asyncio.sleep, scaled by EXAMPLES_TIME_SCALE.
    static func sleep(_ seconds: Double) async throws {
        let scale = Double(ProcessInfo.processInfo.environment["EXAMPLES_TIME_SCALE"] ?? "") ?? 1
        try await Task.sleep(for: .seconds(seconds * scale))
    }

    /// A file under Lua/, such as "layout/view.lua".
    static func lua(_ name: String) throws -> URL { try resource("Lua/" + name) }

    static func image(_ name: String) throws -> Data { try Data(contentsOf: resource("Images/" + name)) }

    static func audio(_ name: String) throws -> Data { try Data(contentsOf: resource("Audio/" + name)) }

    private static func resource(_ path: String) throws -> URL {
        guard let url = Bundle.module.resourceURL?.appendingPathComponent(path),
              FileManager.default.fileExists(atPath: url.path) else {
            throw ExampleFailure.failed("\(path) is missing")
        }
        return url
    }

    /// The Python examples' Halo-only check: false (after saying why) on other glasses.
    static func isHalo(_ options: Options, otherwise why: String) async throws -> Bool {
        let probe = Kit.ble(options)
        _ = try await probe.connect(name: options.name)
        let halo = probe.type == .halo
        await probe.disconnect()
        if !halo { print(why) }
        return halo
    }

    /// The next value from a stream, or a timeout (asyncio.wait_for).
    static func next<T: Sendable>(_ stream: AsyncStream<T>, timeout: Double) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { await stream.first { _ in true } }
            group.addTask { try await Task.sleep(for: .seconds(timeout)); return nil }
            defer { group.cancelAll() }
            guard let value = try await group.next() ?? nil else { throw ExampleFailure.failed("timed out") }
            return value
        }
    }
}

@main
struct BrilliantExamples {
    @MainActor
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)  // line by line, also into a pipe
        var args = Array(CommandLine.arguments.dropFirst())
        var options = Options()
        if let i = args.firstIndex(of: "--name"), i + 1 < args.count {
            options.name = args[i + 1]
            args.removeSubrange(i...i + 1)
        }
        if let i = args.firstIndex(of: "--emulator"), i + 1 < args.count {
            options.emulatorPort = Int(args[i + 1])
            args.removeSubrange(i...i + 1)
        }
        let all = bleExamples.merging(msgExamples) { first, _ in first }.merging(moreMsgExamples) { first, _ in first }
        guard let command = args.first, command != "list", let example = all[command] else {
            if let command = args.first, command != "list" { print("No example called \(command).\n") }
            print("Usage: brilliant-examples <example> [--name NAME] [--emulator PORT] [arguments]\n")
            for name in all.keys.sorted() {
                let mark = all[name]!.realGlassesOnly ? " (real glasses)" : ""
                print("  \(name.padding(toLength: 28, withPad: " ", startingAt: 0)) \(all[name]!.summary)\(mark)")
            }
            exit(args.first == nil || args.first == "list" ? 0 : 2)
        }
        options.arguments = Array(args.dropFirst())
        do {
            try await example.run(options)
        } catch {
            print("An error occurred: \(error)")
            exit(1)
        }
        exit(0)
    }
}

extension Optional<String> {
    /// A print reply without the line break the glasses may end it with.
    var trimmed: String { (self ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
}
