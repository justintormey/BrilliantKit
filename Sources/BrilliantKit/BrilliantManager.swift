import CoreBluetooth
import Foundation
import Observation

/// Connection states for a Brilliant Labs device (Frame or Halo).
///
/// Read it from `BrilliantManager.connectionState`. Most calls need `.ready`.
public enum BrilliantConnectionState: String, Sendable {
    /// No link, and the manager is not trying to make one.
    case disconnected
    /// Looking for glasses nearby.
    case scanning
    /// Several pairs are in range and none was chosen before. Call
    /// `BrilliantManager.choose(_:)` with one from `nearby`.
    case choosing
    /// Linking to the chosen pair.
    case connecting
    /// Linked, but the glasses program is not running.
    case connected
    /// Uploading and starting the glasses program.
    case luaLoading
    /// The glasses program is running. Display, microphone, camera and speaker calls work.
    case ready
    /// The link dropped; waiting for the same pair to come back.
    case reconnecting
    /// The link is closing.
    case disconnecting
}

/// Which Brilliant Labs device we're talking to.
///
/// Detected at characteristic-discovery time: the presence of the audio TX
/// characteristic (`7a230005`) identifies a Halo; its absence identifies a
/// Frame. This mirrors the official SDK's detection logic
/// (`brilliant_ble.py`: `if self._audio_tx_characteristic is not None: HALO`).
public enum BrilliantDeviceType: String, Sendable {
    /// Not linked yet, or the link was lost.
    case unknown
    /// Brilliant Labs Frame.
    case frame
    /// Brilliant Labs Halo.
    case halo
}

/// What the firmware on a Halo can do, from the glasses program's READY message.
/// Read it from `BrilliantManager.capabilities`.
public struct HaloCapabilities: OptionSet, Sendable {
    /// The capability bits, as the glasses program sends them.
    public let rawValue: UInt8
    /// Makes a set from the bits the glasses program sends.
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The glasses have a speaker that can play a stream (`BrilliantManager.speaker`).
    public static let speaker = HaloCapabilities(rawValue: 1 << 0)
    /// The microphone can cancel the glasses' own speaker (`frame.microphone.aec`).
    public static let echoCancelling = HaloCapabilities(rawValue: 1 << 1)
    /// A voice can wake the glasses from standby (`HaloStandbyPolicy.soundWake`).
    public static let soundWake = HaloCapabilities(rawValue: 1 << 2)
    /// The glasses can go to standby (`BrilliantManager.enterStandby`, `standbyPolicy`).
    public static let standby = HaloCapabilities(rawValue: 1 << 3)
    /// The picture can be moved in the wearer's view (`BrilliantManager.displayPan`).
    public static let displayPan = HaloCapabilities(rawValue: 1 << 4)
    /// The glasses report whether they are charging (`BrilliantManager.isCharging`).
    public static let chargingReport = HaloCapabilities(rawValue: 1 << 5)
    /// The firmware sets shutter, gain and white balance (`frame.camera.auto`):
    /// `BrilliantManager.setManualExposure` and the rest. Frame's firmware has it; Halo's does not yet.
    public static let exposureControl = HaloCapabilities(rawValue: 1 << 6)
    /// Halo's picture controls (`frame.camera.mpix`): `BrilliantManager.setCameraControl`, `cameraStats`.
    public static let pictureControls = HaloCapabilities(rawValue: 1 << 7)
}

/// How Halo's microphone sound travels over Bluetooth.
public enum HaloMicrophoneCodec: UInt8, Sendable {
    /// 16-bit PCM at `haloMicrophoneRate`.
    case pcm = 0
    /// LC3 at 16 kHz, 32 kbps: an eighth of the PCM bytes. Decoded on the phone,
    /// so `onAudioData` still gets 16 kHz PCM.
    case lc3 = 1
}

/// BLE UUIDs. Frame and Halo share the service + TX/RX characteristics; only
/// Halo exposes the audio TX characteristic.
///
/// Low-level. Apps do not need these: `BrilliantManager` finds the glasses
/// itself. It may become internal before 1.0.
public struct BrilliantUUIDs: Sendable {
    /// The Brilliant Labs Bluetooth service that Frame and Halo advertise.
    public static nonisolated(unsafe) let service = CBUUID(string: "7A230001-5475-A6A4-654C-8431F6AD49C4")
    /// The characteristic the phone writes to (Lua commands and messages).
    public static nonisolated(unsafe) let txCharacteristic = CBUUID(string: "7A230002-5475-A6A4-654C-8431F6AD49C4")
    /// The characteristic the glasses send on (printed text and messages).
    public static nonisolated(unsafe) let rxCharacteristic = CBUUID(string: "7A230003-5475-A6A4-654C-8431F6AD49C4")
    /// Halo-exclusive audio output characteristic (speaker).
    public static nonisolated(unsafe) let audioTxCharacteristic = CBUUID(string: "7A230005-5475-A6A4-654C-8431F6AD49C4")
}

/// Connects to Frame or Halo and talks to the program running on it.
///
/// The user picks a pair once; after that only that pair is connected, and a
/// dropped link is picked up again without being asked. Halo runs the kit's own
/// `halo_app.lua`; Frame runs the scripts bundled in the app.
///
/// Make one and share it across the app (settings, status pill, `GeminiSession`).
/// It is `@MainActor` and `@Observable`: read its properties from SwiftUI, and
/// every callback runs on the main actor.
@MainActor
@Observable
public final class BrilliantManager {
    /// Where the link and the glasses program are. Most calls need `.ready`.
    public private(set) var connectionState: BrilliantConnectionState = .disconnected
    /// Frame or Halo, once linked. `.unknown` while not linked.
    public private(set) var deviceType: BrilliantDeviceType = .unknown
    /// Battery percentage, 1 to 100. Nil until the glasses report it.
    public private(set) var batteryLevel: Int?
    /// Nil until glasses that can tell have said.
    public private(set) var isCharging: Bool?
    /// When the glasses last reported their battery.
    public private(set) var batteryUpdatedAt: Date?
    /// Level (nil when unknown) and charging, whenever the glasses report them.
    public var onBatteryChanged: ((Int?, Bool?) -> Void)?
    /// Halo's firmware version, from the glasses program's READY message.
    /// Nil until the glasses program reports it.
    public private(set) var firmwareVersion: String?
    /// What the glasses' firmware can do. Empty until the Halo program is running.
    public private(set) var capabilities: HaloCapabilities = []
    /// The glasses ran an older program than this kit's (READY with a protocol
    /// below 3). It is uploaded again once per launch.
    public private(set) var programIsStale = false
    /// The firmware is older than `HaloFirmware.recommended`.
    public var firmwareNeedsUpdate: Bool { isHalo && HaloFirmware.needsUpdate(firmwareVersion) }
    /// What to tell the user when `firmwareNeedsUpdate`; nil otherwise.
    public var firmwareAdvice: String? {
        guard firmwareNeedsUpdate, let firmwareVersion else { return nil }
        return HaloFirmware.advice(for: firmwareVersion)
    }
    /// What went wrong last, in words for the user. Nil when all is well.
    public private(set) var problem: String?
    /// The glasses did not answer, probably because another app's startup
    /// program is holding them. See `removeStartupProgram()`.
    public private(set) var startupProgramSuspected = false

    /// Pairs found while looking.
    public private(set) var nearby: [DiscoveredGlasses] = []
    /// The pair this app connects to.
    public private(set) var chosen: DiscoveredGlasses?

    /// The linked glasses are a Halo.
    public var isHalo: Bool { deviceType == .halo }

    /// Halo can send 8000 or 16000. Frame always sends 8000.
    public var haloMicrophoneRate = 8000
    /// PCM unless asked for. LC3 always runs at 16 kHz.
    public var haloMicrophoneCodec: HaloMicrophoneCodec = .pcm
    /// Asks the glasses to cancel their own speaker and filter for voice.
    /// Only takes effect with LC3, and only where `capabilities` has `.echoCancelling`.
    public var haloMicrophoneEchoCancelling = false
    /// The glasses skip their start tone, for an app that plays its own cue.
    public var haloMicrophoneQuiet = false
    /// The rate of the PCM `onAudioData` delivers.
    public var microphoneRate: Int {
        guard isHalo else { return 8000 }
        return haloMicrophoneCodec == .lc3 ? 16000 : haloMicrophoneRate
    }

    // Callbacks, all on the main actor.

    /// Microphone sound as 16-bit little-endian mono PCM at `microphoneRate`,
    /// after `setMicrophoneEnabled(true)`. LC3 is decoded first.
    ///
    /// `GeminiSession.start` replaces this while a conversation uses the glasses,
    /// and `GeminiSession.end` sets it to nil. Set it again after a conversation
    /// if your app needs it.
    public var onAudioData: ((Data) -> Void)?
    /// Every whole photo as JPEG, whether `takePhoto` or `capturePhoto` asked for it.
    public var onPhotoData: ((Data) -> Void)?
    /// One press of Halo's button.
    public var onButtonSingle: (() -> Void)?
    /// Two quick presses of Halo's button.
    public var onButtonDouble: (() -> Void)?
    /// A long press of Halo's button.
    public var onButtonLong: (() -> Void)?
    /// A tap on the frame (Frame and Halo). One tap only: two and three are `onDoubleTap`, `onTripleTap`.
    public var onTap: (() -> Void)?
    /// Two quick taps on Halo's frame.
    public var onDoubleTap: (() -> Void)?
    /// Three quick taps on Halo's frame.
    public var onTripleTap: (() -> Void)?
    /// IMU readings while `startIMU` is on, smoothed, with pitch and roll. Halo only.
    public var onIMU: ((IMUData) -> Void)?
    /// An iPhone notification arrived, changed or went (Halo, after `setNotifications(true)`).
    public var onNotification: ((GlassesNotification) -> Void)?
    /// Whether a paired iPhone can send notifications, when that changes.
    public var onNotificationsAvailable: ((Bool) -> Void)?
    /// Whether the glasses forward iPhone notifications. Kept across reconnects.
    public private(set) var notificationsEnabled = false
    /// Set the glasses' clock and time zone from the phone each time the program
    /// starts (Halo). The glasses count from 0 at power-on otherwise.
    public var setsClockOnConnect = true
    /// The glasses stopped the microphone themselves, for example for a call.
    /// The text says why.
    ///
    /// `GeminiSession.start` replaces this while a conversation uses the glasses
    /// (it ends the conversation), and `GeminiSession.end` sets it to nil.
    public var onMicrophoneLost: ((String) -> Void)?
    /// A line of the manager's log, in plain words, for a debug screen.
    ///
    /// `GlassesStatusSection` replaces this when it appears.
    public var onEvent: ((String) -> Void)?

    /// Halo's speaker, for replies played on the glasses.
    public let speaker: HaloSpeaker

    /// The SDK-style layers under this manager, on the same link: `ble` for Lua
    /// commands, files and raw messages, `msg` for reading the kit program's
    /// messages with `RxAudio`, `RxPhoto`, `RxTap` or `RxClick`. Sending your own
    /// messages to the kit program does nothing; it only reads the codes in
    /// `KitCommand`.
    public let ble: BrilliantBle
    public let msg: BrilliantMsg

    // MARK: Power (Halo)

    /// Whether Halo is awake or in standby, as far as the phone knows.
    public private(set) var powerState: HaloPowerState = .awake
    /// When the glasses sleep by themselves. Nil (the default) is never.
    public var standbyPolicy: HaloStandbyPolicy? { didSet { if standbyPolicy != oldValue { sendPolicy() } } }
    /// Holds off the idle policy, as while a conversation runs.
    public var keepsAwake = false { didSet { if keepsAwake != oldValue { sendPolicy() } } }
    /// The glasses woke by themselves: a press (`.button`), a voice (`.sound`) or
    /// anything else, the phone included (`.bluetooth`). Taps do not wake them.
    public var onWake: ((HaloWakeSource) -> Void)?
    /// The last standby heartbeat.
    public private(set) var lastKeepalive: Date?
    /// The glasses started their microphone on waking and nobody has asked for it
    /// yet. Its sound waits in `takeWakeAudio()`.
    public private(set) var micStartedByGlasses = false

    // MARK: Display pan (Halo)
    /// Where the picture sits in the wearer's view. The kit does not save it: the
    /// app keeps it and sets it after launch. Sent 600 ms after the last change
    /// (the glasses write it to flash) and again after every program start.
    /// Nil sends nothing, and the glasses keep the pan they have.
    public var displayPan: HaloPan? { didSet { if displayPan != oldValue { schedulePan() } } }

    /// What to tell the user when the glasses refuse to pair with this phone.
    /// `problem` is set to this when a first pairing fails.
    public static let pairingHelp = """
    The glasses refused this phone. Hold their button for 5 seconds until it chimes, then try again. \
    If that fails, open Settings > Bluetooth, tap the i beside the glasses and choose Forget This Device.
    """

    private let transport: GlassesTransport
    private let defaults: UserDefaults
    private static let chosenIDKey = "BrilliantKit.glassesID"
    private static let chosenNameKey = "BrilliantKit.glassesName"

    /// How long to keep looking for a second pair after finding the first.
    var settleTime: Duration = .seconds(3)
    var readyTimeout: Duration = .seconds(5)
    var photoTimeout: Duration = .seconds(12)

    private var wantsConnection = false
    private var settleTask: Task<Void, Never>?
    private var launchTask: Task<Void, Never>?
    private var restarts = 0

    private var lastWrite: Task<Void, Error>?
    private var readyWaiter: (id: UUID, continuation: CheckedContinuation<Void, Error>)?
    private var photoWaiter: (id: UUID, continuation: CheckedContinuation<Data, Error>)?
    /// Callers waiting for a reply message, by its report code.
    private var replyWaiters: [UInt8: [(id: UUID, continuation: CheckedContinuation<Data, Error>)]] = [:]
    /// The IMU stream the app asked for, sent again whenever the program starts.
    private var imuInterval: Double?
    private var notificationTextParts: [UInt8: Data] = [:]
    private var imuReader: RxIMU?
    private var photo = PhotoAssembler()
    private var micDecoder = LC3MicDecoder()
    /// The running microphone stream sends LC3 (from the glasses' `micStarted`).
    private var micStreamIsLC3 = false
    /// The last microphone message asked for "on" and the glasses' stream is still running.
    private var microphoneAsked = false
    private var lastLuaText: String?
    /// The last lens screen asked for, re-sent when the lens did not wake (NOTICE 5).
    private var lastRows: Data?
    /// Standby blanked the lens; the next wake draws `lastRows` again.
    private var lensBlankedByStandby = false
    private var lensRetries = 0
    private var lensRetryTask: Task<Void, Never>?
    /// Goes up with every screen asked for; a screen still waiting to go out is
    /// skipped once a newer one exists.
    private var lensScreen = 0
    /// Pauses before each retry of a write the glasses refused. Tests shorten them.
    var queueFullRetryDelays: [Duration] {
        get { ble.queueFullRetryDelays }
        set { ble.queueFullRetryDelays = newValue }
    }
    var busyRetryDelays: [Duration] {
        get { ble.busyRetryDelays }
        set { ble.busyRetryDelays = newValue }
    }
    var lensRetryDelay: Duration = .milliseconds(200)
    /// How long `enterStandby` waits for the glasses to say they sleep.
    var standbyTimeout: Duration = .seconds(5)
    /// How long a write waits for the glasses to wake before it goes anyway.
    var wakeTimeout: Duration = .milliseconds(1500)
    /// A microphone the glasses started on waking is turned off after this, unless asked for.
    var wakeMicrophoneLimit: Duration = .seconds(5)
    private var wakeAudio = Data()
    private let wakeAudioLimit = 16000 * 2 * 5   // 5 seconds of 16 kHz PCM
    private var wakeGeneration = 0
    /// Whether the glasses start their microphone when a sound or a press wakes them
    /// from this standby: set when they go to sleep, from what asked for it.
    private var listensOnWake = false
    /// Listen on wake for a standby the glasses chose (idle policy), and for one asked for.
    private var policyListensOnWake = false
    private var requestedListenOnWake = false
    /// The glasses hold an idle policy (idle > 0). Without one nothing is sent, as before.
    private var policyOnGlasses = false
    /// How long `displayPan` waits for more changes before it is sent. Tests shorten it.
    var panDebounce: Duration = .milliseconds(600)
    private var panTask: Task<Void, Never>?

    /// Makes a manager. It does not connect until `connectAndPrepare` is called.
    ///
    /// - Parameter restoreIdentifier: pass one only if the app has the
    ///   bluetooth-central background mode. iOS then relaunches the app for the glasses.
    /// - Parameter defaults: where the chosen pair is remembered.
    /// - Parameter transport: the link to use. Nil uses Bluetooth. Pass an
    ///   `EmulatorTransport` (Debug builds only) to drive a virtual Halo.
    public init(
        restoreIdentifier: String? = nil,
        defaults: UserDefaults = .standard,
        transport: GlassesTransport? = nil
    ) {
        self.defaults = defaults
        let transport = transport ?? BluetoothTransport(restoreIdentifier: restoreIdentifier)
        self.transport = transport
        speaker = HaloSpeaker(transport: transport)
        ble = BrilliantBle(link: transport)
        msg = BrilliantMsg(ble: ble)
        if let id = defaults.string(forKey: Self.chosenIDKey).flatMap(UUID.init(uuidString:)) {
            chosen = DiscoveredGlasses(id: id, name: defaults.string(forKey: Self.chosenNameKey) ?? "Glasses")
        }
        ble.onLinkEvent = { [weak self] in self?.handle($0) }
        ble.printObservers.append { [weak self] in self?.printed($0) }
        ble.dataObservers.append { [weak self] in self?.receivedMessage($0) }
        (transport as? BluetoothTransport)?.onLog = { [weak self] in self?.logEvent($0) }
        transport.onSpeakerRoom = { [weak self] in self?.speaker.roomAvailable() }
        speaker.log = { [weak self] in self?.logEvent($0) }
        speaker.sendControl = { [weak self] payload in
            guard let self else { throw BrilliantError.notConnected }
            guard self.connectionState == .ready else { throw BrilliantError.notReady }
            guard self.isHalo else { throw BrilliantError.notSupported }
            try await self.send(.speaker, payload)
        }
    }

    // MARK: - Connecting

    /// Connects to the chosen pair, or looks for one to choose. Returns when
    /// the glasses are ready, a choice is needed, or time runs out. A chosen
    /// pair is still waited for in the background after that.
    public func connectAndPrepare(timeout: TimeInterval? = nil) async {
        let firstTime = chosen == nil
        if connectionState == .disconnected { begin() }
        if connectionState == .connected { launch() }

        // A first pairing waits for the user to answer iOS.
        let deadline = Date().addingTimeInterval(timeout ?? (firstTime ? 45 : 12))
        while Date() < deadline {
            switch connectionState {
            case .ready, .choosing, .disconnected: return
            case .connected where launchTask == nil: return
            default: try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard connectionState != .ready else { return }
        if firstTime {
            let found = chosen != nil
            disconnect()
            if found { forgetChoice() }
            problem = found ? Self.pairingHelp
                : "No glasses found. Put them on the charger for a moment to wake them, and close the Noa app."
        }
    }

    private func begin() {
        wantsConnection = true
        problem = nil
        restarts = 0
        if let chosen {
            connectionState = .connecting
            logEvent("Connecting to \(chosen.name)")
            ble.link(to: chosen)
        } else {
            look()
        }
    }

    private func look() {
        nearby = []
        settleTask?.cancel()
        settleTask = nil
        connectionState = .scanning
        logEvent("Looking for glasses")
        ble.startDiscovery()
    }

    /// Looks for pairs and waits for `choose(_:)`, even if only one is found.
    public func chooseAnother() {
        stopLink()
        forgetChoice()
        wantsConnection = true
        problem = nil
        look()
        connectionState = .choosing
    }

    /// Connects to this pair now and from now on.
    public func choose(_ glasses: DiscoveredGlasses) {
        chosen = glasses
        defaults.set(glasses.id.uuidString, forKey: Self.chosenIDKey)
        defaults.set(glasses.name, forKey: Self.chosenNameKey)
        settleTask?.cancel()
        settleTask = nil
        ble.stopDiscovery()
        begin()
    }

    private func forgetChoice() {
        chosen = nil
        defaults.removeObject(forKey: Self.chosenIDKey)
        defaults.removeObject(forKey: Self.chosenNameKey)
    }

    /// Closes the link and stops trying to reconnect. The chosen pair is kept,
    /// so the next `connectAndPrepare` goes straight to it.
    public func disconnect() {
        guard connectionState != .disconnected else { return }
        stopLink()
        logEvent("Disconnected")
    }

    private func stopLink() {
        wantsConnection = false
        settleTask?.cancel()
        settleTask = nil
        launchTask?.cancel()
        launchTask = nil
        ble.unlink()
        cleanup()
        connectionState = .disconnected
    }

    private func cleanup() {
        deviceType = .unknown
        batteryLevel = nil
        isCharging = nil
        batteryUpdatedAt = nil
        firmwareVersion = nil
        capabilities = []
        powerState = .awake
        policyOnGlasses = false
        listensOnWake = false
        policyListensOnWake = false
        requestedListenOnWake = false
        lastKeepalive = nil
        micStartedByGlasses = false
        wakeAudio = Data()
        wakeGeneration += 1
        forgetMicrophoneStream()
        speaker.linkDropped()
        lastRows = nil
        lensBlankedByStandby = false
        lensRetryTask?.cancel()
        lensRetryTask = nil
        panTask?.cancel()
        panTask = nil
        lastWrite = nil
        finishReady(.failure(BrilliantError.notConnected))
        finishPhoto(.failure(BrilliantError.notConnected))
        for code in replyWaiters.keys { finishReply(code, .failure(BrilliantError.notConnected)) }
    }

    private func handle(_ event: GlassesTransportEvent) {
        switch event {
        case .unavailable(let reason):
            logEvent(reason)
            problem = reason
            // A chosen pair is picked up again when Bluetooth comes back.
            if chosen == nil, connectionState != .disconnected { stopLink() }

        case .discovered(let glasses):
            found(glasses)

        case .unknownGlasses:
            // iOS forgot the ID, as after a factory reset. Look for the same name.
            logEvent("iOS no longer knows \(chosen?.name ?? "the glasses")")
            look()

        case .linked(let type):
            guard wantsConnection else { return }
            deviceType = type
            connectionState = .connected
            logEvent("Linked to \(type.rawValue)")
            launch()

        case .unlinked(let reason):
            logEvent("Link lost: \(reason ?? "no reason given")")
            launchTask?.cancel()
            launchTask = nil
            cleanup()
            if let reason { problem = reason }
            guard wantsConnection, let chosen else {
                connectionState = .disconnected
                return
            }
            connectionState = .reconnecting
            Task {
                // A refused link fails at once; do not spin on it.
                try? await Task.sleep(for: .milliseconds(500))
                if connectionState == .reconnecting { ble.link(to: chosen) }
            }

        case .received:
            break   // BrilliantBle hands these on to printed(_:) and receivedMessage(_:)
        }
    }

    private func found(_ glasses: DiscoveredGlasses) {
        guard connectionState == .scanning || connectionState == .choosing else { return }
        guard !nearby.contains(where: { $0.id == glasses.id }) else { return }
        nearby.append(glasses)
        logEvent("Found \(glasses.name)")

        guard connectionState == .scanning, settleTask == nil else { return }
        settleTask = Task {
            try? await Task.sleep(for: settleTime)
            guard !Task.isCancelled, connectionState == .scanning else { return }
            if let wanted = chosen {
                if let same = nearby.first(where: { $0.name == wanted.name }) {
                    choose(same)
                } else {
                    connectionState = .choosing
                }
            } else if nearby.count == 1 {
                choose(nearby[0])
            } else {
                connectionState = .choosing
            }
        }
    }

    // MARK: - Starting the glasses program

    private func launch() {
        guard launchTask == nil else { return }
        launchTask = Task {
            try? await startLuaApp()
            if !Task.isCancelled { launchTask = nil }
        }
    }

    /// Uploads and starts the glasses program. Connecting does this already.
    ///
    /// Low-level: apps do not need to call it. It may become internal before 1.0.
    /// Throws `notConnected` unless the state is `.connected`, `commandLineBusy`
    /// when the glasses do not answer, and `programDidNotStart` when the program
    /// does not report ready.
    public func startLuaApp() async throws {
        guard connectionState == .connected else { throw BrilliantError.notConnected }
        connectionState = .luaLoading
        startupProgramSuspected = false
        lastLuaText = nil
        do {
            // Writing straight after connecting can make the device drop the link.
            try await Task.sleep(for: .milliseconds(600))
            if isHalo { try await startHaloApp() } else { try await startFrameApp() }
            connectionState = .ready
            problem = nil
            logEvent("Glasses program running")
            policyOnGlasses = false   // the program that just started has none
            sendPolicy()
            panTask?.cancel()
            panTask = Task { await sendPan() }
            if isHalo, let imuInterval { Task { try? await send(.sensors, Data([Self.imuUnits(imuInterval)])) } }
            if isHalo, setsClockOnConnect { Task { try? await setClock() } }
            if isHalo, notificationsEnabled { Task { try? await send(.notifications, Data([1])) } }
        } catch {
            logEvent("Could not start the glasses program: \(error.localizedDescription)")
            if connectionState == .luaLoading {
                connectionState = .connected
                problem = error.localizedDescription
            }
            throw error
        }
    }

    private func startHaloApp() async throws {
        let program = try HaloProgram.bundled()
        var forceUpload = false
        for attempt in 1...2 {
            try await takeCommandLine()
            // Skips the upload when the glasses already hold exactly these files.
            var upToDate = false
            if !forceUpload { upToDate = try await ask(program.checkCommand) }
            if !upToDate {
                _ = try await ask("pcall(frame.file.remove, \"\(HaloProgram.stampFilename)\");print(0)")
                for file in program.files {
                    try await ble.uploadFileFromString(file.content, framePath: file.name)
                }
                try await ble.uploadFileFromString(program.stamp, framePath: HaloProgram.stampFilename)
                logEvent("Uploaded the Halo program")
            }
            programIsStale = false
            try await waitForReady {
                try await self.ble.sendLua("require('\(HaloProgram.module)')")
            }
            // An older program answered although the stamp matched: upload it again, once.
            guard programIsStale, attempt == 1 else { return }
            logEvent("The glasses ran an older program; uploading it again")
            forceUpload = true
        }
    }

    /// Stops whatever is running and checks that the glasses answer.
    private func takeCommandLine() async throws {
        for attempt in 1...3 {
            try await ble.sendBreakSignal()
            try await Task.sleep(for: .milliseconds(50))
            if (try? await ask("print(0)")) == true { return }
            try Task.checkCancellation()
            logEvent("No answer from the command line (\(attempt))")
        }
        startupProgramSuspected = true
        throw BrilliantError.commandLineBusy
    }

    /// Deletes another app's startup program (`main.lua`) and restarts the
    /// glasses' Lua (`BrilliantBle.sendRemoveSignal`). Only for when they will
    /// not answer, and only when asked. Does nothing unless a Halo is linked
    /// (`.connected`). Starts the kit's program again 2 seconds later.
    public func removeStartupProgram() async {
        guard isHalo, connectionState == .connected else { return }
        try? await ble.sendRemoveSignal()
        logEvent("Removed the startup program")
        try? await Task.sleep(for: .seconds(2))
        launch()
    }

    private func waitForReady(_ start: @escaping () async throws -> Void) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            readyWaiter = (id, continuation)
            Task {
                do { try await start() } catch { finishReady(.failure(error), id: id) }
                try? await Task.sleep(for: readyTimeout)
                finishReady(.failure(BrilliantError.programDidNotStart(lastLuaText)), id: id)
            }
        }
    }

    private func finishReady(_ result: Result<Void, Error>, id: UUID? = nil) {
        guard let waiter = readyWaiter, id == nil || id == waiter.id else { return }
        readyWaiter = nil
        waiter.continuation.resume(with: result)
    }

    /// Stops the glasses program. The state goes from `.ready` to `.connected`.
    /// Throws if the write fails.
    public func stopLuaApp() async throws {
        try await ble.sendBreakSignal()
        if connectionState == .ready { connectionState = .connected }
    }

    // MARK: Frame's program, bundled by the app

    private let frameScripts = [
        "data.min", "battery.min", "camera.min", "code.min", "plain_text.min",
        "frame_app.min"   // Frame has too little memory for the readable version.
    ]

    private func startFrameApp() async throws {
        try await ble.sendBreakSignal()
        try await Task.sleep(for: .milliseconds(50))
        _ = try await ask("frame.stay_awake(true);print(0)")
        try? await sendFrameText("Loading...")
        try await Task.sleep(for: .milliseconds(100))

        for name in frameScripts {
            guard let content = loadFrameScript(named: name) else {
                logEvent("\(name).lua is not in the app bundle")
                throw BrilliantError.invalidData
            }
            try await ble.uploadFileFromString(content, framePath: "\(name).lua")
            logEvent("Uploaded \(name).lua")
        }
        try await ble.sendLua("require('frame_app.min')")
        try await Task.sleep(for: .milliseconds(200))
    }

    /// The app's own copy first; the SDK's libraries otherwise.
    private func loadFrameScript(named name: String) -> String? {
        let own = ["Lua", "Resources/Lua", nil]
            .compactMap { Bundle.main.url(forResource: name, withExtension: "lua", subdirectory: $0) }
            .lazy
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .first
        guard own == nil, name.hasSuffix(".min") else { return own }
        return BrilliantMsg.stdLuaLib(String(name.dropLast(4)))
    }

    // MARK: Command line

    /// Runs a command that prints 0 for yes or 1 for no.
    private func ask(_ command: String) async throws -> Bool {
        let reply = try await ble.sendLua(command, awaitPrint: true, timeout: .seconds(2))
        return reply?.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
    }

    // MARK: - Microphone and speaker

    /// Turns the glasses' microphone on or off. Sound goes to `onAudioData`.
    ///
    /// On Halo it uses `haloMicrophoneRate`, `haloMicrophoneCodec`,
    /// `haloMicrophoneEchoCancelling` and `haloMicrophoneQuiet`; set them first.
    /// Turning it on also keeps a microphone the glasses started on waking.
    /// Throws `notReady` unless the state is `.ready`.
    public func setMicrophoneEnabled(_ enabled: Bool) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        let payload = isHalo ? haloMicrophonePayload(enabled) : Data([enabled ? 1 : 0])
        // A new stream starts with a new decoder: a stale one gives silence for seconds.
        // "On" while already on keeps the running stream (the glasses ignore it, or
        // restart it with MIC_END first for a new config), so its decoder stays.
        // So does a microphone the glasses started on waking.
        if enabled && !microphoneAsked && !micStartedByGlasses { micDecoder.reset() }
        // From here on its sound goes to onAudioData.
        micStartedByGlasses = false
        try await send(.microphone, payload)
        microphoneAsked = enabled
        logEvent("Microphone \(enabled ? "on" : "off")")
    }

    /// `[on][rate/1000]`, or `[on][rate/1000][codec][flags]` when LC3 or a flag is
    /// asked for. Flags: bit0 echo cancelling, bit1 voice filter, bit2 quiet.
    func haloMicrophonePayload(_ enabled: Bool) -> Data {
        let lc3 = haloMicrophoneCodec == .lc3
        var payload = Data([enabled ? 1 : 0, UInt8((lc3 ? 16000 : haloMicrophoneRate) / 1000)])
        let flags: UInt8 = (haloMicrophoneEchoCancelling ? 0b011 : 0) | (haloMicrophoneQuiet ? 0b100 : 0)
        if lc3 || flags != 0 { payload += [haloMicrophoneCodec.rawValue, flags] }
        return payload
    }

    /// Sends raw bytes to Halo's speaker characteristic. Nothing plays unless the
    /// glasses' speaker stream is running. No-op on Frame. Throws `busy` while
    /// `speaker` is armed: raw bytes in the paced LC3 stream would garble it.
    @available(*, deprecated, message: "Use speaker.play(_:), which encodes and paces the sound.")
    public func sendSpeakerAudio(_ pcm: Data) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { return }
        guard !speaker.isArmed else { throw BrilliantError.busy }
        var rest = pcm[...]
        while !rest.isEmpty {
            try await transport.writeSpeaker(Data(rest.prefix(transport.maxWriteLength)))
            rest = rest.dropFirst(transport.maxWriteLength)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// The linked glasses have a speaker (Halo).
    public var hasSpeaker: Bool { isHalo }

    // MARK: - Power

    /// The microphone the glasses start on waking: what `GeminiSession` asks for on
    /// these glasses, so its later "on" keeps the running stream.
    private var wakeMicrophone: [UInt8] {
        capabilities.contains(.echoCancelling) ? [16, HaloMicrophoneCodec.lc3.rawValue, 0b11] : [16, 0, 0]
    }

    private var canStandby: Bool { isHalo && capabilities.contains(.standby) }

    /// Tells the glasses when to sleep by themselves. Off (idle 0) while `keepsAwake`
    /// or without a policy.
    private func sendPolicy() {
        guard connectionState == .ready, canStandby else { return }
        let policy = standbyPolicy ?? HaloStandbyPolicy(soundWake: false, listenOnWake: false)
        let idle = keepsAwake || standbyPolicy == nil ? 0 : UInt8(min(255, max(5, policy.idleAfter.components.seconds)))
        guard idle > 0 || policyOnGlasses else { return }   // off already
        policyOnGlasses = idle > 0
        policyListensOnWake = policy.listenOnWake
        let flags: UInt8 = (policy.soundWake ? 1 : 0) | (policy.listenOnWake ? 2 : 0)
        Task { try? await send(.standby, Data([flags] + wakeMicrophone + [idle])) }
    }

    private func schedulePan() {
        panTask?.cancel()
        guard displayPan != nil else { panTask = nil; return }
        let delay = panDebounce
        panTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.sendPan()
        }
    }

    private func sendPan() async {
        guard connectionState == .ready, isHalo, capabilities.contains(.displayPan), let pan = displayPan else { return }
        do {
            try await send(.displayPan, pan.payload)
        } catch {
            logEvent("Could not move the picture: \(error.localizedDescription)")
        }
    }

    /// Puts the glasses to sleep now: display, microphone and speaker off. A press,
    /// a voice (with `soundWake`) or any message from the phone wakes them.
    public func enterStandby(soundWake: Bool = true, listenOnWake: Bool = true) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard canStandby else { throw BrilliantError.notSupported }
        guard !keepsAwake, photoWaiter == nil else { throw BrilliantError.busy }
        if powerState == .standby { return }
        let flags: UInt8 = 0b100 | (soundWake ? 1 : 0) | (listenOnWake ? 2 : 0)
        requestedListenOnWake = listenOnWake
        // Before the write: the 0x10 can arrive while it is still being acknowledged.
        if powerState == .awake { powerState = .enteringStandby }
        do {
            try await send(.standby, Data([flags] + wakeMicrophone + [0]))
        } catch {
            if powerState == .enteringStandby { powerState = .awake }
            throw error
        }
        let deadline = ContinuousClock.now + standbyTimeout
        while powerState == .enteringStandby, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard powerState == .enteringStandby else { return }
        powerState = .awake
        logEvent("The glasses did not go to standby")
        throw BrilliantError.timeout
    }

    /// The glasses said they sleep (0x10), or a heartbeat showed it when the 0x10 was lost.
    private func enteredStandby(charging: UInt8?) {
        // The Lua keeps the idle policy's listen-on-wake apart from an asked-for standby's.
        listensOnWake = powerState == .enteringStandby ? requestedListenOnWake : policyListensOnWake
        powerState = .standby
        lensBlankedByStandby = true
        if let charging, capabilities.contains(.chargingReport) { isCharging = charging == 1 }
        forgetMicrophoneStream()   // the glasses stopped their microphone
        micStartedByGlasses = false
        if speaker.isArmed { speaker.linkDropped() }   // and their speaker
        logEvent("Glasses in standby")
    }

    /// The sound a microphone the glasses started on waking has sent so far, as
    /// 16 kHz PCM, at most 5 seconds. Emptied by reading.
    public func takeWakeAudio() -> Data {
        defer { wakeAudio = Data() }
        return wakeAudio
    }

    /// A write to sleeping glasses first wakes them, and waits for them to say so:
    /// the waking write itself can be lost.
    private func wakeForWrite() async {
        if powerState == .standby {
            powerState = .waking
            logEvent("Waking the glasses")
            try? await ble.sendMessage(KitCommand.wake.rawValue, Data())
            // A wake that was lost is never acknowledged: do not hold later calls up for it.
            try? await ble.waitForAcks(timeout: wakeTimeout)
        }
        let deadline = ContinuousClock.now + wakeTimeout
        while powerState == .waking, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if powerState == .waking { powerState = .awake }
    }

    private func keepalive(_ code: UInt8) {
        lastKeepalive = Date()
        guard let source = HaloWakeSource(rawValue: code), source != .heartbeat else {
            if powerState == .awake || powerState == .enteringStandby { enteredStandby(charging: nil) }   // a 0x10 went missing
            return
        }
        powerState = .awake
        micDecoder.reset()
        logEvent("Glasses woke: \(source)")
        if (source == .sound || source == .button) && listensOnWake && !microphoneAsked {
            micStartedByGlasses = true
            wakeAudio = Data()
            wakeGeneration += 1
            let generation = wakeGeneration
            Task {
                try? await Task.sleep(for: wakeMicrophoneLimit)
                guard wakeGeneration == generation else { return }
                wakeAudio = Data()
                guard micStartedByGlasses else { return }
                // The glasses stop it themselves too; this covers a lost message.
                micStartedByGlasses = false
                try? await setMicrophoneEnabled(false)
            }
        }
        // The lens went dark for standby: show what was there.
        if lensBlankedByStandby, let rows = lastRows {
            lensBlankedByStandby = false
            lensScreen &+= 1
            Task { try? await sendLens(rows) }
        }
        onWake?(source)
    }

    private func heardFromMicrophone(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        if micStartedByGlasses {
            wakeAudio.append(pcm)
            if wakeAudio.count > wakeAudioLimit { wakeAudio = Data(wakeAudio.suffix(wakeAudioLimit)) }
        } else {
            onAudioData?(pcm)
        }
    }

    // MARK: - Camera

    /// Takes one photo and returns the JPEG. Throws if it does not arrive whole.
    ///
    /// The photo also goes to `onPhotoData`. To ask for a photo without waiting
    /// for it, use `capturePhoto(quality:resolution:)`. Throws `notReady` unless
    /// the state is `.ready`, `busy` while another photo is on its way, and
    /// `photoFailed` when it fails or takes more than 12 seconds.
    /// - Parameter waitForSpeechGap: first wait, at most 2.5 s, for the glasses'
    ///   speaker to pause between words, as for a photo the model asked for.
    ///   A photo the user asked for (a double press) should not wait.
    public func takePhoto(waitForSpeechGap: Bool = false) async throws -> Data {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard photoWaiter == nil else { throw BrilliantError.busy }
        if waitForSpeechGap {
            await speaker.waitForSpeechGap()
            guard connectionState == .ready else { throw BrilliantError.notReady }
            guard photoWaiter == nil else { throw BrilliantError.busy }
        }
        // The glasses' own photo tone cannot play while their speaker stream is open.
        // Not while a reply is queued: the cue would play after it, long after the photo.
        if speaker.isArmed, !speaker.isSpeaking { speaker.playCue(.photo) }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            photoWaiter = (id, continuation)
            Task {
                do { try await capturePhoto() } catch { finishPhoto(.failure(error), id: id) }
                try? await Task.sleep(for: photoTimeout)
                finishPhoto(.failure(BrilliantError.photoFailed("it took too long")), id: id)
            }
        }
    }

    private func finishPhoto(_ result: Result<Data, Error>, id: UUID? = nil) {
        guard let waiter = photoWaiter, id == nil || id == waiter.id else { return }
        photoWaiter = nil
        waiter.continuation.resume(with: result)
    }

    /// Asks for a photo, delivered to `onPhotoData`. Halo takes 640 x 480 only.
    ///
    /// Returns once the request is sent, not when the photo arrives. To get the
    /// JPEG back from the call, use `takePhoto(waitForSpeechGap:)`.
    /// Throws `notReady` unless the state is `.ready`.
    /// - Parameter quality: the firmware's JPEG quality level. Nil uses 2 on Halo, 3 on Frame.
    /// - Parameter resolution: Frame only. Halo ignores it.
    public func capturePhoto(quality: UInt8? = nil, resolution: Int = 720) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        photo.start()
        let settings = TxCaptureSettings(resolution: isHalo ? 640 : resolution, qualityIndex: Int(quality ?? (isHalo ? 2 : 3)))
        try await send(.capture, settings.pack())
        logEvent("Taking a photo")
    }

    // MARK: - Lens

    /// Shows a short text. On Halo it is centred and cut to one screen.
    public func displayText(_ text: String) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        if isHalo { try await show(LensLayout.message(text)) } else { try await sendFrameText(text) }
        logEvent("Displayed \(text.count) characters")
    }

    /// Replaces everything on Halo's lens. An empty list turns the lens off.
    public func show(_ rows: [LensRow]) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        let payload = LensLayout.payload(rows)
        lastRows = rows.isEmpty ? nil : payload
        lensBlankedByStandby = false
        lensRetries = 0
        lensRetryTask?.cancel()
        lensRetryTask = nil
        lensScreen &+= 1
        try await sendLens(payload)
    }

    /// While the speaker plays, a screen waits for a gap in the sound; a newer
    /// screen asked for meanwhile replaces it, so only the latest is drawn.
    /// Without sound every screen goes out in turn, as before.
    private func sendLens(_ payload: Data) async throws {
        let screen = lensScreen
        try await send(.lensRows, payload, isCurrent: { [weak self] in self?.lensScreen == screen })
    }

    /// The lens did not wake for the last screen: send it again, up to 3 times.
    private func retryLens() {
        guard let rows = lastRows, lensRetries < 3, lensRetryTask == nil else { return }
        lensRetries += 1
        logEvent("The lens did not wake; showing the screen again (\(lensRetries))")
        lensRetryTask = Task {
            try? await Task.sleep(for: lensRetryDelay)
            guard !Task.isCancelled else { return }
            lensRetryTask = nil
            guard connectionState == .ready, lastRows == rows else { return }
            try? await sendLens(rows)
        }
    }

    /// Blanks the display. On Halo this turns the lens off.
    /// Throws `notReady` unless the state is `.ready`.
    public func clearDisplay() async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        if isHalo { try await show([]) } else { try await sendFrameText(" ") }
    }

    private func sendFrameText(_ text: String) async throws {
        try await send(.textDisplay, TxPlainText(text: text).pack())
    }

    /// Draws a 1-bit bitmap, lit pixels white, at 1-based `x`, `y`. On Frame the
    /// app's own Frame program must handle it (code 0x20).
    public func displayBitmap(_ bitmap: FrameBitmap, x: Int = 16, y: Int = 16) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        if isHalo {
            let rowBytes = (bitmap.width + 7) / 8
            var pixels = Data(capacity: bitmap.width * bitmap.height)
            let packed = [UInt8](bitmap.packed)
            for row in 0 ..< bitmap.height {
                for column in 0 ..< bitmap.width {
                    let at = row * rowBytes + column / 8
                    pixels.append(at < packed.count && packed[at] & UInt8(0x80 >> (column % 8)) != 0 ? 1 : 0)
                }
            }
            let sprite = TxSprite(width: bitmap.width, height: bitmap.height, numColors: 2,
                                  paletteData: Data([0, 0, 0, 255, 255, 255]), pixelData: pixels)
            try await draw([.sprite(sprite, at: LensPoint(x: max(1, x), y: max(1, y)))])
            return
        }
        var payload = Data()
        for value in [max(1, x), max(1, y), bitmap.width] {
            payload.append(UInt8((value >> 8) & 0xFF))
            payload.append(UInt8(value & 0xFF))
        }
        try await send(.hudBitmap, payload + bitmap.packed)
    }

    // MARK: - Drawing

    /// The most one DRAW message carries: data.lua's length is 16 bits.
    static let drawMessageLimit = 65_535

    /// Draws on Halo's lens with `frame.display`, in order: shapes, text in the
    /// built-in fonts, sprites, palette colours and brightness. The drawings stay
    /// until `.clear`, `show(_:)` or `clearDisplay()`; text rows shown after them
    /// start from a clear lens. Long lists go in several messages.
    ///
    /// Throws `notReady` unless `.ready`, `notSupported` on Frame, and
    /// `payloadTooLarge` for one drawing over 64 KB (a sprite: send it compressed
    /// or in a `TxImageSpriteBlock`'s strips). A drawing the glasses cannot do is
    /// reported through `onEvent`.
    public func draw(_ drawings: [LensDrawing]) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        let packed = drawings.map { $0.pack() }
        guard packed.allSatisfy({ $0.count <= Self.drawMessageLimit }) else { throw BrilliantError.payloadTooLarge }
        if drawings.contains(where: { if case .brightness = $0 { false } else if case .paletteColor = $0 { false } else { true } }) {
            // The lens now shows the app's drawing: an older screen still waiting is dropped,
            // and a lens retry does not bring old rows back.
            lensScreen &+= 1
            lastRows = nil
            lensRetryTask?.cancel()
            lensRetryTask = nil
        }
        var batch = Data()
        for bytes in packed {
            if batch.count + bytes.count > Self.drawMessageLimit {
                try await send(.draw, batch)
                batch = Data()
            }
            batch.append(bytes)
        }
        if !batch.isEmpty { try await send(.draw, batch) }
    }

    /// A sprite on Halo's lens at 1-based `at`, over what is there (index 0 is see-through).
    public func showSprite(_ sprite: TxSprite, at point: LensPoint = LensPoint(x: 1, y: 1), paletteOffset: Int = 0) async throws {
        try await draw([.sprite(sprite, at: point, paletteOffset: paletteOffset)])
    }

    /// One page of `TxTextPage` on a clear lens. Rasterizes it first if needed.
    public func showTextPage(_ page: PageData) async throws {
        page.rasterize()
        let lines = zip(page.lineOffsets, page.rasterizedSprites).map { offset, sprite in
            LensDrawing.sprite(sprite, at: LensPoint(x: offset.x + 1, y: offset.y + 1))
        }
        try await draw([.clear] + lines)
    }

    /// Sets the lens brightness, 0 to 100. Halo only.
    public func setBrightness(_ percent: Int) async throws {
        try await draw([.brightness(percent)])
    }

    /// The lens brightness the glasses report, 0 to 100. Halo only; `timeout` after 3 seconds.
    public func brightness() async throws -> Int {
        let reply = try await request(.draw, Data([10]), reply: .displayState)
        return Int(reply.dropFirst().first ?? 0)
    }

    // MARK: - Motion (Halo)

    /// Starts IMU readings to `onIMU`, one every `interval` seconds (0.05 to 2.55;
    /// the program's loop gives about 25 a second at most), averaged over the last
    /// `smoothing` readings. They start again by themselves after a reconnect,
    /// until `stopIMU()`. Throws `notReady` unless `.ready`, `notSupported` on Frame.
    public func startIMU(interval: Double = 0.1, smoothing: Int = 1) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        imuInterval = interval
        imuReader = RxIMU(smoothingSamples: smoothing)
        try await send(.sensors, Data([Self.imuUnits(interval)]))
    }

    /// Stops the IMU readings.
    public func stopIMU() async throws {
        imuInterval = nil
        imuReader = nil
        guard connectionState == .ready, isHalo else { return }
        try await send(.sensors, Data([0]))
    }

    static func imuUnits(_ interval: Double) -> UInt8 {
        UInt8(max(5, min(255, (interval * 100).rounded())))
    }

    // MARK: - Camera controls

    /// Sets one of Halo's picture controls (`frame.camera.mpix`); the next photos use it.
    /// Throws `notSupported` on Frame or firmware without them (`HaloCapabilities.pictureControls`).
    public func setCameraControl(_ control: CameraControl, _ value: Int32) async throws {
        try requireCapability(.pictureControls)
        var payload = Data([1, control.rawValue])
        withUnsafeBytes(of: value.bigEndian) { payload.append(contentsOf: $0) }
        try await send(.cameraControl, payload)
    }

    /// Colour statistics of the last frame Halo's camera took.
    public func cameraStats() async throws -> CameraStats {
        try requireCapability(.pictureControls)
        let reply = try await request(.cameraControl, Data([2]), reply: .cameraStats)
        guard let stats = CameraStats.parse(reply) else { throw BrilliantError.invalidData }
        return stats
    }

    /// Fixed shutter, gain and white balance (`TxManualExpSettings`). Needs
    /// `HaloCapabilities.exposureControl`, which Halo's firmware does not have yet.
    public func setManualExposure(_ settings: TxManualExpSettings) async throws {
        try requireCapability(.exposureControl)
        try await send(.manualExposure, settings.pack())
    }

    /// Settings for `autoExposureStep()` (`TxAutoExpSettings`). Needs `HaloCapabilities.exposureControl`.
    public func setAutoExposure(_ settings: TxAutoExpSettings) async throws {
        try requireCapability(.exposureControl)
        try await send(.autoExposure, settings.pack())
    }

    /// Runs one step of the firmware's auto exposure and returns what it did.
    /// Run it about every 100 ms while the camera should adapt. Needs `HaloCapabilities.exposureControl`.
    public func autoExposureStep() async throws -> AutoExpResult {
        try requireCapability(.exposureControl)
        let reply = try await request(.autoExposureStep, Data(), reply: .autoExposureResult)
        guard let result = AutoExpResult.parse(reply) else { throw BrilliantError.invalidData }
        return result
    }

    /// The camera's spot and matrix colour averages. Needs `HaloCapabilities.exposureControl`.
    public func metering() async throws -> MeteringData {
        try requireCapability(.exposureControl)
        let reply = try await request(.metering, Data(), reply: .metering)
        guard let data = MeteringData.parse(reply) else { throw BrilliantError.invalidData }
        return data
    }

    // MARK: - iPhone notifications (Halo)

    /// Starts or stops forwarding the paired iPhone's notifications to `onNotification`.
    /// The first time, iOS asks the user to allow the glasses to see notifications.
    /// Notifications the phone already holds arrive first, with `wasThereBefore`.
    /// Throws `notReady` unless `.ready`, `notSupported` on Frame.
    public func setNotifications(_ on: Bool) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        notificationsEnabled = on
        try await send(.notifications, Data([on ? 1 : 0]))
    }

    /// A notification's text, read from the phone. Throws `luaError` with the phone's
    /// reason (for example "invalid_parameter" for a notification it no longer has).
    public func notificationText(_ uid: UInt32) async throws -> NotificationText {
        notificationTextParts = [:]
        let reply = try await request(.notifications, Data([2]) + Self.bigEndian(uid), reply: .notification)
        var fields: [UInt8: Data] = [:]
        var rest = reply.dropFirst(5)   // code and uid
        while rest.count >= 3 {
            let id = rest[rest.startIndex]
            let length = Int(rest[rest.startIndex + 1]) << 8 | Int(rest[rest.startIndex + 2])
            fields[id] = Data(rest.dropFirst(3).prefix(length))
            rest = rest.dropFirst(3 + length)
        }
        return NotificationText(uid: uid, fields: fields)
    }

    /// Performs one of a notification's actions on the phone, such as Decline.
    public func perform(_ action: NotificationAction, on uid: UInt32) async throws {
        _ = try await request(.notifications, Data([3]) + Self.bigEndian(uid) + Data([action.rawValue]),
                              reply: .notification)
    }

    /// The name the phone shows for an app (`appIdentifier` from `notificationText`), or nil.
    public func appName(for appIdentifier: String) async throws -> String? {
        let reply = try await request(.notifications, Data([4]) + Data(appIdentifier.utf8), reply: .notification)
        return reply.isEmpty ? nil : String(decoding: reply, as: UTF8.self)
    }

    private func receivedNotificationReport(_ payload: Data) {
        guard let kind = payload.first else { return }
        let body = Data(payload.dropFirst())
        let code = KitReport.notification.rawValue
        func failed(_ error: String) -> Bool {
            guard !error.isEmpty else { return false }
            finishReply(code, .failure(BrilliantError.luaError(error)))
            return true
        }
        func string(_ data: inout Data) -> String {
            guard let length = data.first else { return "" }
            let text = String(decoding: data.dropFirst().prefix(Int(length)), as: UTF8.self)
            data = Data(data.dropFirst(1 + Int(length)))
            return text
        }
        switch kind {
        case 0:
            onNotificationsAvailable?(body.first == 1)
        case 1:
            if let notification = GlassesNotification.parse(body) { onNotification?(notification) }
        case 2:
            // [uid u32][field][piece]; field 255 ends the text, holding the phone's error if any.
            guard body.count >= 5 else { return }
            let field = body[body.startIndex + 4], piece = Data(body.dropFirst(5))
            if field != 255 {
                notificationTextParts[field, default: Data()] += piece
                return
            }
            if failed(String(decoding: piece, as: UTF8.self)) { return }
            var packed = Data([code]) + body.prefix(4)
            for (id, text) in notificationTextParts.sorted(by: { $0.key < $1.key }) {
                packed += Data([id, UInt8(text.count >> 8), UInt8(text.count & 0xFF)]) + text
            }
            notificationTextParts = [:]
            finishReply(code, .success(packed))
        case 3:
            var rest = body
            let error = string(&rest)
            _ = string(&rest)   // the app identifier asked about
            if !failed(error) { finishReply(code, .success(Data(string(&rest).utf8))) }
        case 4:
            var rest = Data(body.dropFirst(5))
            if !failed(string(&rest)) { finishReply(code, .success(Data())) }
        default:
            break
        }
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    // MARK: - Sound effects and the system (Halo)

    /// Plays one of the firmware's sound effects. A speaker stream pauses for it and
    /// starts again after. `seed` varies the sound; the same seed plays the same sound.
    /// A preset the firmware does not know shows as a glasses notice in `onEvent`.
    public func playSound(_ effect: SoundEffect, volume: Int = 20, duration: Duration = .seconds(1),
                          seed: UInt32 = 0) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        let millis = max(1, min(10_000, Int(duration.components.seconds * 1000
            + duration.components.attoseconds / 1_000_000_000_000_000)))
        var payload = Data([UInt8(max(0, min(100, volume))), UInt8(millis >> 8), UInt8(millis & 0xFF)])
        payload += Self.bigEndian(seed) + Data(effect.rawValue.utf8)
        try await send(.soundEffect, payload)
    }

    /// Sets the glasses' clock (`frame.time.utc`) and time zone (`frame.time.zone`).
    /// Done on each connect while `setsClockOnConnect` is on.
    public func setClock(to date: Date = Date(), timeZone: TimeZone = .current) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        try await send(.system, clockPayload(date, timeZone))
    }

    /// Battery voltage and memory, read now.
    public func systemInfo() async throws -> GlassesSystemInfo {
        let reply = try await request(.system, Data([2]), reply: .systemInfo)
        guard let info = GlassesSystemInfo.parse(reply.dropFirst()) else { throw BrilliantError.invalidData }
        return info
    }

    private func requireCapability(_ capability: HaloCapabilities) throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo, capabilities.contains(capability) else { throw BrilliantError.notSupported }
    }

    /// Sends a command and waits for the reply message (code first); `timeout` after 3 seconds.
    private func request(_ command: KitCommand, _ payload: Data, reply: KitReport) async throws -> Data {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard isHalo else { throw BrilliantError.notSupported }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            replyWaiters[reply.rawValue, default: []].append((id, continuation))
            Task {
                do { try await send(command, payload) } catch { finishReply(reply.rawValue, .failure(error), id: id) }
                try? await Task.sleep(for: .seconds(3))
                finishReply(reply.rawValue, .failure(BrilliantError.timeout), id: id)
            }
        }
    }

    /// Answers one waiter (`id`) for `code`, or all of them.
    private func finishReply(_ code: UInt8, _ result: Result<Data, Error>, id: UUID? = nil) {
        let waiting = replyWaiters[code] ?? []
        let finished = waiting.filter { id == nil || $0.id == id }
        replyWaiters[code] = waiting.filter { !(id == nil || $0.id == id) }
        for waiter in finished { waiter.continuation.resume(with: result) }
    }

    // MARK: - Messages

    /// Sends one kit message with `BrilliantBle.sendMessage`, in turn with the others.
    /// - Parameter isCurrent: checked just before the write; false skips it.
    private func send(
        _ command: KitCommand, _ payload: Data, isCurrent: (@MainActor () -> Bool)? = nil
    ) async throws {
        if isHalo, powerState == .standby || powerState == .waking { await wakeForWrite() }
        let kind: HaloSpeaker.WriteClass = switch command {
        case .lensRows: .lens
        case .capture: .photo
        default: .control
        }
        let yielding = isHalo ? kind : nil
        let previous = lastWrite
        let speaker = self.speaker
        let ble = self.ble
        // One message at a time, in the order asked for. With `yielding`, the
        // message first lets a sound write go out (see `HaloSpeaker.yieldSlot`);
        // that wait happens in its turn, so messages still go out in order.
        let task = Task {
            _ = await previous?.result
            // Only a message that waited for sound can have been replaced meanwhile.
            if let yielding, await speaker.yieldSlot(for: yielding), let isCurrent, !isCurrent() { return }
            try await ble.sendMessage(command.rawValue, payload)
        }
        lastWrite = task
        try await task.value
    }

    /// A printed line from the glasses. Replies to `ask` are taken by `BrilliantBle`.
    private func printed(_ data: String) {
        let text = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "0", text != "1" else { return }
        lastLuaText = text
        logEvent("Glasses: \(text)")
    }

    private func receivedMessage(_ message: Data) {
        guard let code = message.first else { return }
        let payload = Data(message.dropFirst())

        switch KitReport(rawValue: code) {
        case .ack:
            break   // data.lua's acknowledgements, counted by BrilliantBle

        case .ready:
            // [protocol][capabilities][version]. A program older than this kit's is replaced.
            if let version = payload.first, version >= kitProtocolVersion, payload.count >= 2 {
                capabilities = HaloCapabilities(rawValue: payload[payload.startIndex + 1])
                firmwareVersion = String(data: payload.dropFirst(2), encoding: .utf8)
                programIsStale = false
            } else {
                capabilities = []
                firmwareVersion = nil
                programIsStale = true
            }
            forgetMicrophoneStream()   // a program that just started has its microphone off
            speaker.linkDropped()      // and no speaker stream
            logEvent("Halo firmware \(firmwareVersion ?? "unknown")")
            if let firmwareAdvice { logEvent(firmwareAdvice) }
            finishReady(.success(()))

        case .battery:
            // [level][charging]; level 0 is unknown, so the last one stays.
            if let level = payload.first, level > 0 { batteryLevel = Int(level) }
            // Firmware that cannot tell sends 0, which is not "not charging".
            if payload.count >= 2, capabilities.contains(.chargingReport) {
                isCharging = payload[payload.startIndex + 1] == 1
            }
            batteryUpdatedAt = Date()
            onBatteryChanged?(batteryLevel, isCharging)

        case .micStarted:
            micStreamIsLC3 = payload.first == HaloMicrophoneCodec.lc3.rawValue
            micDecoder.reset()

        case .micData:
            if isHalo, micStreamIsLC3 {
                heardFromMicrophone(micDecoder.decode(frames: payload))
            } else {
                heardFromMicrophone(payload)
            }

        case .micGap:
            if micStreamIsLC3 { heardFromMicrophone(micDecoder.conceal(frames: Int(payload.first ?? 0))) }

        case .micEnd:
            heardFromMicrophone(payload)
            micDecoder.reset()
            micStartedByGlasses = false   // the glasses stopped it

        case .standbyEntered:
            enteredStandby(charging: payload.first)

        case .keepalive:
            keepalive(payload.first ?? 4)

        case .speakerStats:
            speaker.received(stats: payload)

        case .photoData:
            photo.append(payload)

        case .photoEnd:
            photo.append(payload)   // the SDK allows a last piece here
            let result = photo.finish()
            if case .success(let jpeg) = result {
                logEvent("Photo received (\(jpeg.count) bytes)")
                onPhotoData?(jpeg)
            }
            finishPhoto(result.mapError { $0 })

        case .click:
            if let click = payload.first.flatMap(ClickType.init) { clicked(click) }

        case .tap:
            // Halo: [1 single, 2 double, 3 triple]. Frame's SDK tap.lua sends no kind: one tap.
            tapped(Int(payload.first ?? 1))

        case .displayState, .cameraStats, .autoExposureResult, .metering, .systemInfo:
            finishReply(code, .success(message))

        case .notification:
            receivedNotificationReport(payload)

        case .imu:
            if readyWaiter != nil, let version = payload.first, (1...2).contains(version) {
                // READY from a kit program before 0.11 (protocol 1 or 2) used this code: replace it.
                capabilities = []
                programIsStale = true
                logEvent("The glasses run an older kit program")
                finishReady(.success(()))
            } else if let reading = imuReader?.process(message) {
                onIMU?(reading)
            }

        case .notice:
            noticed(code: payload.first ?? 0, text: String(decoding: payload.dropFirst(), as: UTF8.self))

        case nil:
            logEvent("Unknown message 0x\(String(code, radix: 16)) (\(message.count) bytes)")
        }
    }

    private func clicked(_ click: ClickType) {
        logEvent("Glasses: \(click) press")
        // Otherwise the lens says the phone is not answering.
        if isHalo { Task { try? await send(.buttonSeen, Data()) } }
        switch click {
        case .single: onButtonSingle?()
        case .double: onButtonDouble?()
        case .long: onButtonLong?()
        }
    }

    private func tapped(_ taps: Int) {
        logEvent("Glasses: \(taps) tap\(taps == 1 ? "" : "s")")
        switch taps {
        case 1: onTap?()
        case 2: onDoubleTap?()
        case 3: onTripleTap?()
        default: break
        }
    }

    /// The glasses' microphone stream ended without MIC_END: the next "on" starts afresh.
    private func forgetMicrophoneStream() {
        microphoneAsked = false
        micDecoder.reset()
    }

    private func noticed(code: UInt8, text: String) {
        logEvent("Glasses notice \(code): \(text)")
        switch code {
        case 1:
            finishPhoto(.failure(BrilliantError.photoFailed(text)))
        case 2:
            forgetMicrophoneStream()
            onMicrophoneLost?(text)
        case 3:
            // The program ended by itself. Start it again, but not for ever.
            lastLuaText = text
            speaker.linkDropped()   // its speaker stream went with it
            finishReady(.failure(BrilliantError.programDidNotStart(text)))
            finishPhoto(.failure(BrilliantError.notReady))
            guard connectionState == .ready else { return }
            connectionState = .connected
            problem = "The program on the glasses stopped."
            restarts += 1
            if restarts <= 3 { launch() }
        case 4:
            speaker.failed(text)
        case 5:
            retryLens()
        case 6:
            break   // a drawing failed; logged above
        case 7:
            // A camera control the glasses could not do.
            for code in [KitReport.cameraStats, .autoExposureResult, .metering] {
                finishReply(code.rawValue, .failure(BrilliantError.notSupported))
            }
        case 8:
            // A notifications request the glasses refused: off, busy, or no iPhone.
            finishReply(KitReport.notification.rawValue, .failure(BrilliantError.luaError(text)))
        case 9:
            break   // a sound effect that did not play; logged above
        case 10:
            finishReply(KitReport.systemInfo.rawValue, .failure(BrilliantError.luaError(text)))
        default: break
        }
    }

    private func logEvent(_ message: String) {
        #if DEBUG
        print("[BrilliantManager] \(message)")
        #endif
        onEvent?(message)
    }
}

// MARK: - Supporting Types

/// Errors from `BrilliantManager` and `HaloSpeaker`. `errorDescription` is
/// written for the user.
public enum BrilliantError: Error, LocalizedError {
    /// No link to the glasses, or it dropped during the call.
    case notConnected
    /// Linked, but the glasses program is not running (state is not `.ready`).
    case notReady
    /// These glasses cannot do that, for example a lens call on Frame.
    case notSupported
    /// Something else is under way: a photo, a conversation keeping the glasses
    /// awake, or a speaker stream. Try again later.
    case busy
    /// The glasses program could not be found or uploaded.
    case invalidData
    /// The message is too big for one write or for the protocol (64 KB).
    case payloadTooLarge
    /// The glasses did not answer in time.
    case timeout
    /// Bluetooth is off or not allowed. The kit does not throw this today;
    /// Bluetooth trouble shows in `BrilliantManager.problem`.
    case bluetoothUnavailable
    /// The glasses did not answer at their command line, probably because
    /// another app's startup program holds them. See `removeStartupProgram()`.
    case commandLineBusy
    /// The glasses program did not report ready. Holds the glasses' last
    /// printed line, if any.
    case programDidNotStart(String?)
    /// The photo did not arrive whole. Holds the reason.
    case photoFailed(String)
    /// The glasses' Bluetooth queue was full (ATT error 0x11) and stayed full.
    case glassesQueueFull
    /// The glasses could not start their speaker.
    case speakerFailed(String)
    /// The glasses program could not take a message (data.lua answered with a
    /// failure). Holds what the glasses printed last, if anything.
    case messageFailed(String?)
    /// A Lua command failed on the glasses. Holds the error they printed.
    case luaError(String)

    /// A sentence for the user.
    public var errorDescription: String? {
        switch self {
        case .notConnected: return "The glasses are not connected."
        case .notReady: return "The glasses are not ready."
        case .notSupported: return "These glasses can't do that."
        case .busy: return "The glasses are busy."
        case .invalidData: return "The glasses program could not be loaded."
        case .payloadTooLarge: return "That is too much to send to the glasses at once."
        case .timeout: return "The glasses did not answer in time."
        case .bluetoothUnavailable: return "Bluetooth is unavailable."
        case .commandLineBusy: return "The glasses did not answer. Another app's program may be running on them."
        case .programDidNotStart(let reason):
            return "The glasses program did not start." + (reason.map { " (\($0))" } ?? "")
        case .photoFailed(let reason): return "The photo failed: \(reason)."
        case .glassesQueueFull: return "The glasses are catching up."
        case .speakerFailed(let reason): return "The glasses' speaker did not start: \(reason)."
        case .messageFailed(let reason):
            return "The glasses program could not take a message." + (reason.map { " (\($0))" } ?? "")
        case .luaError(let reason): return "The glasses reported an error: \(reason)."
        }
    }
}
