import BrilliantKit
import AVFoundation

/// Plays a reply's 24 kHz voice and, without glasses, records the iPhone's mic.
@MainActor
final class SessionAudio {
    /// 16 kHz PCM from the iPhone's microphone.
    var onMicrophone: ((Data) -> Void)?
    var onPlaybackFinished: (() -> Void)?
    var onLog: ((String) -> Void)?

    private(set) var isPlaying = false
    private(set) var isRunning = false

    /// The iPhone removes its own sound from the microphone, so it can listen while it speaks.
    private(set) var cancelsEcho = false

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private var usesMicrophone = false
    /// Plays silence on a loop, so the engine always renders and iOS keeps a
    /// background app running while the replies play on the glasses.
    private var keepsAlive = false
    private var idle = AVAudioPlayerNode()
    private var hasTap = false
    private var queued = 0
    private var generation = 0
    private var observers: [NSObjectProtocol] = []

    /// With glasses the iPhone's microphone stays off. iOS also lets an app
    /// start playing from the background, but not start recording.
    /// - Parameter keepAlive: loop silence while nothing else plays.
    func start(microphone: Bool, keepAlive: Bool = false) throws {
        usesMicrophone = microphone
        keepsAlive = keepAlive
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if microphone {
            try session.setCategory(
                .playAndRecord, mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowBluetoothHFP, .mixWithOthers]
            )
        } else {
            try session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
        }
        try session.setActive(true)
        #endif
        // New each time, because an engine that has used echo cancelling keeps its microphone.
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        idle = AVAudioPlayerNode()
        cancelsEcho = false
        if microphone {
            do {
                try engine.inputNode.setVoiceProcessingEnabled(true)
                engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
                cancelsEcho = true
            } catch {
                onLog?("No echo cancelling: \(error.localizedDescription)")
            }
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        if keepAlive {
            engine.attach(idle)
            engine.connect(idle, to: engine.mainMixerNode, format: format)
        }
        observe()
        try run()
    }

    private func run() throws {
        if usesMicrophone, !hasTap {
            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 else { throw ConversationError.microphoneUnavailable }
            input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { @Sendable [weak self] buffer, _ in
                // Runs on the audio thread, so convert here and hop over.
                let pcm = SessionAudio.makePCM16(from: buffer)
                guard !pcm.isEmpty else { return }
                Task { @MainActor in self?.onMicrophone?(pcm) }
            }
            hasTap = true
        }
        try engine.start()
        player.play()
        if keepsAlive, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400) {
            silence.frameLength = 2400   // 100 ms
            silence.floatChannelData.map { $0[0].update(repeating: 0, count: 2400) }
            idle.stop()
            idle.scheduleBuffer(silence, at: nil, options: .loops)
            idle.play()
        }
        isRunning = true
    }

    /// Calls, Siri and plugging in headphones all stop the engine.
    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart() }
            }
        ]
        #if os(iOS)
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard type == AVAudioSession.InterruptionType.ended.rawValue else { return }
                MainActor.assumeIsolated { self?.restart() }
            }
        )
        #endif
    }

    private func restart() {
        guard isRunning else { return }
        onLog?("Restarting audio")
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        stopPlaying()
        engine.stop()
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            try run()
        } catch {
            onLog?("Audio did not restart: \(error.localizedDescription)")
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard isRunning else { return }
        isRunning = false
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        stopPlaying()
        idle.stop()
        engine.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func play(_ pcm: Data) {
        guard isRunning, engine.isRunning else { return }
        let count = pcm.count / 2
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let samples = buffer.floatChannelData![0]
        pcm.withUnsafeBytes { raw in
            for i in 0..<count {
                samples[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        isPlaying = true
        queued += 1
        let current = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.played(current) }
        }
        if !player.isPlaying { player.play() }
    }

    private func played(_ playedGeneration: Int) {
        guard playedGeneration == generation else { return }
        queued -= 1
        if queued == 0 {
            isPlaying = false
            onPlaybackFinished?()
        }
    }

    func stopPlaying() {
        generation += 1   // Buffers dropped by stop() report as played.
        queued = 0
        isPlaying = false
        player.stop()
    }

    /// A short beep, so it is clear the iPhone is listening.
    func tone() {
        let count = 2880
        var pcm = Data(capacity: count * 2)
        for i in 0..<count {
            let fade = min(1, Double(min(i, count - i)) / 480)
            let sample = Int16(sin(2 * .pi * 880 * Double(i) / 24000) * fade * 6000)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        play(pcm)
    }

    /// Whether the glasses' microphones would hear the reply.
    var isLoud: Bool {
        #if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        #else
        true   // a Mac plays out loud unless headphones are in, and it cannot tell us cheaply
        #endif
    }

    /// 16 kHz PCM16 from the iPhone's microphone. Runs on the audio thread.
    nonisolated static func makePCM16(from buffer: AVAudioPCMBuffer) -> Data {
        let frames = Int(buffer.frameLength)
        let rate = buffer.format.sampleRate
        guard rate > 0, let samples = buffer.floatChannelData?[0] else { return Data() }
        let step = rate / 16000
        let count = Int(Double(frames) / step)
        var data = Data(capacity: count * 2)
        for i in 0..<count {
            let index = Int(Double(i) * step)
            guard index < frames else { break }
            let sample = Int16(max(-1, min(1, samples[index])) * 32767)
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
