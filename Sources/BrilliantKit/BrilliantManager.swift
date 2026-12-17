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

/// BLE message-type bytes. These are the *second* byte of an inbound/outbound
/// raw-data frame (`0x01` prefix + type + payload). RX values arrive from the
/// device; TX values are sent to it.
///
/// `buttonEvent` (0x09) is a BrilliantKit convention, not an SDK firmware value:
/// `halo_app.lua` sends `string.char(0x09, code)` from its button and tap
/// handlers. The firmware adds the `0x01` prefix itself.
///
/// Low-level wire protocol. Apps do not need it: `BrilliantManager` sends and
/// reads these for you. It may become internal before 1.0.
public enum BrilliantMessageType: UInt8, Sendable {
    case rawDataPrefix = 0x01
    case breakSignal = 0x03
    case resetSignal = 0x04
    case audioDataNonFinal = 0x05
    case audioDataFinal = 0x06
    case photoData = 0x07
    case photoEnd = 0x08
    case buttonEvent = 0x09       // BrilliantKit convention (see above)
    case hudBitmap = 0x20         // 1-bit HUD bitmap blit (BrilliantKit)
    case appReady = 0x0a          // halo_app.lua started: [protocol][capabilities][firmware version]
    case textDisplay = 0x0b
    case batteryStatus = 0x0c
    case cameraCapture = 0x0d
    case notice = 0x0e            // halo_app.lua reports a fault: [code][text]
    case speakerStats = 0x0f      // Halo only: 5 x UInt32 big-endian, the answer to a flush or stats request
    case standbyEntered = 0x10    // Halo only: [charging 0/1], the glasses went to standby
    case audioLC3 = 0x11          // Halo only: [sequence][LC3 frames, 40 bytes each]
    case lensRows = 0x21          // Halo only: a whole screen of text
    case buttonSeen = 0x22        // Halo only: the phone is handling the press
    case displayPan = 0x23        // Halo only: [x + 50][y + 50], where the picture sits in view
    case microphoneControl = 0x30
    case speakerControl = 0x31    // Halo only: [op][volume][gain][budget]; op 0 stop, 1 start, 2 flush, 3 stats
    /// Halo only: `[flags][rate/1000][codec][mic flags][idle s]`. Flags: bit0 sound wake,
    /// bit1 listen on wake, bit2 now (else the idle policy; idle 0 is off).
    case standby = 0x32
    case wake = 0x33              // Halo only: empty; any write wakes standby
    case resetPartial = 0x7e      // Halo only: [type], drop a half-built message of that type
    /// Not a message: Halo continuation packets are `[0x01][0x7F][type][more payload]`.
    case continuation = 0x7f
    case keepalive = 0xfe         // Halo only: [HaloWakeSource]; 0 is the standby heartbeat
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
}

/// How Halo's microphone sound travels over Bluetooth.
public enum HaloMicrophoneCodec: UInt8, Sendable {
    /// 16-bit PCM at `haloMicrophoneRate`.
    case pcm = 0
    /// LC3 at 16 kHz, 32 kbps: an eighth of the PCM bytes. Decoded on the phone,
    /// so `onAudioData` still gets 16 kHz PCM.
    case lc3 = 1
}

/// Button/tap sub-codes carried in a `buttonEvent` frame's payload byte.
/// The manager turns these into `onButtonSingle`, `onButtonDouble`,
/// `onButtonLong` and `onTap`.
public enum BrilliantButtonEvent: UInt8, Sendable {
    /// One press of the button. Halo only.
    case singleClick = 0x01
    /// Two quick presses. Halo only.
    case doubleClick = 0x02
    /// A long press. Halo only. Holding for 2 seconds turns the glasses off.
    case longClick = 0x03
    /// A tap on the frame, from the motion sensor. Frame and Halo.
    case tap = 0x04
    /// Two taps. Halo only. Not passed to any callback yet.
    case doubleTap = 0x05
    /// Three taps. Halo only. Not passed to any callback yet.
    case tripleTap = 0x06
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
    /// The glasses ran an older program than this kit's (READY with protocol 1).
    /// It is uploaded again once per launch.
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
    /// A tap on the frame (Frame and Halo).
    public var onTap: (() -> Void)?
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
    private var replies: [Bool] = []
    private var replyWaiter: (id: UUID, continuation: CheckedContinuation<Bool, Error>)?
    private var readyWaiter: (id: UUID, continuation: CheckedContinuation<Void, Error>)?
    private var photoWaiter: (id: UUID, continuation: CheckedContinuation<Data, Error>)?
    private var photo = PhotoAssembler()
    private var micDecoder = LC3MicDecoder()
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
    var queueFullRetryDelays: [Duration] = [.milliseconds(150), .milliseconds(300), .milliseconds(450)]
    var busyRetryDelays: [Duration] = [.milliseconds(40), .milliseconds(80), .milliseconds(120)]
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
        if let id = defaults.string(forKey: Self.chosenIDKey).flatMap(UUID.init(uuidString:)) {
            chosen = DiscoveredGlasses(id: id, name: defaults.string(forKey: Self.chosenNameKey) ?? "Glasses")
        }
        transport.onEvent = { [weak self] in self?.handle($0) }
        (transport as? BluetoothTransport)?.onLog = { [weak self] in self?.logEvent($0) }
        transport.onSpeakerRoom = { [weak self] in self?.speaker.roomAvailable() }
        speaker.log = { [weak self] in self?.logEvent($0) }
        speaker.sendControl = { [weak self] payload in
            guard let self else { throw BrilliantError.notConnected }
            guard self.connectionState == .ready else { throw BrilliantError.notReady }
            guard self.isHalo else { throw BrilliantError.notSupported }
            try await self.send(.speakerControl, payload)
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
            transport.connect(to: chosen.id)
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
        transport.startDiscovery()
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
        transport.stopDiscovery()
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
        transport.disconnect()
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
        replies = []
        finishReply(.failure(BrilliantError.notConnected))
        finishReady(.failure(BrilliantError.notConnected))
        finishPhoto(.failure(BrilliantError.notConnected))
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
                if connectionState == .reconnecting { transport.connect(to: chosen.id) }
            }

        case .received(let data):
            received(data)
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
        guard let url = Bundle.module.url(forResource: "halo_app", withExtension: "lua"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw BrilliantError.invalidData
        }
        let program = HaloProgram(source: source)

        var forceUpload = false
        for attempt in 1...2 {
            try await takeCommandLine()
            // Skips the upload when the glasses already hold exactly this program.
            var upToDate = false
            if !forceUpload { upToDate = try await ask(program.checkCommand) }
            if !upToDate {
                _ = try await ask("pcall(frame.file.remove, \"\(HaloProgram.stampFilename)\");print(0)")
                try await upload(filename: HaloProgram.filename, content: program.code)
                try await upload(filename: HaloProgram.stampFilename, content: program.stamp)
                logEvent("Uploaded the Halo program")
            }
            programIsStale = false
            try await waitForReady {
                try await self.write(Data("require('\(HaloProgram.module)')".utf8), acknowledged: true)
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
            try await write(Data([BrilliantMessageType.breakSignal.rawValue]), acknowledged: false)
            try await Task.sleep(for: .milliseconds(250))
            replies = []
            if (try? await ask("print(0)")) == true { return }
            try Task.checkCancellation()
            logEvent("No answer from the command line (\(attempt))")
        }
        startupProgramSuspected = true
        throw BrilliantError.commandLineBusy
    }

    /// A one-byte control signal, sent bare like `breakSignal` (0x03) and
    /// `resetSignal` (0x04). On Halo it deletes `main.lua` and restarts Lua.
    /// Not checked against the firmware source; named for that observed effect.
    /// Not `BrilliantMessageType.audioDataNonFinal`, which shares the value but
    /// only ever comes from the glasses, behind the 0x01 prefix.
    private static let eraseStartupProgramSignal: UInt8 = 0x05

    /// Deletes another app's startup program (`main.lua`) and restarts the
    /// glasses' Lua. Only for when they will not answer, and only when asked.
    /// Does nothing unless a Halo is linked (`.connected`). Starts the kit's
    /// program again 2 seconds later.
    public func removeStartupProgram() async {
        guard isHalo, connectionState == .connected else { return }
        try? await write(Data([Self.eraseStartupProgramSignal]), acknowledged: false)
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
        try await write(Data([BrilliantMessageType.breakSignal.rawValue]), acknowledged: false)
        if connectionState == .ready { connectionState = .connected }
    }

    // MARK: Frame's program, bundled by the app

    private let frameScripts = [
        "data.min", "battery.min", "camera.min", "code.min", "plain_text.min",
        "frame_app.min"   // Frame has too little memory for the readable version.
    ]

    private func startFrameApp() async throws {
        try await write(Data([BrilliantMessageType.breakSignal.rawValue]), acknowledged: false)
        try await Task.sleep(for: .milliseconds(250))
        _ = try await ask("frame.stay_awake(true);print(0)")
        try? await sendFrameText("Loading...")
        try await Task.sleep(for: .milliseconds(100))

        for name in frameScripts {
            guard let content = loadFrameScript(named: name) else {
                logEvent("\(name).lua is not in the app bundle")
                throw BrilliantError.invalidData
            }
            try await upload(filename: "\(name).lua", content: content)
            logEvent("Uploaded \(name).lua")
        }
        try await write(Data("require('frame_app.min')".utf8), acknowledged: true)
        try await Task.sleep(for: .milliseconds(200))
    }

    private func loadFrameScript(named name: String) -> String? {
        ["Lua", "Resources/Lua", nil]
            .compactMap { Bundle.main.url(forResource: name, withExtension: "lua", subdirectory: $0) }
            .lazy
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .first
    }

    // MARK: Command line

    private func upload(filename: String, content: String) async throws {
        _ = try await ask("pcall(frame.file.remove, \"\(filename)\");print(0)")
        let commands = try LuaUploadEncoder.writeCommands(
            filename: filename, content: content, maxCommandLength: transport.maxWriteLength
        )
        for command in commands {
            guard try await ask(command) else { throw BrilliantError.invalidData }
        }
    }

    /// Runs a command that prints 0 for yes or 1 for no.
    private func ask(_ command: String) async throws -> Bool {
        try await write(Data(command.utf8), acknowledged: true)
        if !replies.isEmpty { return replies.removeFirst() }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            replyWaiter = (id, continuation)
            Task {
                try? await Task.sleep(for: .seconds(2))
                finishReply(.failure(BrilliantError.timeout), id: id)
            }
        }
    }

    private func finishReply(_ result: Result<Bool, Error>, id: UUID? = nil) {
        guard let waiter = replyWaiter, id == nil || id == waiter.id else { return }
        replyWaiter = nil
        waiter.continuation.resume(with: result)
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
        try await send(.microphoneControl, payload)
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
            let wake = Data([BrilliantMessageType.rawDataPrefix.rawValue, BrilliantMessageType.wake.rawValue, 0, 0])
            try? await write([wake], acknowledged: true, resetType: nil)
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
        let half = UInt16((isHalo ? 640 : resolution) / 2)
        let payload = Data([
            quality ?? (isHalo ? 2 : 3),
            UInt8(half >> 8), UInt8(half & 0xFF),
            0x00, 0x8C,   // pan: 140 is the centre
            0x00          // not raw
        ])
        try await send(.cameraCapture, payload)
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
        // x = 1, y = 1, white, spacing 4
        try await send(.textDisplay, Data([0x00, 0x01, 0x00, 0x01, 0x01, 0x04]) + Data(text.utf8))
    }

    /// Draws a 1-bit bitmap. Neither glasses program in use can show one yet.
    ///
    /// Not ready: throws `notSupported` on Halo, where bitmaps do not draw yet.
    /// It may become internal before 1.0.
    public func displayBitmap(_ bitmap: FrameBitmap, x: Int = 16, y: Int = 16) async throws {
        guard connectionState == .ready else { throw BrilliantError.notReady }
        guard !isHalo else { throw BrilliantError.notSupported }
        var payload = Data()
        for value in [max(1, x), max(1, y), bitmap.width] {
            payload.append(UInt8((value >> 8) & 0xFF))
            payload.append(UInt8(value & 0xFF))
        }
        try await send(.hudBitmap, payload + bitmap.packed)
    }

    // MARK: - Messages

    /// - Parameter isCurrent: checked just before the write; false skips it.
    private func send(
        _ type: BrilliantMessageType, _ payload: Data, isCurrent: (@MainActor () -> Bool)? = nil
    ) async throws {
        if isHalo, powerState == .standby || powerState == .waking { await wakeForWrite() }
        let packets = try Self.packets(type, payload, maxWrite: transport.maxWriteLength, halo: isHalo)
        let kind: HaloSpeaker.WriteClass = switch type {
        case .lensRows: .lens
        case .cameraCapture: .photo
        default: .control
        }
        // Halo silently drops an unacknowledged write when it is busy.
        try await write(
            packets, acknowledged: isHalo, resetType: isHalo && packets.count > 1 ? type : nil,
            yieldingTo: isHalo ? kind : nil, isCurrent: isCurrent
        )
    }

    /// `[0x01][type][size hi][size lo][payload]`, then continuations: Frame's are
    /// `[0x01][type][payload]`, Halo's `[0x01][0x7F][type][payload]`, so a
    /// continuation can never be mistaken for the first packet of a message.
    nonisolated static func packets(
        _ type: BrilliantMessageType, _ payload: Data, maxWrite: Int, halo: Bool = false
    ) throws -> [Data] {
        guard maxWrite > 4 else { throw BrilliantError.notConnected }
        guard payload.count <= 0xFFFF else { throw BrilliantError.payloadTooLarge }
        let prefix = Data([BrilliantMessageType.rawDataPrefix.rawValue, type.rawValue])
        let continuation = halo
            ? Data([BrilliantMessageType.rawDataPrefix.rawValue, BrilliantMessageType.continuation.rawValue, type.rawValue])
            : prefix
        var rest = payload[...]
        var packets = [prefix + Data([UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]) + rest.prefix(maxWrite - 4)]
        rest = rest.dropFirst(maxWrite - 4)
        while !rest.isEmpty {
            let room = maxWrite - continuation.count
            packets.append(continuation + rest.prefix(room))
            rest = rest.dropFirst(room)
        }
        return packets
    }

    /// One write at a time, in the order asked for.
    private func write(_ data: Data, acknowledged: Bool) async throws {
        try await write([data], acknowledged: acknowledged, resetType: nil)
    }

    /// Writes the packets of one message in turn, 5 ms apart, as one unit of the
    /// serial write chain, so no other message's packet lands between them. When
    /// `resetType` is set and a packet fails, the glasses are told to drop the
    /// half message (0x7E) and the whole message is sent once more.
    ///
    /// With `yieldingTo`, the message first lets a sound write go out (see
    /// `HaloSpeaker.yieldSlot`); that wait happens in its turn in the chain, so
    /// messages still go out in the order asked for.
    private func write(
        _ packets: [Data], acknowledged: Bool, resetType: BrilliantMessageType?,
        yieldingTo kind: HaloSpeaker.WriteClass? = nil, isCurrent: (@MainActor () -> Bool)? = nil
    ) async throws {
        let previous = lastWrite
        let transport = self.transport
        let speaker = self.speaker
        let queueFull = queueFullRetryDelays, busy = busyRetryDelays
        let task = Task {
            _ = await previous?.result
            // Only a message that waited for sound can have been replaced meanwhile.
            if let kind, await speaker.yieldSlot(for: kind), let isCurrent, !isCurrent() { return }
            do {
                try await Self.writeAll(packets, to: transport, acknowledged: acknowledged, queueFull: queueFull, busy: busy)
            } catch {
                guard let resetType, !Self.isLinkGone(error) else { throw error }
                let reset = Data([
                    BrilliantMessageType.rawDataPrefix.rawValue, BrilliantMessageType.resetPartial.rawValue,
                    0, 1, resetType.rawValue
                ])
                try await Self.writeAll([reset], to: transport, acknowledged: acknowledged, queueFull: queueFull, busy: busy)
                try await Self.writeAll(packets, to: transport, acknowledged: acknowledged, queueFull: queueFull, busy: busy)
            }
        }
        lastWrite = task
        try await task.value
    }

    private static func writeAll(
        _ packets: [Data], to transport: GlassesTransport, acknowledged: Bool, queueFull: [Duration], busy: [Duration]
    ) async throws {
        for (index, packet) in packets.enumerated() {
            if index > 0 { try await Task.sleep(for: .milliseconds(5)) }
            try await retrying(queueFull: queueFull, busy: busy) {
                try await transport.write(packet, acknowledged: acknowledged)
            }
        }
    }

    nonisolated private static func isLinkGone(_ error: Error) -> Bool {
        if case BrilliantError.notConnected = error { return true }
        return error is CancellationError
    }

    /// Runs `body`, trying again after each pause when the glasses say their
    /// queue is full or they are busy. Any other error, or the last failure, is thrown.
    private static func retrying(
        queueFull: [Duration], busy: [Duration], _ body: @MainActor () async throws -> Void
    ) async throws {
        var queueFullTries = 0, busyTries = 0
        while true {
            do {
                try await body()
                return
            } catch BrilliantError.glassesQueueFull where queueFullTries < queueFull.count {
                try await Task.sleep(for: queueFull[queueFullTries])
                queueFullTries += 1
            } catch BrilliantError.busy where busyTries < busy.count {
                try await Task.sleep(for: busy[busyTries])
                busyTries += 1
            }
        }
    }

    private func received(_ data: Data) {
        if data.first == BrilliantMessageType.rawDataPrefix.rawValue {
            receivedMessage(Data(data.dropFirst()))
            return
        }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return }
        if text == "0" || text == "1" {
            if replyWaiter != nil { finishReply(.success(text == "0")) } else { replies.append(text == "0") }
        } else {
            lastLuaText = text
            logEvent("Glasses: \(text)")
        }
    }

    private func receivedMessage(_ message: Data) {
        guard let type = message.first else { return }
        let payload = Data(message.dropFirst())

        switch BrilliantMessageType(rawValue: type) {
        case .appReady:
            // Protocol 2 and later: [protocol][capabilities][version]. Protocol 1: [protocol][version].
            if let version = payload.first, version >= 2, payload.count >= 2 {
                capabilities = HaloCapabilities(rawValue: payload[payload.startIndex + 1])
                firmwareVersion = String(data: payload.dropFirst(2), encoding: .utf8)
                programIsStale = false
            } else {
                capabilities = []
                firmwareVersion = String(data: payload.dropFirst(), encoding: .utf8)
                programIsStale = true
            }
            forgetMicrophoneStream()   // a program that just started has its microphone off
            speaker.linkDropped()      // and no speaker stream
            logEvent("Halo firmware \(firmwareVersion ?? "unknown")")
            if let firmwareAdvice { logEvent(firmwareAdvice) }
            finishReady(.success(()))

        case .batteryStatus:
            // [level][charging]; level 0 is unknown, so the last one stays.
            if let level = payload.first, level > 0 { batteryLevel = Int(level) }
            // Firmware that cannot tell sends 0, which is not "not charging".
            if payload.count >= 2, capabilities.contains(.chargingReport) {
                isCharging = payload[payload.startIndex + 1] == 1
            }
            batteryUpdatedAt = Date()
            onBatteryChanged?(batteryLevel, isCharging)

        case .audioDataNonFinal, .audioDataFinal:
            heardFromMicrophone(payload)
            if type == BrilliantMessageType.audioDataFinal.rawValue {
                micDecoder.reset()
                micStartedByGlasses = false   // the glasses stopped it
            }

        case .audioLC3:
            heardFromMicrophone(micDecoder.decode(packet: payload))

        case .standbyEntered:
            enteredStandby(charging: payload.first)

        case .keepalive:
            keepalive(payload.first ?? 4)

        case .speakerStats:
            speaker.received(stats: payload)

        case .photoData:
            photo.append(payload)

        case .photoEnd:
            let expected = payload.count == 4 ? payload.reduce(0) { $0 << 8 | Int($1) } : nil
            let result = photo.finish(expected: expected)
            if case .success(let jpeg) = result {
                logEvent("Photo received (\(jpeg.count) bytes)")
                onPhotoData?(jpeg)
            }
            finishPhoto(result.mapError { $0 })

        case .buttonEvent:
            if let event = payload.first.flatMap(BrilliantButtonEvent.init) { pressed(event) }

        case .notice:
            noticed(code: payload.first ?? 0, text: String(decoding: payload.dropFirst(), as: UTF8.self))

        default:
            logEvent("Unknown message 0x\(String(type, radix: 16)) (\(message.count) bytes)")
        }
    }

    private func pressed(_ event: BrilliantButtonEvent) {
        logEvent("Glasses: \(event)")
        let handler: (() -> Void)? = switch event {
        case .singleClick: onButtonSingle
        case .doubleClick: onButtonDouble
        case .longClick: onButtonLong
        case .tap: onTap
        case .doubleTap, .tripleTap: nil
        }
        // Otherwise the lens says the phone is not answering.
        if isHalo, event.rawValue <= BrilliantButtonEvent.longClick.rawValue {
            Task { try? await send(.buttonSeen, Data()) }
        }
        handler?()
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
        }
    }
}
