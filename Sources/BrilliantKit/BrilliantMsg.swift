import Foundation

/// Swift counterpart of brilliant_sdk's `brilliant_msg`: uploading the SDK's
/// Lua libraries and your glasses program, starting and stopping it, and
/// routing its messages by code to typed receivers (`RxPhoto`, `RxAudio`,
/// `RxTap`, `RxClick`).
///
/// ```swift
/// let frame = BrilliantMsg()
/// _ = try await frame.connect()
/// try await frame.uploadStdLuaLibs(["data", "plain_text"])
/// try await frame.uploadFrameApp(source: myLua)
/// try await frame.startFrameApp()
/// try await frame.sendMessage(0x0a, TxPlainText(text: "Hello").pack())
/// ```
///
/// A `BrilliantManager` has one too (`manager.msg`), on the same link, for
/// reading the kit program's messages yourself.
@MainActor
public final class BrilliantMsg {
    /// The layer below: the link, the command line and files.
    public let ble: BrilliantBle
    private var handlers: [UInt8: [(subscriber: ObjectIdentifier, handler: (Data) -> Void)]] = [:]

    /// Makes one on its own Bluetooth link, or on `ble`.
    public init(ble: BrilliantBle? = nil) {
        self.ble = ble ?? BrilliantBle()
        self.ble.dataObservers.append { [weak self] in self?.dispatch($0) }
    }

    /// Connects, by default to the first Halo or Frame found, and with
    /// `initialize` stops whatever runs (break, reset, break) and clears the
    /// printed banner, as the SDK does. Returns the glasses' name.
    @discardableResult
    public func connect(initialize: Bool = true, name: String? = nil) async throws -> String {
        let device = try await ble.connect(name: name)
        guard initialize else { return device }
        do {
            try await ble.sendBreakSignal()
            try await ble.sendResetSignal()
            try await ble.sendBreakSignal()
            await ble.drainPrintChannel()
        } catch {
            await ble.disconnect()
            throw error
        }
        return device
    }

    /// Disconnects.
    public func disconnect() async { await ble.disconnect() }

    /// True while linked.
    public var isConnected: Bool { ble.isConnected }

    /// Shows a short line with `frame.display.text`, before any program runs.
    public func printShortText(_ text: String = "") async throws {
        let sanitized = text.replacingOccurrences(of: "'", with: "\\'").replacingOccurrences(of: "\n", with: "")
        let command = ble.type == .frame
            ? "frame.display.text('\(sanitized)',1,1);frame.display.show();print(0)"
            : "frame.display.clear();frame.display.text('\(sanitized)',50,50);print(0)"
        try await ble.sendLua(command, awaitPrint: true)
    }

    /// The SDK's Lua libraries this kit carries: data, audio, battery, camera,
    /// code, image_sprite_block, imu, plain_text, sprite, sprite_coords, tap,
    /// text_page and text_sprite_block.
    nonisolated public static func stdLuaLib(_ name: String, minified: Bool = true) -> String? {
        let file = minified ? "\(name).min" : name
        guard let url = Bundle.module.url(forResource: file, withExtension: "lua", subdirectory: "sdk-lua") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Uploads the SDK's Lua libraries a program `require`s, as `data.min.lua` and so on.
    public func uploadStdLuaLibs(_ names: [String] = ["data"], minified: Bool = true) async throws {
        for name in names {
            guard let source = Self.stdLuaLib(name, minified: minified) else { throw BrilliantError.invalidData }
            try await ble.uploadFileFromString(source, framePath: minified ? "\(name).min.lua" : "\(name).lua")
        }
    }

    /// Uploads your glasses program without running it.
    public func uploadFrameApp(_ localFile: URL, frameFilename: String = "frame_app.lua") async throws {
        try await ble.uploadFile(localFile, framePath: frameFilename)
    }

    /// Uploads your glasses program from a string without running it.
    public func uploadFrameApp(source: String, frameFilename: String = "frame_app.lua") async throws {
        try await ble.uploadFileFromString(source, framePath: frameFilename)
    }

    /// Runs the uploaded program with `require`. A program loops for ever, so with
    /// `awaitPrint` this waits for the first thing it prints to say it started.
    public func startFrameApp(_ name: String = "frame_app", awaitPrint: Bool = true) async throws {
        try await ble.sendLua("require('\(name)')", awaitPrint: awaitPrint)
    }

    /// Stops the running program with a break, and with `reset` restarts Lua too.
    public func stopFrameApp(reset: Bool = true) async throws {
        try await ble.sendBreakSignal()
        if reset { try await ble.sendResetSignal() }
    }

    /// Shows what the glasses print, by default with Swift's `print`.
    public func attachPrintResponseHandler(_ handler: @escaping (String) -> Void = { Swift.print($0) }) {
        ble.printResponseHandler = handler
    }

    /// Stops showing what the glasses print.
    public func detachPrintResponseHandler() {
        ble.printResponseHandler = nil
    }

    /// Sends a message for the glasses program, as `send_message`.
    public func sendMessage(_ code: UInt8, _ payload: Data) async throws {
        try await ble.sendMessage(code, payload)
    }

    /// Sends a typed message, as `sendMessage(code, message.pack())`.
    public func sendMessage(_ code: UInt8, _ message: some TxMessage) async throws {
        try await ble.sendMessage(code, message.pack())
    }

    /// Calls `handler` with every message from the glasses whose code is in
    /// `codes`, as `[code][payload]`.
    public func registerDataResponseHandler(_ subscriber: AnyObject, codes: [UInt8], handler: @escaping (Data) -> Void) {
        for code in codes {
            handlers[code, default: []].append((ObjectIdentifier(subscriber), handler))
        }
    }

    /// Stops calling the subscriber's handlers.
    public func unregisterDataResponseHandler(_ subscriber: AnyObject) {
        let id = ObjectIdentifier(subscriber)
        for code in Array(handlers.keys) {
            handlers[code]?.removeAll { $0.subscriber == id }
            if handlers[code]?.isEmpty == true { handlers[code] = nil }
        }
    }

    /// Messages with these codes, as `[code][payload]`, until the stream is dropped.
    public func messages(codes: [UInt8]) -> AsyncStream<Data> {
        let token = StreamToken()
        return AsyncStream { continuation in
            registerDataResponseHandler(token, codes: codes) { continuation.yield($0) }
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.unregisterDataResponseHandler(token) }
            }
        }
    }

    private func dispatch(_ data: Data) {
        guard let code = data.first, let list = handlers[code] else { return }
        for entry in list { entry.handler(data) }
    }
}

private final class StreamToken: Sendable {}
