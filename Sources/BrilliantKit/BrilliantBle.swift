import Foundation

/// Swift counterpart of brilliant_sdk's `brilliant_ble`: the link, the Lua
/// command line, files, control signals and framed messages, with the SDK's
/// names and wire format.
///
/// Use it on its own to run your own glasses program, or reach the one under a
/// `BrilliantManager` through `manager.ble`. Everything it sends matches what
/// `brilliant_ble.py` sends byte for byte, so the SDK's Lua libraries
/// (`data.lua` and the rest) work unchanged on the glasses.
///
/// Like the SDK, it is not made for two callers at once: one Lua command or one
/// message goes out at a time, in the order asked for.
@MainActor
public final class BrilliantBle {
    /// Bytes of data.lua's acknowledgement notification: the data marker, then `01 00 <status>`.
    static let dataAckLength = 4
    /// The default size of Halo's data receive queue (`frame.bluetooth.receive_buffer_size()`).
    public static let haloReceiveBufferSize = 4096

    /// Size in bytes of the glasses' data receive queue. `sendMessage` keeps no more
    /// packets unacknowledged than fit in it. Set it to match a glasses program that
    /// calls `frame.bluetooth.receive_buffer_size()`; larger values send faster.
    public var receiveBufferSize = BrilliantBle.haloReceiveBufferSize

    /// Frame or Halo once linked; `.unknown` before that.
    public private(set) var type: BrilliantDeviceType = .unknown
    /// The connected glasses' Bluetooth name, as "Halo 08"; nil when not connected.
    public private(set) var name: String?
    /// True while linked.
    public var isConnected: Bool { linked && transport.maxWriteLength > 0 }

    /// Called with every printed line from the glasses (Lua `print`).
    public var printResponseHandler: ((String) -> Void)?
    /// Called with every data notification, without its 0x01 marker, as the SDK does:
    /// `[code][payload]`. data.lua's acknowledgements are included.
    public var dataResponseHandler: ((Data) -> Void)?
    /// Called when the link drops.
    public var disconnectHandler: (() -> Void)?

    let transport: GlassesTransport
    /// Every transport event except received bytes, for the layer that owns the
    /// link's life (`BrilliantManager`).
    var onLinkEvent: ((GlassesTransportEvent) -> Void)?
    /// Kit-internal observers, called after the public handlers.
    var printObservers: [(String) -> Void] = []
    var dataObservers: [(Data) -> Void] = []

    private var linked = false
    private var names: [UUID: String] = [:]
    private var connectWaiter: (id: UUID, wanted: String?, continuation: CheckedContinuation<String, Error>)?

    // Flow control (brilliant_ble.py `_acks_outstanding`, `_ack_failed`)
    private(set) var acksOutstanding = 0
    private var ackFailed = false
    private let ackSignal = Signal()
    private var lastPrint: String?

    // Responses
    private var awaitingPrint = false
    private var printResponse: String?
    private let printSignal = Signal()
    private var awaitingData = false
    private var dataResponse: Data?
    private let dataSignal = Signal()
    private var epoch = 0   // goes up on every disconnect, so waiters notice

    private var tail: Task<Void, Never>?

    /// Pauses before each retry of a write the glasses refused. Tests shorten them.
    var queueFullRetryDelays: [Duration] = [.milliseconds(150), .milliseconds(300), .milliseconds(450)]
    var busyRetryDelays: [Duration] = [.milliseconds(40), .milliseconds(80), .milliseconds(120)]
    /// How long control signals give the glasses to settle (SDK: 0.2 s).
    var signalSettle: Duration = .milliseconds(200)

    /// Makes one on its own link. Nil uses Bluetooth.
    public convenience init(transport: GlassesTransport? = nil) {
        self.init(link: transport ?? BluetoothTransport(restoreIdentifier: nil))
    }

    init(link transport: GlassesTransport) {
        self.transport = transport
        transport.onEvent = { [weak self] in self?.handle($0) }
    }

    // MARK: - Connecting

    /// Connects to the first Halo or Frame found, or to the one named `name`
    /// (for example "Halo 08"), and returns its name. Throws `timeout` if none
    /// is found and linked within `timeout`.
    ///
    /// For an app that runs its own glasses program. `BrilliantManager` connects
    /// by itself; do not call this on the `ble` of a manager.
    public func connect(
        name: String? = nil,
        timeout: Duration = .seconds(10),
        printResponseHandler: ((String) -> Void)? = nil,
        dataResponseHandler: ((Data) -> Void)? = nil,
        disconnectHandler: (() -> Void)? = nil
    ) async throws -> String {
        if let printResponseHandler { self.printResponseHandler = printResponseHandler }
        if let dataResponseHandler { self.dataResponseHandler = dataResponseHandler }
        if let disconnectHandler { self.disconnectHandler = disconnectHandler }
        if isConnected, let current = self.name, name == nil || name == current { return current }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            connectWaiter = (id, name, continuation)
            transport.startDiscovery()
            Task {
                try? await Task.sleep(for: timeout)
                guard let waiter = connectWaiter, waiter.id == id else { return }
                connectWaiter = nil
                transport.stopDiscovery()
                transport.disconnect()
                waiter.continuation.resume(throwing: BrilliantError.timeout)
            }
        }
    }

    /// Disconnects. The handlers are kept.
    public func disconnect() async {
        guard linked else { return }
        await settleAcks()
        transport.disconnect()
        dropped()
    }

    func startDiscovery() { transport.startDiscovery() }
    func stopDiscovery() { transport.stopDiscovery() }

    /// Links to one pair; used by `BrilliantManager`.
    func link(to glasses: DiscoveredGlasses) {
        names[glasses.id] = glasses.name
        pendingName = glasses.name
        transport.connect(to: glasses.id)
    }

    /// Closes the link without waiting; used by `BrilliantManager`.
    func unlink() {
        transport.disconnect()
        if linked { dropped() }
    }

    private var pendingName: String?

    private func handle(_ event: GlassesTransportEvent) {
        switch event {
        case .received(let data):
            received(data)
            return
        case .discovered(let glasses):
            names[glasses.id] = glasses.name
            if let waiter = connectWaiter, waiter.wanted == nil || waiter.wanted == glasses.name {
                transport.stopDiscovery()
                pendingName = glasses.name
                transport.connect(to: glasses.id)
            }
        case .linked(let type):
            linked = true
            self.type = type
            name = pendingName
            if let waiter = connectWaiter {
                connectWaiter = nil
                waiter.continuation.resume(returning: name ?? type.rawValue)
            }
        case .unlinked(let reason):
            if linked { dropped() }
            if let waiter = connectWaiter, reason != nil {
                connectWaiter = nil
                waiter.continuation.resume(throwing: BrilliantError.notConnected)
            }
        case .unavailable, .unknownGlasses:
            break
        }
        onLinkEvent?(event)
    }

    /// Clears what belongs to the connection; the handlers stay.
    private func dropped() {
        linked = false
        type = .unknown
        name = nil
        acksOutstanding = 0
        ackFailed = false
        awaitingPrint = false
        awaitingData = false
        printResponse = nil
        dataResponse = nil
        epoch += 1
        ackSignal.fire()
        printSignal.fire()
        dataSignal.fire()
        disconnectHandler?()
    }

    // MARK: - Sizes

    /// The longest Lua string one write can carry. Throws `notConnected`.
    public func maxLuaPayload() throws -> Int {
        guard isConnected else { throw BrilliantError.notConnected }
        return min(transport.maxWriteLength + 3, 512) - 3
    }

    /// The longest data payload one write can carry, after its 0x01 marker. Throws `notConnected`.
    public func maxDataPayload() throws -> Int {
        guard isConnected else { throw BrilliantError.notConnected }
        return min(transport.maxWriteLength + 3, 512) - 4
    }

    /// The largest write, at most `maxWrite` bytes, that exactly fills whole
    /// link-layer packets (244, 495, ...), as `ble_write_size` in the SDK.
    nonisolated public static func bleWriteSize(_ maxWrite: Int) -> Int {
        let packets = (maxWrite + 7) / 251
        return packets == 0 ? maxWrite : packets * 251 - 7
    }

    // MARK: - Receiving

    private func received(_ data: Data) {
        guard let marker = data.first else { return }
        if marker == 1 {
            let body = Data(data.dropFirst())
            if acksOutstanding > 0, data.count == Self.dataAckLength,
               data[data.startIndex + 1] == 1, data[data.startIndex + 2] == 0 {
                acksOutstanding -= 1
                if data[data.startIndex + 3] != 0 { ackFailed = true }
                ackSignal.fire()
            } else if awaitingData {
                awaitingData = false
                dataResponse = body
                dataSignal.fire()
            }
            dataResponseHandler?(body)
            for observer in dataObservers { observer(body) }
        } else {
            let text = String(decoding: data, as: UTF8.self)
            lastPrint = text
            if awaitingPrint {
                awaitingPrint = false
                printResponse = text
                printSignal.fire()
            }
            printResponseHandler?(text)
            for observer in printObservers { observer(text) }
        }
    }

    // MARK: - Flow control

    /// Waits until the glasses have acknowledged every packet `sendMessage` sent.
    /// Every other call that talks to the glasses waits for this first.
    public func waitForAcks(timeout: Duration = .seconds(5)) async throws {
        try await awaitAcks(max: 0, timeout: timeout)
    }

    private func awaitAcks(max: Int, timeout: Duration = .seconds(5)) async throws {
        let started = epoch
        while true {
            if ackFailed {
                ackFailed = false
                acksOutstanding = 0
                throw BrilliantError.messageFailed(lastPrint?.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if acksOutstanding <= max { return }
            guard epoch == started, linked else { throw BrilliantError.notConnected }
            if await !ackSignal.wait(timeout: timeout) {
                if ackFailed { continue }
                acksOutstanding = 0
                throw BrilliantError.timeout
            }
        }
    }

    /// Before a control signal: wait briefly, but never fail on a stuck program,
    /// which is what the signals are for.
    private func settleAcks() async {
        do { try await awaitAcks(max: 0, timeout: .seconds(1)) } catch {
            acksOutstanding = 0
            ackFailed = false
        }
    }

    // MARK: - Writing

    /// Runs `body` after everything asked for before it.
    private func serially<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor in
            _ = await previous?.value
            return try await body()
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }

    private func transmit(_ data: Data, acknowledged: Bool) async throws {
        guard isConnected else { throw BrilliantError.notConnected }
        guard data.count <= transport.maxWriteLength else { throw BrilliantError.payloadTooLarge }
        var queueFullTries = 0, busyTries = 0
        while true {
            do {
                try await transport.write(data, acknowledged: acknowledged)
                return
            } catch BrilliantError.glassesQueueFull where queueFullTries < queueFullRetryDelays.count {
                try await Task.sleep(for: queueFullRetryDelays[queueFullTries])
                queueFullTries += 1
            } catch BrilliantError.busy where busyTries < busyRetryDelays.count {
                try await Task.sleep(for: busyRetryDelays[busyTries])
                busyTries += 1
            }
        }
    }

    // MARK: - Lua command line

    /// Sends one line of Lua, at most `maxLuaPayload()` bytes. With `awaitPrint`,
    /// returns the next thing the glasses print, or throws `timeout`.
    @discardableResult
    public func sendLua(_ string: String, awaitPrint: Bool = false, timeout: Duration = .seconds(5)) async throws -> String? {
        try await serially { [self] in
            try await waitForAcks()
            awaitingPrint = awaitPrint
            printResponse = nil
            let started = epoch
            do {
                try await transmit(Data(string.utf8), acknowledged: true)
            } catch {
                awaitingPrint = false
                throw error
            }
            guard awaitPrint else { return nil }
            if printResponse == nil, awaitingPrint { _ = await printSignal.wait(timeout: timeout) }
            if let response = printResponse {
                printResponse = nil
                return response
            }
            awaitingPrint = false
            throw epoch == started ? BrilliantError.timeout : BrilliantError.notConnected
        }
    }

    /// LZ4-compresses `data` into one frame (`LZ4.compressFrame`) and sends it with
    /// `sendData`, as the SDK's compress_decompress example sends `lz4.frame.compress`
    /// output. The glasses program unpacks it with `frame.compression.decompress`.
    @discardableResult
    public func sendCompressedData(_ data: Data, awaitData: Bool = false,
                                   timeout: Duration = .seconds(5)) async throws -> Data? {
        try await sendData(LZ4.compressFrame(data), awaitData: awaitData, timeout: timeout)
    }

    /// Sends raw data after a 0x01 marker, at most `maxDataPayload()` bytes. With
    /// `awaitData`, returns the next data notification (without its marker).
    @discardableResult
    public func sendData(_ data: Data, awaitData: Bool = false, timeout: Duration = .seconds(5)) async throws -> Data? {
        try await serially { [self] in
            try await waitForAcks()
            awaitingData = awaitData
            dataResponse = nil
            let started = epoch
            do {
                try await transmit(Data([1]) + data, acknowledged: true)
            } catch {
                awaitingData = false
                throw error
            }
            guard awaitData else { return nil }
            if dataResponse == nil, awaitingData { _ = await dataSignal.wait(timeout: timeout) }
            if let response = dataResponse {
                dataResponse = nil
                return response
            }
            awaitingData = false
            throw epoch == started ? BrilliantError.timeout : BrilliantError.notConnected
        }
    }

    /// Discards printed output still arriving (a banner after a break or reset),
    /// returning after `quiet` of silence or `maxTotal` at the latest.
    public func drainPrintChannel(quiet: Duration = .milliseconds(250), maxTotal: Duration = .milliseconds(1500)) async {
        let end = ContinuousClock.now + maxTotal
        while ContinuousClock.now < end, linked {
            awaitingPrint = true
            printResponse = nil
            if await !printSignal.wait(timeout: quiet) || printResponse == nil { break }
        }
        awaitingPrint = false
        printResponse = nil
    }

    // MARK: - Signals

    /// Stops the running Lua program (0x03).
    public func sendBreakSignal() async throws { try await signal(.breakSignal) }
    /// Restarts the Lua virtual machine (0x04); Halo then runs `main.lua` if there is one.
    public func sendResetSignal() async throws { try await signal(.resetSignal) }
    /// Deletes `main.lua` and restarts Lua (0x05). Halo only.
    public func sendRemoveSignal() async throws { try await signal(.removeSignal) }

    private func signal(_ signal: BrilliantSignal) async throws {
        try await serially { [self] in
            await settleAcks()
            try await transmit(Data([signal.rawValue]), acknowledged: true)
            try await Task.sleep(for: signalSettle)
        }
    }

    // MARK: - Files

    /// Writes `content` to `framePath` on the glasses, replacing it, with the
    /// same commands as `upload_file_from_string`. Throws `luaError` with what
    /// the glasses printed when a command fails.
    public func uploadFileFromString(_ content: String, framePath: String = "main.lua") async throws {
        try await expect("1", try await sendLua("f=frame.file.open('\(framePath)','w');print(1)", awaitPrint: true))
        for command in try Self.uploadCommands(content, maxLuaPayload: try maxLuaPayload()) {
            try await expect("1", try await sendLua(command, awaitPrint: true))
        }
        try await expect("nil", try await sendLua("f:close();print(nil)", awaitPrint: true))
    }

    /// Uploads a local file to `framePath` on the glasses, replacing it.
    public func uploadFile(_ localFile: URL, framePath: String = "main.lua") async throws {
        try await uploadFileFromString(String(contentsOf: localFile, encoding: .utf8), framePath: framePath)
    }

    /// The `f:write("...");print(1)` commands `upload_file_from_string` sends for `content`.
    nonisolated static func uploadCommands(_ content: String, maxLuaPayload: Int) throws -> [String] {
        let escaped = content.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return try chunkLuaString(Array(escaped.utf8), maxChunkBytes: maxLuaPayload - 22)
            .map { "f:write(\"\($0)\");print(1)" }
    }

    /// Splits an escaped Lua string into chunks of at most `maxChunkBytes` bytes,
    /// never splitting a UTF-8 character or an escape, as `chunk_lua_string`.
    nonisolated static func chunkLuaString(_ payload: [UInt8], maxChunkBytes: Int) throws -> [String] {
        guard maxChunkBytes > 0 else { throw BrilliantError.payloadTooLarge }
        var chunks: [String] = []
        var index = 0
        while index < payload.count {
            var end = index + maxChunkBytes
            if end >= payload.count {
                end = payload.count
            } else {
                while end > index, payload[end] & 0xC0 == 0x80 { end -= 1 }
                var backslashes = 0
                while end - 1 - backslashes >= index, payload[end - 1 - backslashes] == 0x5C { backslashes += 1 }
                if backslashes % 2 == 1 { end -= 1 }
                guard end > index else { throw BrilliantError.payloadTooLarge }
            }
            chunks.append(String(decoding: payload[index..<end], as: UTF8.self))
            index = end
        }
        return chunks
    }

    /// The contents of a folder on the glasses ("" or "/" is the top).
    public func listFiles(_ path: String = "/") async throws -> [GlassesFile] {
        // Two lines, so each fits the smallest write (a 182-byte MTU).
        _ = try await sendLua("function _bk_ls(p) local t={} for _,e in ipairs(frame.file.listdir(p)) do "
            + "t[#t+1]=e.name..'\\1'..e.size..'\\1'..e.type end return table.concat(t,'\\2') end")
        let reply = try await sendLua("local ok,r=pcall(_bk_ls,'\(Self.luaQuoted(path))');print((ok and '=' or '!')..tostring(r))",
                                      awaitPrint: true) ?? ""
        let text = reply.trimmingCharacters(in: .newlines)
        guard text.hasPrefix("=") else { throw BrilliantError.luaError(String(text.dropFirst())) }
        return text.dropFirst().split(separator: "\u{2}").compactMap { entry in
            let parts = entry.split(separator: "\u{1}", omittingEmptySubsequences: false)
            guard parts.count == 3, let size = Int(parts[1]), let kind = Int(parts[2]) else { return nil }
            return GlassesFile(name: String(parts[0]), size: size, isDirectory: kind == 2)
        }
    }

    /// Deletes a file or an empty folder on the glasses.
    public func removeFile(_ path: String) async throws {
        try await runChecked("frame.file.remove('\(Self.luaQuoted(path))')")
    }

    /// Renames or moves a file on the glasses.
    public func renameFile(_ from: String, to: String) async throws {
        try await runChecked("frame.file.rename('\(Self.luaQuoted(from))','\(Self.luaQuoted(to))')")
    }

    /// Makes a folder on the glasses, with any missing parents.
    public func makeDirectory(_ path: String) async throws {
        try await runChecked("frame.file.mkdir('\(Self.luaQuoted(path))')")
    }

    /// Reads a text file from the glasses.
    public func readFile(_ path: String) async throws -> String {
        try await expect("1", try await sendLua("r=frame.file.open('\(Self.luaQuoted(path))','r');print(1)", awaitPrint: true))
        var content: [UInt8] = []
        while true {
            // Escaped with %q, and bytes above 127 as \ddd, so each reply is plain ASCII: a
            // newline cannot end it early, and a character split between reads survives.
            // 40 bytes give at most 160 characters, within one notification.
            let reply = try await sendLua(
                "local s=r:read(40);print(s==nil and '.' or '='..string.format('%q',s):gsub('[\\128-\\255]',"
                    + "function(c) return '\\\\'..c:byte() end))", awaitPrint: true) ?? ""
            let text = reply.trimmingCharacters(in: .newlines)
            if text == "." { break }
            guard text.hasPrefix("=") else { throw BrilliantError.luaError(text) }
            content += Self.unquoteBytes(String(text.dropFirst()))
        }
        _ = try await sendLua("r:close();print(nil)", awaitPrint: true)
        return String(decoding: content, as: UTF8.self)
    }

    private func runChecked(_ statement: String) async throws {
        let reply = try await sendLua("local ok,e=pcall(function() \(statement) end);print(ok and 1 or '!'..tostring(e))", awaitPrint: true) ?? ""
        try expect("1", reply)
    }

    private func expect(_ wanted: String, _ reply: String?) throws {
        let text = (reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text == wanted else { throw BrilliantError.luaError(text.hasPrefix("!") ? String(text.dropFirst()) : text) }
    }

    nonisolated static func luaQuoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Undoes Lua's `%q`: the quotes, `\"`, `\\`, `\` + newline, `\r`, `\0` and `\ddd`.
    nonisolated static func unquote(_ quoted: String) -> String {
        String(decoding: unquoteBytes(quoted), as: UTF8.self)
    }

    nonisolated static func unquoteBytes(_ quoted: String) -> [UInt8] {
        var bytes = Array(quoted.utf8)
        if bytes.first == 0x22 { bytes.removeFirst() }
        if bytes.last == 0x22 { bytes.removeLast() }
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            guard byte == 0x5C, i + 1 < bytes.count else { out.append(byte); i += 1; continue }
            let next = bytes[i + 1]
            if (0x30...0x39).contains(next) {
                var value = 0, used = 0
                while used < 3, i + 1 + used < bytes.count, (0x30...0x39).contains(bytes[i + 1 + used]) {
                    value = value * 10 + Int(bytes[i + 1 + used] - 0x30)
                    used += 1
                }
                out.append(UInt8(truncatingIfNeeded: value))
                i += 1 + used
            } else {
                out.append(next == 0x72 ? 0x0D : next == 0x6E ? 0x0A : next)
                i += 2
            }
        }
        return out
    }

    // MARK: - Messages

    /// Sends a message of up to 65535 bytes in packets, as `send_message`:
    /// `[0x01][code][size hi][size lo][data]`, then `[0x01][code][more data]`.
    ///
    /// On Halo the packets go without response, with no more unacknowledged than
    /// `receiveBufferSize` holds; it returns once the last is on its way, and a
    /// failure in that stretch is thrown by the next call (see `waitForAcks`).
    /// On Frame each packet is written with response and acknowledged before the
    /// next. The glasses program must acknowledge every packet as `data.lua` does.
    public func sendMessage(_ code: UInt8, _ payload: Data) async throws {
        guard payload.count <= 0xFFFF else { throw BrilliantError.payloadTooLarge }
        try await serially { [self] in
            guard isConnected else { throw BrilliantError.notConnected }
            let halo = type == .halo
            let packetSize = halo
                ? Self.bleWriteSize(min(transport.maxWriteLength, 512)) - 1
                : try maxDataPayload()
            let window = halo ? max(1, receiveBufferSize / (packetSize + 2)) : 1
            for packet in try Self.messagePackets(code, payload, packetSize: packetSize) {
                try await awaitAcks(max: window - 1)
                acksOutstanding += 1   // counted before the write: its ACK can come during it
                do {
                    try await transmit(Data([1]) + packet, acknowledged: !halo)
                } catch {
                    acksOutstanding = max(0, acksOutstanding - 1)
                    throw error
                }
                if !halo { try await awaitAcks(max: 0) }
            }
        }
    }

    /// The packets of one message, without the 0x01 marker each write adds.
    nonisolated static func messagePackets(_ code: UInt8, _ payload: Data, packetSize: Int) throws -> [Data] {
        guard packetSize > 3 else { throw BrilliantError.notConnected }
        guard payload.count <= 0xFFFF else { throw BrilliantError.payloadTooLarge }
        var rest = payload[...]
        var packets = [Data([code, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]) + rest.prefix(packetSize - 3)]
        rest = rest.dropFirst(packetSize - 3)
        while !rest.isEmpty {
            packets.append(Data([code]) + rest.prefix(packetSize - 1))
            rest = rest.dropFirst(packetSize - 1)
        }
        return packets
    }

    /// Sends sound to Halo's speaker characteristic, without response. Silently
    /// dropped when longer than one write, as in the SDK. Does nothing on Frame.
    /// Throws `notConnected`.
    public func sendAudio(_ data: Data) async throws {
        guard isConnected else { throw BrilliantError.notConnected }
        guard data.count <= transport.maxWriteLength else { return }
        try await transport.writeSpeaker(data)
    }
}

/// The one-byte control signals the glasses' command line takes.
public enum BrilliantSignal: UInt8, Sendable {
    /// Stops the running Lua program.
    case breakSignal = 0x03
    /// Restarts the Lua virtual machine.
    case resetSignal = 0x04
    /// Halo: deletes `main.lua` and restarts Lua.
    case removeSignal = 0x05
}

/// A file or folder on the glasses, from `BrilliantBle.listFiles`.
public struct GlassesFile: Equatable, Sendable {
    /// Its name, without the folder.
    public let name: String
    /// Bytes; 0 for a folder.
    public let size: Int
    /// A folder rather than a file.
    public let isDirectory: Bool
}

/// Wakes everything waiting on it; a waiter can also give up after a time.
@MainActor
final class Signal {
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    /// True when fired, false when the time ran out.
    func wait(timeout: Duration) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.waiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    func fire() {
        let all = waiters
        waiters = [:]
        for continuation in all.values { continuation.resume(returning: true) }
    }
}
