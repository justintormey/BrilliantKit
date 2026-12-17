import BrilliantKit
import AVFoundation
import Foundation
import Network
import Observation

// Nothing here is visible to apps (package access only). A voice service product (BrilliantGemini, …)
// owns one `GlassesConversation`, feeds it what its service sends, and keeps its
// own API and types for apps on top.

/// The glasses-side settings of one conversation, taken from a service's config.
package struct ConversationSettings {
    /// The app's glasses. Used when they are ready; otherwise the iPhone's
    /// microphone and speaker.
    package var glasses: BrilliantManager?
    /// When false, replies are text only.
    package var speaksReplies: Bool
    /// Replies may play on the glasses' own speaker (a service's `.automatic`).
    package var allowsGlassesSpeaker: Bool
    /// The conversation ends by itself after this much quiet.
    package var silenceLimit: TimeInterval
    /// Ends quietly (`.noSpeech`) if nobody spoke this long after the service connected.
    package var endsWithoutSpeechAfter: TimeInterval?

    package init(
        glasses: BrilliantManager?, speaksReplies: Bool, allowsGlassesSpeaker: Bool,
        silenceLimit: TimeInterval, endsWithoutSpeechAfter: TimeInterval?
    ) {
        self.glasses = glasses
        self.speaksReplies = speaksReplies
        self.allowsGlassesSpeaker = allowsGlassesSpeaker
        self.silenceLimit = silenceLimit
        self.endsWithoutSpeechAfter = endsWithoutSpeechAfter
    }
}

/// Why a conversation ended. Each service maps it to its own type for apps.
package enum ConversationEnd: Equatable, Sendable {
    case user
    case assistant
    case silence
    case noSpeech
    case failed(String)
}

/// Why the microphone could not start. Each service maps it to its own type for apps.
package enum ConversationError: Error, LocalizedError, Equatable {
    case microphonePermissionDenied
    case microphoneUnavailable

    package var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied: return "Microphone access is off. Turn it on in Settings > Privacy & Security > Microphone."
        case .microphoneUnavailable: return "The iPhone's microphone is not available right now."
        }
    }
}

/// The glasses side of one spoken conversation, the same for every voice service:
/// the microphone (glasses or iPhone), where replies play and the hand-off between
/// them, the reply revealed on the lens, hush and mute, photos for a `look` request,
/// silence limits, network and glasses watching, and putting the glasses back as
/// they were afterwards.
///
/// A service session owns one and feeds it: `connected()`, `connectionLost()`,
/// `userSaid(_:)`, `replyText(_:)`, `playReply(_:sampleRate:)`, `interrupted()`,
/// `turnComplete()`. It calls back through `sendAudio` (16 kHz PCM for the service),
/// `onDropReplyAudio`, `onPhoto`, `onLog` and `onEnded`.
@MainActor
@Observable
package final class GlassesConversation {
    /// From `begin` until it ends.
    package private(set) var isActive = false
    /// The service is connected. Sound from before that is kept and sent once it is.
    package private(set) var isConnected = false
    /// The user's choice, kept while the glasses come and go.
    package private(set) var isMuted = false
    /// The microphone is on and its sound goes to the service.
    package private(set) var isListening = false
    /// A reply is playing, on the glasses or the iPhone.
    package private(set) var isSpeaking = false
    /// A photo is on its way from the glasses.
    package private(set) var isTakingPhoto = false
    /// Decided at `begin`: true only if the configured glasses were `.ready` then.
    package private(set) var usesGlasses = false
    /// A plain message about something going wrong right now.
    package private(set) var notice: String?
    /// Replies play through the glasses' speaker, not the iPhone.
    package var playsRepliesOnGlasses: Bool { replyRoute == .glasses }
    /// Goes up with every start and end, so late work from an old conversation is ignored.
    package private(set) var generation = 0

    /// Sends 16 kHz PCM16 from the microphone to the service. Only called once connected.
    @ObservationIgnored package var sendAudio: (@MainActor (Data) async -> Void)?
    /// Drop reply audio the service has queued but not handed over yet (hush, barge-in).
    @ObservationIgnored package var onDropReplyAudio: (@MainActor () -> Void)?
    /// Each photo taken in this conversation, as JPEG.
    @ObservationIgnored package var onPhoto: (@MainActor (Data) -> Void)?
    /// A line of the log, in plain words.
    @ObservationIgnored package var onLog: (@MainActor (String) -> Void)?
    /// Called last when the conversation ends, after the glasses were put back:
    /// disconnect the service and tell the app here.
    @ObservationIgnored package var onEnded: (@MainActor (ConversationEnd) async -> Void)?

    private let audio = SessionAudio()
    private var settings: ConversationSettings?
    private var glasses: BrilliantManager?
    private var loop: Task<Void, Never>?
    private var network: NWPathMonitor?
    private var offline = false

    private var heldSound: Task<Void, Never>?
    private var replyRoute: ReplyRoute = .phone
    private var microphoneRate = 16000
    private var unsentAudio = Data()
    private let unsentLimit = 16000 * 2 * 15   // 15 seconds
    private var photoTask: Task<Data, Error>?
    /// The glasses' microphone settings before the conversation changed them.
    private var savedMicrophone: (rate: Int, codec: HaloMicrophoneCodec, echoCancelling: Bool)?

    private var lastActivity = Date()
    /// The service keeps sending a reply after Hush. The rest of it is dropped.
    private var isHushed = false
    private var replyIsArriving = false
    private var endsAfterReply = false
    private var endRequestedAt = Date()
    /// The latest words of the reply to what the user last said. Nil until there are some.
    private var repliedAt: Date?
    private var glassesLostAt: Date?
    /// When the service first connected in this conversation, and whether the user has said anything.
    private var connectedAt: Date?
    private var heardSpeech = false

    private var pager = LensPager()
    private var lensMessage: (text: String, until: Date)?
    private var lensRows: [LensRow]?

    package init() {
        audio.onMicrophone = { [weak self] in self?.heard($0) }
        audio.onPlaybackFinished = { [weak self] in
            self?.isSpeaking = false
            self?.lastActivity = Date()
        }
        audio.onLog = { [weak self] in self?.log($0) }
    }

    /// Whether `generation` still names the running conversation.
    package func isCurrent(_ generation: Int) -> Bool { isActive && self.generation == generation }

    // MARK: - Start and end

    /// Marks a conversation as started and decides glasses or iPhone. Returns its
    /// generation, or nil if one is already running. Call `openAudio()` next.
    package func begin(_ settings: ConversationSettings) -> Int? {
        guard !isActive else { return nil }
        isActive = true   // Set before any await, so a second press cannot start another.
        generation += 1

        self.settings = settings
        notice = nil
        lastActivity = Date()
        endsAfterReply = false
        isHushed = false
        replyIsArriving = false
        repliedAt = nil
        glassesLostAt = nil
        connectedAt = nil
        heardSpeech = false
        isMuted = false
        unsentAudio = Data()
        pager = LensPager()
        pager.wordsPerSecond = settings.speaksReplies ? 3 : 4
        lensMessage = nil
        lensRows = nil
        savedMicrophone = nil

        glasses = settings.glasses?.connectionState == .ready ? settings.glasses : nil
        usesGlasses = glasses != nil
        replyRoute = glasses.map { route(for: $0, settings) } ?? .phone
        watchNetwork()
        return generation
    }

    /// Opens the microphone (glasses or iPhone) and, for spoken replies, the
    /// glasses' speaker and the iPhone's audio. Returns early if the conversation
    /// ended meanwhile: check `isCurrent` afterwards.
    ///
    /// Throws `ConversationError.microphonePermissionDenied`, or the error that
    /// stopped the microphone. The caller then calls `failToStart(_:)`.
    package func openAudio() async throws {
        guard isActive, let settings else { return }
        let id = generation
        if let glasses {
            // Held off while the conversation runs.
            glasses.keepsAwake = true
            savedMicrophone = (glasses.haloMicrophoneRate, glasses.haloMicrophoneCodec, glasses.haloMicrophoneEchoCancelling)
            // A voice that woke the glasses has been recorded since the wake.
            let wokeListening = glasses.micStartedByGlasses
            unsentAudio = glasses.takeWakeAudio()
            // The microphone first, so nothing said while the speaker opens is lost.
            try await startGlassesMicrophone(glasses)
            guard isCurrent(id) else { return }
            startLoop()
            // Without sound the reply is still on the lens, so carry on.
            if settings.speaksReplies {
                // Also with the glasses' speaker: the iPhone is the fallback, and a
                // running engine keeps the app going while the phone is locked.
                do {
                    try audio.start(microphone: false, keepAlive: replyRoute == .glasses)
                } catch {
                    log("No sound: \(error.localizedDescription)")
                }
                // The glasses already played their tone when they started listening.
                await openGlassesSpeaker(glasses, cue: !wokeListening)
            }
        } else {
            guard await requestMicrophonePermission() else { throw ConversationError.microphonePermissionDenied }
            guard isCurrent(id) else { return }
            try audio.start(microphone: true)
            isListening = !isMuted
            audio.tone()
            startLoop()
        }
    }

    /// Ends with `.failed`, saying "No internet connection." when offline.
    package func failToStart(_ error: Error) async {
        let reason = offline ? "No internet connection." : error.localizedDescription
        await end(.failed(reason))
    }

    /// Ends the conversation. Does nothing if none is running.
    ///
    /// Turns the microphone off first, closes the glasses' speaker stream, clears
    /// the lens (a `.failed` reason shows its first sentence for 5 seconds), puts
    /// the glasses' callbacks, microphone settings and `keepsAwake` back, then
    /// calls `onEnded`.
    package func end(_ reason: ConversationEnd) async {
        guard isActive else { return }
        isActive = false
        generation += 1
        log("Conversation ended: \(reason)")

        loop?.cancel()
        loop = nil
        network?.cancel()
        network = nil
        photoTask?.cancel()
        photoTask = nil
        heldSound?.cancel()
        heldSound = nil
        isListening = false
        isTakingPhoto = false
        isSpeaking = false
        isConnected = false
        unsentAudio = Data()
        audio.stop()

        let glasses = self.glasses
        self.glasses = nil
        glasses?.onAudioData = nil
        glasses?.onMicrophoneLost = nil
        glasses?.speaker.onDrained = nil
        glasses?.speaker.onFailed = nil
        glasses?.haloMicrophoneQuiet = false
        if let glasses, let saved = savedMicrophone {
            glasses.haloMicrophoneRate = saved.rate
            glasses.haloMicrophoneCodec = saved.codec
            glasses.haloMicrophoneEchoCancelling = saved.echoCancelling
        }
        savedMicrophone = nil
        replyRoute = .phone
        usesGlasses = false
        settings = nil
        notice = nil

        // The microphone goes off before anything that could take time.
        if let glasses, glasses.connectionState == .ready {
            try? await glasses.setMicrophoneEnabled(false)
            await glasses.speaker.disarm()
            if case .failed(let text) = reason {
                // The phone has the whole story; the lens has room for one sentence.
                let short = text.components(separatedBy: ". ")[0]
                try? await glasses.show(LensLayout.message(short, color: .amber))
                let id = generation
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    if generation == id { try? await glasses.clearDisplay() }
                }
            } else {
                try? await glasses.clearDisplay()
            }
        }
        // The glasses may sleep again once idle (after the microphone went off).
        if !isActive { glasses?.keepsAwake = false }   // unless a new conversation already began
        await onEnded?(reason)
    }

    // MARK: - From the service

    /// The service connected, or connected again: sends the sound held meanwhile.
    package func connected() {
        isConnected = true
        if connectedAt == nil { connectedAt = Date() }
        notice = nil
        lensMessage = nil
        lastActivity = Date()
        let held = unsentAudio
        unsentAudio = Data()
        guard !held.isEmpty else { return }
        heldSound = Task {
            // Small pieces, the way live sound arrives.
            var rest = held[...]
            while !rest.isEmpty, !Task.isCancelled {
                await sendAudio?(Data(rest.prefix(6400)))
                rest = rest.dropFirst(6400)
            }
        }
    }

    /// The service's connection dropped and it is trying again.
    package func connectionLost() {
        isConnected = false
        replyIsArriving = false
        stopSpeaking()
        warn("Connection lost. Trying again.")
    }

    /// The service says the user talked over the reply.
    package func interrupted() {
        replyIsArriving = false
        stopSpeaking()
    }

    /// The service corrected the reply text after an interruption: only `text` was
    /// actually said. Replaces the reply on the lens; nothing is replayed.
    package func replyCorrected(_ text: String) {
        guard !text.isEmpty else { return }
        pager.clear()
        if usesGlasses { pager.add(text) }
        pager.finish()
    }

    /// Whether the service is still sending the current reply (text or sound).
    package var isReplyArriving: Bool { replyIsArriving }

    /// The service finished its turn.
    package func turnComplete() {
        replyIsArriving = false
        isHushed = false
        pager.finish()
    }

    /// Words the user said, as the service transcribes them.
    package func userSaid(_ text: String) {
        lastActivity = Date()
        heardSpeech = true
        if pager.isFinished { pager.clear() }
        if !endsAfterReply { repliedAt = nil }
    }

    /// Words of the reply as they arrive. Returns false while hushed: the app is not told.
    package func replyText(_ text: String) -> Bool {
        replyIsArriving = true
        lastActivity = Date()
        guard !isHushed else { return false }
        repliedAt = lastActivity
        if usesGlasses { pager.add(text) }
        return true
    }

    /// Reply sound: 16-bit little-endian mono PCM at `sampleRate` (24000 or 16000).
    package func playReply(_ chunks: [Data], sampleRate: Int) {
        replyIsArriving = true
        for chunk in chunks {
            guard !isHushed, settings?.speaksReplies == true else { continue }
            if let glasses, ReplyRoute.chunkTarget(
                route: replyRoute, speakerArmed: glasses.speaker.isArmed, phonePlaying: audio.isPlaying
            ) == .glasses {
                // The glasses' LC3 stream is 16 kHz: 16 kHz sound goes straight in,
                // 24 kHz is resampled down by the speaker.
                if sampleRate == 16000 {
                    glasses.speaker.play(pcm16k: chunk)
                } else {
                    glasses.speaker.play(sampleRate == 24000 ? chunk : Self.to24k(chunk, from: sampleRate))
                }
                isSpeaking = glasses.speaker.isSpeaking
            } else if audio.isRunning {
                // Also while the glasses are away or their speaker is opening again,
                // and until the iPhone has played what it already holds.
                // The iPhone's engine takes 24 kHz.
                audio.play(sampleRate == 24000 ? chunk : Self.to24k(chunk, from: sampleRate))
                isSpeaking = audio.isPlaying
            }
        }
        lastActivity = Date()
    }

    /// Something happened (a tool call, a button): the silence limit starts again.
    package func noteActivity() {
        lastActivity = Date()
    }

    /// The model asked to end the conversation: it ends once the goodbye has
    /// played. Returns true when no reply has come since the user last spoke, so
    /// the request should be answered; after a goodbye an answer would only make
    /// it say goodbye again.
    package func assistantAskedToEnd() -> Bool {
        endsAfterReply = true
        endRequestedAt = Date()
        return repliedAt == nil
    }

    // MARK: - App controls

    /// Cuts the current reply short.
    package func stopSpeaking() {
        isHushed = replyIsArriving
        onDropReplyAudio?()
        audio.stopPlaying()
        glasses?.speaker.interrupt()
        isSpeaking = false
        pager.clear()
    }

    /// Mutes or unmutes without ending the conversation.
    package func toggleMicrophone() {
        guard isActive else { return }
        isMuted.toggle()
        isListening = !isMuted && glassesLostAt == nil
        if isMuted {
            unsentAudio = Data()
            heldSound?.cancel()
        }
        lastActivity = Date()
        if let glasses {
            let on = isListening
            Task { try? await glasses.setMicrophoneEnabled(on) }
        }
    }

    /// Asks iOS for the iPhone microphone if the user has not answered yet.
    package func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .undetermined: return await AVAudioApplication.requestRecordPermission()
        default: return false
        }
    }

    // MARK: - Photos

    /// A photo for the model's `look` request, taken in a pause in the reply.
    /// A failure is logged and flashed on the lens. Nil when the conversation
    /// ended meanwhile: send nothing then.
    package func photoForLook() async -> Result<Data, Error>? {
        let id = generation
        do {
            // Waits for a pause in the reply, so the picture is taken between words.
            let photo = try await photograph(waitForSpeechGap: true)
            guard generation == id else { return nil }
            return .success(photo)
        } catch {
            guard generation == id else { return nil }
            log("Photo failed: \(error.localizedDescription)")
            flash("PHOTO FAILED")
            return .failure(error)
        }
    }

    /// The user asked for a photo with the button: takes it at once and hands it
    /// to `send`. A failure of either is logged, flashed and set as `notice`.
    package func photoForUser(_ send: @MainActor (Data) async throws -> Void) async {
        guard isActive, usesGlasses else { return }
        let id = generation
        lastActivity = Date()
        do {
            let photo = try await photograph()
            guard generation == id else { return }
            try await send(photo)
        } catch {
            guard generation == id else { return }
            log("Photo failed: \(error.localizedDescription)")
            flash("PHOTO FAILED")
            notice = error.localizedDescription
        }
    }

    /// Two requests at once share one photo. A double press does not wait for
    /// a pause in the reply: it takes the picture straight away.
    private func photograph(waitForSpeechGap: Bool = false) async throws -> Data {
        if let photoTask { return try await photoTask.value }
        guard let glasses else { throw BrilliantError.notConnected }
        let id = generation
        isTakingPhoto = true
        let task = Task { try await glasses.takePhoto(waitForSpeechGap: waitForSpeechGap) }
        photoTask = task
        defer {
            if generation == id {
                photoTask = nil
                isTakingPhoto = false
                lastActivity = Date()
            }
        }
        let photo = try await task.value
        if generation == id { onPhoto?(photo) }
        return photo
    }

    // MARK: - Listening

    private func startGlassesMicrophone(_ glasses: BrilliantManager) async throws {
        glasses.haloMicrophoneRate = 16000
        // Firmware with an echo canceller gets the compressed microphone, with the
        // canceller on; older firmware stays on 16 kHz PCM.
        let cancelsEcho = glasses.capabilities.contains(.echoCancelling)
        glasses.haloMicrophoneCodec = cancelsEcho ? .lc3 : .pcm
        glasses.haloMicrophoneEchoCancelling = cancelsEcho
        // The glasses' start tone cannot play once their speaker stream is open, so
        // the phone plays its own cue through that stream instead.
        glasses.haloMicrophoneQuiet = replyRoute == .glasses
        microphoneRate = glasses.microphoneRate
        glasses.onAudioData = { [weak self] data in
            guard let self else { return }
            self.heard(self.microphoneRate == 8000 ? AudioUpsampler.upsample8kTo16k(data) : data)
        }
        glasses.onMicrophoneLost = { [weak self] _ in
            Task { await self?.end(.failed("Another app took the glasses' microphone.")) }
        }
        guard !isMuted else { return }
        let id = generation
        try await glasses.setMicrophoneEnabled(true)
        guard isCurrent(id) else { return }
        if isMuted { try await glasses.setMicrophoneEnabled(false) } else { isListening = true }   // Muted meanwhile.
    }

    private func heard(_ pcm: Data) {
        guard isActive, isListening else { return }
        // The glasses would hear the reply from the iPhone's speaker and answer it.
        // Their own speaker is cancelled by the glasses, so the user can talk over it.
        if ReplyRoute.holdsMicrophone(
            route: replyRoute, isSpeaking: isSpeaking, phonePlaying: audio.isPlaying,
            phoneIsLoud: audio.isLoud, phoneCancelsEcho: audio.cancelsEcho
        ) { return }
        guard isConnected else {
            unsentAudio.append(pcm)
            if unsentAudio.count > unsentLimit {
                unsentAudio = Data(unsentAudio.suffix(unsentLimit))
            }
            return
        }
        Task { await sendAudio?(pcm) }
    }

    // MARK: - The glasses' speaker

    private func route(for glasses: BrilliantManager, _ settings: ConversationSettings) -> ReplyRoute {
        ReplyRoute.resolve(
            allowsGlasses: settings.allowsGlassesSpeaker, speaksReplies: settings.speaksReplies,
            hasSpeaker: glasses.hasSpeaker, caps: glasses.capabilities
        )
    }

    /// Opens the glasses' speaker stream and plays the listening cue through it.
    /// When it cannot open, replies and the cue go to the iPhone.
    private func openGlassesSpeaker(_ glasses: BrilliantManager, cue: Bool = true) async {
        guard replyRoute == .glasses else { return }
        let id = generation
        glasses.speaker.onDrained = { [weak self] in self?.speakerDrained() }
        glasses.speaker.onFailed = { [weak self] in self?.speakerFailed($0) }
        do {
            try await glasses.speaker.arm(.init())
        } catch {
            guard isCurrent(id) else { return }
            speakerFailed(error.localizedDescription)
        }
        guard isCurrent(id) else {
            // Ended while it opened: end() may already have closed it.
            if glasses.connectionState == .ready, glasses.speaker.isArmed { await glasses.speaker.disarm() }
            return
        }
        guard !isMuted, cue else { return }
        if replyRoute == .glasses {
            glasses.speaker.playCue(.listening)
        } else if audio.isRunning {
            audio.tone()   // The glasses were asked not to play their own.
        }
    }

    private func speakerDrained() {
        guard isActive, replyRoute == .glasses else { return }
        isSpeaking = false
        lastActivity = Date()
    }

    /// The glasses' speaker failed, or its stream ended mid-reply: the iPhone takes
    /// over, starting with what the glasses had not played yet.
    private func speakerFailed(_ reason: String) {
        let rest = glasses?.speaker.takeUnplayed() ?? Data()
        guard isActive, replyRoute == .glasses else { return }
        log("Glasses speaker: \(reason) Replies play on the iPhone.")
        replyRoute = .phone
        if !rest.isEmpty, !isHushed, settings?.speaksReplies == true, audio.isRunning { audio.play(rest) }
        isSpeaking = audio.isPlaying
        lastActivity = Date()
    }

    // MARK: - Several times a second

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func tick() async {
        guard isActive, let settings else { return }
        let now = Date()
        // An unanswered tool call can leave the goodbye without its turn-complete.
        if endsAfterReply, let repliedAt, now.timeIntervalSince(repliedAt) > 1.5 { pager.finish() }
        // Moves on even when there is no lens to draw, because an unfinished
        // reply keeps the conversation, and the microphone, open.
        _ = pager.rows(at: now)
        if isSpeaking || isTakingPhoto || !(pager.isEmpty || pager.isFinished) { lastActivity = now }

        if endsAfterReply, !isSpeaking, pager.isEmpty || pager.isFinished,
           now.timeIntervalSince(lastActivity) > 1.5, now.timeIntervalSince(endRequestedAt) > 2 {
            await end(.assistant)
            return
        }
        if now.timeIntervalSince(lastActivity) > settings.silenceLimit {
            await end(.silence)
            return
        }
        if let limit = settings.endsWithoutSpeechAfter, !heardSpeech, let connectedAt,
           !isSpeaking, !replyIsArriving, now.timeIntervalSince(connectedAt) > limit {
            await end(.noSpeech)
            return
        }
        if !isConnected, notice == nil, now.timeIntervalSince(lastActivity) > 4 {
            warn("Still connecting.")
        }
        await followGlasses(now)
        await drawLens(now)
    }

    private func followGlasses(_ now: Date) async {
        guard let glasses = settings?.glasses, usesGlasses else { return }
        if glasses.connectionState != .ready {
            if glassesLostAt == nil {
                glassesLostAt = now
                isListening = false
                notice = "The glasses disconnected. Reconnecting."
                log("Glasses lost")
            } else if now.timeIntervalSince(glassesLostAt!) > 30 {
                await end(.failed("The glasses did not come back."))
            }
        } else if glassesLostAt != nil, let settings {
            glassesLostAt = nil
            lensRows = nil
            lastActivity = now
            // The glasses' program started again, so their speaker stream is gone:
            // open a new one, or the rest of the conversation would play on the iPhone.
            replyRoute = route(for: glasses, settings)
            do {
                try await startGlassesMicrophone(glasses)
                notice = nil
            } catch {
                log("Microphone did not restart: \(error.localizedDescription)")
                glassesLostAt = now
                return
            }
            if settings.speaksReplies { await openGlassesSpeaker(glasses) }
        }
    }

    private func drawLens(_ now: Date) async {
        guard let glasses, glasses.connectionState == .ready, glasses.isHalo else { return }
        let rows = lens(at: now)
        guard rows != lensRows else { return }
        do {
            try await glasses.show(rows)
            lensRows = rows
        } catch {
            log("Lens: \(error.localizedDescription)")
        }
    }

    func lens(at now: Date) -> [LensRow] {
        var rows: [LensRow] = []
        if isTakingPhoto {
            rows.append(LensLayout.status("PHOTO", color: .amber))
        } else if isListening {
            rows.append(LensLayout.status("LISTENING", color: .blue))
        } else {
            rows.append(LensLayout.status("MIC OFF", color: .grey))
        }
        let reply = pager.rows(at: now)
        if let message = lensMessage, message.until > now {
            rows += LensLayout.message(message.text, color: .amber)
        } else {
            rows += LensLayout.body(reply)
        }
        return rows
    }

    /// A problem that lasts until something clears it.
    private func warn(_ text: String) {
        guard isActive else { return }
        notice = text
        lensMessage = (text, .distantFuture)
    }

    private func flash(_ text: String) {
        lensMessage = (text, Date().addingTimeInterval(3))
    }

    private func watchNetwork() {
        offline = false
        let monitor = NWPathMonitor()
        network = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor in
                guard let self, self.isActive, self.network === monitor, offline != self.offline else { return }
                self.offline = offline
                if offline {
                    self.warn("No internet.")
                } else if self.isConnected {
                    self.notice = nil
                    self.lensMessage = nil
                }
            }
        }
        monitor.start(queue: .main)
    }

    /// 16 kHz (or 8 kHz) PCM16 up to the 24 kHz the speakers take.
    static func to24k(_ pcm: Data, from rate: Int) -> Data {
        let source = rate == 8000 ? AudioUpsampler.upsample8kTo16k(pcm) : pcm
        let samples = stride(from: 0, to: source.count - 1, by: 2).map { i in
            Int16(bitPattern: UInt16(source[source.startIndex + i]) | UInt16(source[source.startIndex + i + 1]) << 8)
        }
        return AudioUpsampler.upsample16kTo24k(samples)
    }

    private func log(_ message: String) {
        onLog?(message)
    }
}
