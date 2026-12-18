import BrilliantKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO

// The rest of brilliant_msg/examples that run on a Halo: the layout engine, the camera
// loop and pipeline, and the speaker and microphone streams.

@MainActor
let moreMsgExamples: [String: Example] = [
    "layout": Example(summary: "Halo-only: drive a Lua layout engine (header, body, footer, speech wave) with TxCode and TxTextSpriteBlock.") { options in
        guard try await Kit.isHalo(options, otherwise: "layout example is Halo-only") else { return }
        let helpers = ["view", "bg_view", "header_view", "body_view", "footer_view", "speech_wave", "noa_layout"]
        try await Kit.withFrameApp(options, libs: ["data", "code", "text_sprite_block"], app: "layout/layout_frame_app.lua",
                                   files: helpers.map { "layout/\($0).lua" },
                                   prepare: { msg in
            _ = try await msg.ble.sendLua("frame.display.power_save(false);frame.display.brightness(25);print(0)", awaitPrint: true)
        }) { msg in
            print("Starting layout")
            try await Kit.sleep(3)
            try await msg.sendMessage(0x40, TxCode(value: 1))  // recording mode
            try await Kit.sleep(3)
            try await msg.sendMessage(0x41, TxCode(value: 1))  // speech wave
            // The width matches the layout's body (216). The Python example uses the
            // dogicapixel font file; here the Mac's Menlo.
            let block = TxTextSpriteBlock(width: 216, lineHeight: 25, fontSize: 20, maxDisplayLines: 4, fontFamily: "Menlo")
            let lines = block.createTextSprites("your local\nweather is\n30° celsius\nand sunny")
            try await msg.sendMessage(0x50, block)
            for line in lines {
                try await msg.sendMessage(0x50, line)
                try await Kit.sleep(0.5)
            }
            try await msg.sendMessage(0x41, TxCode(value: 0))
            try await Kit.sleep(4)
            try await msg.sendMessage(0x51, TxCode(value: 0))  // clear the text
            try await Kit.sleep(2)
            try await msg.sendMessage(0x40, TxCode(value: 0))
            try await Kit.sleep(3)
            print("Stopping layout")
        }
    },

    "camera_sprite_loop": Example(summary: "Take photos over and over and show each on the display, dithered to 1 bit. Optional: how many.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "camera", "image_sprite_block"],
                                   app: "camera_image_sprite_block_frame_app.lua") { msg in
            let halo = msg.ble.type == .halo
            let photos = try RxPhoto(upright: !halo).attach(msg)
            let capture = TxCaptureSettings(resolution: halo ? 640 : 256, qualityIndex: 0, pan: -40)
            // The Python loops until Ctrl+C; a number stops it after that many photos.
            let count = Int(options.arguments.first ?? "") ?? .max
            print("Camera capture/display loop starting: Press Ctrl+C to quit")
            for n in 0..<count {
                try await msg.sendMessage(0x0d, capture)
                let jpeg = try await Kit.next(photos, timeout: 10)
                let sprite = try Kit.dithered(jpeg, centerSquare: halo ? 256 : nil)
                try await Kit.sendImageSpriteBlock(msg, TxImageSpriteBlock(image: sprite, spriteLineHeight: 32))
                print("Photo \(n + 1): \(jpeg.count) bytes")
            }
        }
    },

    "camera_extras": Example(summary: "The frame app runs its own camera pipeline (mpix), sends one photo, and it is saved.") { options in
        var photos: AsyncStream<Data>?
        try await Kit.withFrameApp(options, libs: [], app: "camera_extras_frame_app.lua",
                                   prepare: { msg in photos = try RxPhoto(upright: msg.ble.type == .frame).attach(msg) }) { msg in
            guard let photos else { return }
            let image = try await Kit.next(photos, timeout: 40)
            print("Received photo data from Frame: length = \(image.count)")
            // The Python opens it in the system viewer; here it is saved.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("camera_extras.jpg")
            try image.write(to: file)
            print("Saved to: \(file.path)")
            try await Kit.sleep(1)  // the frame app's transfer-time print
        }
    },

    "speaker_lc3": Example(summary: "Halo-only: play an LC3 file through the speaker, streamed in real time.") { options in
        guard try await Kit.isHalo(options, otherwise: "Speaker is a Halo-only feature") else { return }
        try await Kit.withFrameApp(options, libs: ["data", "code"], app: "speaker_frame_app.lua") { msg in
            try await msg.sendMessage(0x42, TxCode(value: 1))
            try await Kit.sleep(1)
            let data = try Kit.audio("female_w1_8k_s16.lc3")
            // LC3 at 8 kHz, 10 ms frames, 32 kbps: 40 bytes a frame. The Python sends 10 frames
            // a write, which needs a desktop's 512-byte writes; here as many as one write holds.
            let frameBytes = 40
            let perWrite = max(1, min(10, BrilliantBle.bleWriteSize(try msg.ble.maxDataPayload() + 1) / frameBytes))
            var writes = 0
            for start in stride(from: 0, to: data.count, by: perWrite * frameBytes) {
                try await msg.ble.sendAudio(data.subdata(in: start..<min(start + perWrite * frameBytes, data.count)))
                writes += 1
                // a little under real time, as the Python's 0.09 s for 10 frames (not scaled: it is sound)
                try await Task.sleep(for: .milliseconds(9 * perWrite))
            }
            print("Sent \(data.count) bytes of LC3 (\(data.count / frameBytes / 100) s) in \(writes) writes")
            try await Kit.sleep(1)
            try await msg.sendMessage(0x42, TxCode(value: 0))
            try await Kit.sleep(1)
        }
    },

    "wake_on_audio": Example(summary: "Halo-only: the glasses go to standby; on wake (sound, tap, Bluetooth) they stream 3 s of audio, saved as WAV.") { options in
        guard try await Kit.isHalo(options, otherwise: "Wake-on-audio is a Halo-only feature") else { return }
        var audio: AsyncStream<Data?>?
        try await Kit.withFrameApp(options, libs: ["data", "code"], app: "wake_on_audio_frame_app.lua", prepare: { msg in
            let now = Date().timeIntervalSince1970
            let halo = try await msg.ble.sendLua("frame.time.utc(\(now))print(frame.time.utc())", awaitPrint: true).trimmed
            print("\(now) Current time on Halo: \(halo)")
            audio = RxAudio(streaming: true).attach(msg)
        }) { msg in
            guard let audio else { return }
            print("\(Date().timeIntervalSince1970) Waiting for wake/audio...")
            // Every chunk until the end-of-stream marker. The Python waits for ever; here 5 minutes.
            let clip = Task { @MainActor in
                var data = Data()
                for await chunk in audio {
                    guard let chunk else { break }
                    if data.isEmpty { print("\(Date().timeIntervalSince1970) Received audio samples, now waiting for the rest and then save the clip...") }
                    data.append(chunk)
                }
                return data
            }
            let data = try await Kit.within(300) { await clip.value }
            print("\(Date().timeIntervalSince1970) Total audio data received: \(data.count) bytes, duration: \(Double(data.count) / 16000) seconds")
            guard !data.isEmpty else { throw ExampleFailure.failed("no audio") }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("frame_audio_wake.wav")
            try RxAudio.toWavBytes(data, sampleRate: 8000, bitsPerSample: 16).write(to: file)
            print("\(Date().timeIntervalSince1970) WAV file saved to: \(file.path)")
        }
    },

    "audio_duplex_sprites": Example(summary: "Halo-only: speaker audio, microphone audio and images all at once, reporting whether each keeps up.") { options in
        // [seconds] [--no-images] [--no-speaker] [--volume N] [--mic-kbps N]; the Python's other flags keep their defaults.
        let args = options.arguments
        func value(_ flag: String) -> Int? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } }
        let duration = args.first.flatMap { Double($0) } ?? 20
        let volume = value("--volume") ?? 80, micKbps = value("--mic-kbps") ?? 32
        let micRate = 16000, lead = 0.3, interval = 15, stripHeight = 16
        let noImages = args.contains("--no-images"), noSpeaker = args.contains("--no-speaker")
        guard try await Kit.isHalo(options, otherwise: "This example requires a Halo (speaker and LC3 microphone)") else { return }

        let lc3 = try Kit.audio("female_w1_8k_s16.lc3")
        let frameBytes = 32 * 1000 / 800  // speaker: 8 kHz, 32 kbps
        let frames = stride(from: 0, through: lc3.count - frameBytes, by: frameBytes).map { lc3.subdata(in: $0..<$0 + frameBytes) }
        let sprites = noImages ? [] : try Kit.koalaCrops(16)
        let msg = Kit.msg(options)
        let name = try await msg.connect(name: options.name)
        var audioStarted = false
        do {
            try await Kit.header(msg.ble, name)
            let write = BrilliantBle.bleWriteSize(try msg.ble.maxDataPayload() + 1)
            let perWrite = max(1, write / frameBytes)
            print("Write size \(write) | \(perWrite) LC3 frames (\(perWrite * frameBytes) bytes) per speaker write")
            try await msg.printShortText("Loading...")
            try await msg.uploadStdLuaLibs(["data", "image_sprite_block"])
            try await msg.uploadFrameApp(try Kit.lua("audio_duplex_sprites_frame_app.lua"))
            msg.attachPrintResponseHandler { print("[halo] \($0.trimmingCharacters(in: .newlines))") }
            try await msg.startFrameApp()

            let mic = RxAudio(streaming: true)
            let micStream = mic.attach(msg)
            let micTask = Task { @MainActor in
                var lc3 = Data(), first: Date?, last: Date?
                for await chunk in micStream {
                    guard let chunk else { break }
                    if first == nil { first = Date() }
                    last = Date()
                    lc3.append(chunk)
                }
                return (lc3, last.flatMap { l in first.map { l.timeIntervalSince($0) } } ?? 0)
            }

            try await msg.sendMessage(0x40, Data([8, 32, UInt8(volume), UInt8(micRate / 1000), UInt8(micKbps), UInt8(interval)]))
            audioStarted = true
            let clock = ContinuousClock(), start = clock.now
            let stats = DuplexStats(lead: lead)
            // Keeps `lead` seconds queued ahead of where playback should be.
            let speaker = Task { @MainActor in
                guard !noSpeaker else { return }
                var lastWrite = clock.now
                while true {
                    let played = (clock.now - start) / .milliseconds(10)
                    if played >= duration * 100 { return }
                    if stats.sent > 0 { stats.minLead = min(stats.minLead, (Double(stats.sent) - played) / 100) }
                    while Double(stats.sent) < played + lead * 100 {
                        let chunk = (0..<perWrite).reduce(into: Data()) { $0.append(frames[(stats.sent + $1) % frames.count]) }
                        try await msg.ble.sendAudio(chunk)
                        stats.sent += perWrite
                        stats.writes += 1
                        stats.longestGap = max(stats.longestGap, (clock.now - lastWrite) / .seconds(1))
                        lastWrite = clock.now
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            // One updatable block: the header once, then every image's strips in turn.
            let pictures = Task { @MainActor in
                guard !sprites.isEmpty else { return }
                let blocks = sprites.map { TxImageSpriteBlock(image: $0, spriteLineHeight: stripHeight) }
                try await msg.sendMessage(0x20, blocks[0])
                while (clock.now - start) / .seconds(1) < duration {
                    for strip in blocks[stats.images % blocks.count].spriteLines {
                        try await msg.sendMessage(0x20, strip)
                        stats.imageBytes += strip.pack().count
                    }
                    stats.images += 1
                }
            }
            do {
                try await speaker.value
                try await pictures.value
            } catch {
                speaker.cancel()
                pictures.cancel()
                throw error
            }
            let elapsed = (clock.now - start) / .seconds(1)

            try await Task.sleep(for: .seconds(lead + 2.5))  // the queued sound plays out, the last stats print
            try await msg.sendMessage(0x41, TxCode(value: 0))
            audioStarted = false
            let micResult = try? await Kit.within(3) { await micTask.value }
            if micResult == nil, micKbps > 0 { print("microphone end-of-stream not received") }
            micTask.cancel()
            mic.detach(msg)

            print(String(format: "\n--- %.1f s ---", elapsed))
            if !noSpeaker {
                print(String(format: "speaker: %d frames in %d writes (%.1f kbps), min lead %.0f ms, longest gap between writes %.0f ms",
                             stats.sent, stats.writes, Double(stats.sent * frameBytes * 8) / elapsed / 1000,
                             stats.minLead * 1000, stats.longestGap * 1000))
            }
            if !sprites.isEmpty {
                print(String(format: "images:  %d (%.2f/s, %.0f kbps)", stats.images, Double(stats.images) / elapsed,
                             Double(stats.imageBytes * 8) / elapsed / 1000))
            }
            if micKbps > 0, let (data, span) = micResult, !data.isEmpty {
                let micFrame = micKbps * 1000 / 800
                let micFrames = data.count / micFrame
                print(String(format: "mic:     %d frames (%.1f s of audio) received over %.1f s", micFrames, Double(micFrames) / 100, span))
                let decoder = try LC3Decoder(LC3Configuration(sampleRateHz: Int32(micRate), bitrate: Int32(micKbps * 1000)))
                var pcm = Data()
                for i in 0..<micFrames {
                    pcm.append(try decoder.decode(frameData: data.subdata(in: data.startIndex + i * micFrame..<data.startIndex + (i + 1) * micFrame)))
                }
                let file = URL(fileURLWithPath: "mic.wav")
                try RxAudio.toWavBytes(pcm, sampleRate: micRate, bitsPerSample: 16).write(to: file)
                print("         saved to \(file.path)")
            }
            msg.detachPrintResponseHandler()
            try await msg.stopFrameApp()
        } catch {
            if audioStarted { try? await msg.sendMessage(0x41, TxCode(value: 0)) }
            await msg.disconnect()
            throw error
        }
        await msg.disconnect()
    },
]

/// What audio_duplex_sprites' streams did, for its report.
@MainActor
final class DuplexStats {
    var sent = 0, writes = 0, images = 0, imageBytes = 0
    var longestGap = 0.0
    /// The least sound (s) queued ahead of the playback clock.
    var minLead: Double
    init(lead: Double) { minLead = lead }
}

extension Kit {
    /// Runs `work`, or fails after `seconds`.
    static func within<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); return nil }
            defer { group.cancelAll() }
            guard let value = try await group.next() ?? nil else { throw ExampleFailure.failed("timed out") }
            return value
        }
    }

    static func cgImage(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ExampleFailure.failed("not an image") }
        return image
    }

    /// A photo as a 256-wide 1-bit sprite, Floyd-Steinberg dithered (PIL's convert('1')).
    /// On Halo, the centre 256x256 of the photo.
    static func dithered(_ jpeg: Data, centerSquare: Int?) throws -> TxSprite {
        var image = try cgImage(jpeg)
        if let side = centerSquare, let crop = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2,
                                                                          width: side, height: side)) {
            image = crop
        }
        let width = 256, height = 256 * image.height / max(1, image.width)
        var gray = [UInt8](repeating: 0, count: width * height)
        gray.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var error = gray.map(Double.init)
        var pixels = Data(count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x, old = error[i], new = old < 128 ? 0.0 : 255.0
                pixels[i] = new > 0 ? 1 : 0
                let e = old - new
                if x + 1 < width { error[i + 1] += e * 7 / 16 }
                if y + 1 < height {
                    if x > 0 { error[i + width - 1] += e * 3 / 16 }
                    error[i + width] += e * 5 / 16
                    if x + 1 < width { error[i + width + 1] += e / 16 }
                }
            }
        }
        return TxSprite(width: width, height: height, numColors: 2, paletteData: Data([0, 0, 0, 255, 255, 255]), pixelData: pixels)
    }

    /// Square crops of the koala photo, panned a little each time and numbered, so every
    /// new image shows on the display (audio_duplex_sprites' make_images).
    static func koalaCrops(_ count: Int, size: Int = 128) throws -> [TxSprite] {
        let source = try cgImage(try image("koala.jpg"))
        let side = min(source.width, source.height)
        guard let square = source.cropping(to: CGRect(x: (source.width - side) / 2, y: (source.height - side) / 2,
                                                      width: side, height: side)) else { throw ExampleFailure.failed("crop") }
        let zoom = side * 8 / 10
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 12, nil)
        return try (0..<count).map { n in
            let x = (side - zoom) * n / max(1, count - 1)
            guard let crop = square.cropping(to: CGRect(x: x, y: 0, width: zoom, height: zoom)),
                  let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw ExampleFailure.failed("draw") }
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: size, height: size))
            let label = NSAttributedString(string: String(format: "%02d", n), attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 1, green: 1, blue: 0, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 4, y: CGFloat(size) - 4 - 10)
            CTLineDraw(CTLineCreateWithAttributedString(label), context)
            guard let drawn = context.makeImage() else { throw ExampleFailure.failed("draw") }
            return TxSprite.fromImage(drawn, maxPixels: size * size)
        }
    }
}
