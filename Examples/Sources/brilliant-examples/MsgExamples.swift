import BrilliantKit
import Foundation

// brilliant_msg/examples: a frame app on the glasses, typed messages both ways.

extension Kit {
    /// Connects, prints the header and battery/memory line, uploads `libs` and the
    /// frame app, starts it with prints shown, runs `body`, then stops the app and
    /// disconnects however it ends.
    ///
    /// `files` go up before the app, under their own names (the layout example's helpers).
    /// `prepare` runs before anything is uploaded, for a receiver that must be attached
    /// before the app starts.
    static func withFrameApp(_ options: Options, libs: [String], app: String, files: [String] = [],
                             prepare: ((BrilliantMsg) async throws -> Void)? = nil,
                             _ body: (BrilliantMsg) async throws -> Void) async throws {
        let msg = Kit.msg(options)
        let name = try await msg.connect(name: options.name)
        do {
            try await Kit.header(msg.ble, name)
            try await Kit.batteryAndMemory(msg.ble)
            try await msg.printShortText("Loading...")
            try await prepare?(msg)
            if !libs.isEmpty { try await msg.uploadStdLuaLibs(libs) }
            for file in files {
                try await msg.ble.uploadFile(try Kit.lua(file), framePath: (file as NSString).lastPathComponent)
            }
            try await msg.uploadFrameApp(try Kit.lua(app))
            msg.attachPrintResponseHandler { print($0.trimmingCharacters(in: .newlines)) }
            if ProcessInfo.processInfo.environment["EXAMPLES_DEBUG"] != nil {
                // Every message from the glasses, by code and size.
                msg.registerDataResponseHandler(msg, codes: Array(0...255)) { print("<- 0x\(String(format: "%02x", $0.first ?? 0)) \($0.count) bytes") }
            }
            try await msg.startFrameApp()
            try await body(msg)
            msg.detachPrintResponseHandler()
            try await msg.stopFrameApp()
        } catch {
            await msg.disconnect()
            throw error
        }
        await msg.disconnect()
    }

    static func sendImageSpriteBlock(_ msg: BrilliantMsg, _ block: TxImageSpriteBlock) async throws {
        try await msg.sendMessage(0x20, block)
        for line in block.spriteLines { try await msg.sendMessage(0x20, line) }
    }
}

@MainActor
let msgExamples: [String: Example] = [
    "plain_text": Example(summary: "Display a sequence of text strings on the device display using TxPlainText messages.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "plain_text"], app: "plain_text_frame_app.lua") { msg in
            try await msg.sendMessage(0x0a, TxPlainText(text: "Ken", x: 150, y: 50, paletteOffset: 1))
            try await Kit.sleep(1)
            try await msg.sendMessage(0x0a, TxPlainText(text: "Vega\nSagat\nBalrog", x: 150, y: 50, paletteOffset: 4))
            try await Kit.sleep(2)
            try await msg.sendMessage(0x0a, TxPlainText(text: "Chun-Li\nRyu\nGuile", x: 100, y: 100, paletteOffset: 7))
            try await Kit.sleep(2)
        }
    },

    "code_value": Example(summary: "Send single-byte TxCode control messages; the frame app prints each value.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "code"], app: "code_frame_app.lua") { msg in
            for value in 1..<10 {
                try await msg.sendMessage(0x42, TxCode(value: value))
                try await Kit.sleep(1)
            }
        }
    },

    "compress_decompress": Example(summary: "Send LZ4 data; the device decompresses it with frame.compression and prints it back.") { options in
        let ble = Kit.ble(options)
        let name = try await ble.connect(name: options.name)
        do {
            try await Kit.header(ble, name)
            let app = """
                function decomp_func(data)
                    print(data)
                end
                frame.compression.process_function(decomp_func)
                function ble_func(data)
                    frame.compression.decompress(data, 1024)
                end
                frame.bluetooth.receive_callback(ble_func)
                """
            try await ble.uploadFileFromString(app, framePath: "frame_app.lua")
            _ = try await ble.sendLua("require('frame_app');print(0)", awaitPrint: true)
            let original = Data(String(repeating: "B", count: 100).utf8)
            let compressed = LZ4.compressFrame(original)
            print("Original bytes: \(original.count)")
            print("Compressed bytes: \(compressed.count): (\(compressed.map { String(format: "%02x", $0) }.joined()))")
            var printed: [String] = []
            ble.printResponseHandler = { print($0, terminator: $0.hasSuffix("\n") ? "" : "\n"); printed.append($0) }
            try await ble.sendData(compressed)
            try await Kit.sleep(1)
            try await Task.sleep(for: .milliseconds(300))
            guard printed.contains(where: { $0.hasPrefix(String(repeating: "B", count: 100)) }) else { throw ExampleFailure.failed("nothing came back") }
        } catch {
            await ble.disconnect()
            throw error
        }
        await ble.disconnect()
    },

    "multi_tap": Example(summary: "Subscribe to multi-tap events from the device (RxTap) and print the tap counts.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "code", "tap"], app: "tap_frame_app.lua") { msg in
            let taps = RxTap().attach(msg)
            try await msg.sendMessage(0x10, TxCode(value: 1))
            let count = Int(options.arguments.first ?? "") ?? 9
            for _ in 0..<count {
                let tapCount = try await Kit.next(taps, timeout: 10)
                print("\(tapCount)-tap received")
            }
            try await msg.sendMessage(0x10, TxCode(value: 0))
        }
    },

    "imu": Example(summary: "Subscribe to IMU updates (RxIMU) and print pitch, roll and raw compass values.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "code", "imu"], app: "imu_frame_app.lua") { msg in
            let reader = RxIMU(smoothingSamples: 5)
            let updates = reader.attach(msg)
            try await msg.sendMessage(0x40, TxCode(value: 1))
            let count = Int(options.arguments.first ?? "") ?? 99
            for _ in 0..<count {
                let update = try await Kit.next(updates, timeout: 10)
                print(String(format: "pitch: %.2f roll: %.2f compass: ", update.pitch, update.roll) + "\(update.compass)")
            }
            try await msg.sendMessage(0x40, TxCode(value: 0))
            reader.detach(msg)
        }
    },

    "imu_heading": Example(summary: "Live compass heading from a saved calibration (imu_heading.py, without --set-north).") { options in
        // imu_heading [calibration.json] [readings]
        let file = options.arguments.first { $0.hasSuffix(".json") }
        let cal = try file.map { try MagCalibration.load(from: URL(fileURLWithPath: $0)) } ?? MagCalibration()
        let noAlignment = MagCalibration(offset: cal.offset, matrix: MagCalibration.identity,
                                         headingOffsetDeg: cal.headingOffsetDeg, fieldUT: cal.fieldUT)
        let readings = Int(options.arguments.first { Int($0) != nil } ?? "") ?? 50
        let read = "local r=frame.imu.raw() "
            + "print(tostring(r.accelerometer.x)..' '..tostring(r.accelerometer.y)..' '..tostring(r.accelerometer.z)"
            + "..' '..tostring(r.compass.x)..' '..tostring(r.compass.y)..' '..tostring(r.compass.z))"
        try await Kit.withBle(options, header: false) { ble, name in
            print("Connected to \(name) — heading uses \(file ?? "built-in default alignment (no hard-iron; run imu_calibrate.py for a per-unit fix)").")
            var shown = 0, unreadable = 0
            while shown < readings {
                let line = try await Kit.lua(ble, read).trimmed
                let v = line.split(separator: " ").compactMap { Double($0) }
                guard v.count == 6 else {
                    unreadable += 1
                    if unreadable == 20 { throw ExampleFailure.failed("the glasses keep answering: \(line)") }
                    try await Kit.sleep(0.1)
                    continue
                }
                // native -> host frame (matches imu.lua): accel(-z,y,x), compass(x,z,-y)
                let accel = Vector3(-v[2], v[1], v[0]), compass = Vector3(v[3], v[5], -v[4])
                let h = cal.heading(mag: compass, accel: accel), h0 = noAlignment.heading(mag: compass, accel: accel)
                print(String(format: "with-align: %6.1f° %@   |   hard-iron-only: %6.1f° %@",
                             h, Heading.degreesToCardinal(h), h0, Heading.degreesToCardinal(h0)))
                shown += 1
                try await Kit.sleep(0.1)
            }
        }
    },

    "sound_effects": Example(summary: "Halo-only: play the firmware's sfxr presets with the custom TxSoundEffect message.") { options in
        guard try await Kit.isHalo(options, otherwise: "Speaker is a Halo-only feature") else { return }
        try await Kit.withFrameApp(options, libs: ["data"], app: "sound_effects_frame_app.lua") { msg in
            for effect in SoundEffect.allCases {
                let seed = UInt32.random(in: .min ... .max)
                print("Playing \(effect.rawValue) (\(seed))")
                try await msg.sendMessage(TxSoundEffect.code, TxSoundEffect(effect: effect.rawValue, seed: seed))
                try await Kit.sleep(1.2)
            }
            print("Playing the same jump sound twice")
            for _ in 0..<2 {
                try await msg.sendMessage(TxSoundEffect.code, TxSoundEffect(effect: "jump", seed: 123456))
                try await Kit.sleep(1.2)
            }
        }
    },

    "camera": Example(summary: "Take a photo (TxCaptureSettings/RxPhoto) and save it as a JPEG.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "camera"], app: "camera_frame_app.lua") { msg in
            let photos = try RxPhoto(upright: msg.ble.type == .frame).attach(msg)
            print("Letting autoexposure loop run for 5 seconds to settle")
            try await Kit.sleep(5)
            print("Capturing a photo")
            try await msg.sendMessage(0x0d, TxCaptureSettings(resolution: 640))
            let jpeg = try await Kit.next(photos, timeout: 10)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("brilliant_photo.jpg")
            try jpeg.write(to: file)
            print("Photo (\(jpeg.count) bytes) saved to: \(file.path)")
        }
    },

    "camera_sprite": Example(summary: "Take a photo and show it back on the display as a progressive TxImageSpriteBlock.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "camera", "image_sprite_block"],
                                   app: "camera_image_sprite_block_frame_app.lua") { msg in
            let photos = try RxPhoto(upright: msg.ble.type == .frame).attach(msg)
            let resolution = msg.ble.type == .frame ? 720 : 640
            try await msg.sendMessage(0x0d, TxCaptureSettings(resolution: resolution, qualityIndex: 0))
            let jpeg = try await Kit.next(photos, timeout: 10)
            let sprite = try TxSprite.fromImageBytes(jpeg, maxPixels: 64000)
            try await Kit.sendImageSpriteBlock(msg, TxImageSpriteBlock(image: sprite, spriteLineHeight: 20))
            try await Kit.sleep(5)
        }
    },

    "sprite_ind_png": Example(summary: "Display 1-, 2- and 4-bit indexed PNG images using TxSprite messages.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "sprite"], app: "sprite_frame_app.lua") { msg in
            for image in ["logo_1bit.png", "street_2bit.png", "hotdog_4bit.png"] {
                try await msg.sendMessage(0x20, try TxSprite.fromIndexedPngBytes(try Kit.image(image)))
                try await Kit.sleep(5)
            }
        }
    },

    "compressed_sprite_ind_png": Example(summary: "Display indexed PNGs as LZ4-compressed TxSprite slices in a TxImageSpriteBlock.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "image_sprite_block"], app: "compressed_prog_sprite_frame_app.lua") { msg in
            for image in ["logo_1bit.png", "street_2bit.png", "hotdog_4bit.png"] {
                let sprite = try TxSprite.fromIndexedPngBytes(try Kit.image(image), compress: true)
                try await Kit.sendImageSpriteBlock(msg, TxImageSpriteBlock(image: sprite))
            }
            try await Kit.sleep(5)
        }
    },

    "sprite_jpg": Example(summary: "Display a JPEG, quantized by TxSprite to 16 colors and resized to fit.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "sprite"], app: "sprite_frame_app.lua") { msg in
            try await msg.sendMessage(0x20, try TxSprite.fromImageBytes(try Kit.image("koala.jpg")))
            try await Kit.sleep(5)
        }
    },

    "prog_sprite_jpg": Example(summary: "Display a JPEG progressively, slice by slice, as a TxImageSpriteBlock.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "image_sprite_block"], app: "prog_sprite_frame_app.lua") { msg in
            let sprite = try TxSprite.fromImageBytes(try Kit.image("koala.jpg"), maxPixels: 64000)
            try await Kit.sendImageSpriteBlock(msg, TxImageSpriteBlock(image: sprite, spriteLineHeight: 20))
            try await Kit.sleep(5)
        }
    },

    "sprite_move": Example(summary: "Send a 1-bit PNG sprite once, then move it with TxSpriteCoords and TxCode draw messages.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "code", "sprite", "sprite_coords"], app: "sprite_game_app.lua") { msg in
            try await msg.sendMessage(0x20, try TxSprite.fromIndexedPngBytes(try Kit.image("rings_1bit.png")))
            for _ in 0..<10 {
                try await msg.sendMessage(0x40, TxSpriteCoords(code: 0x20, x: Int.random(in: 1...120), y: Int.random(in: 1...40)))
                try await msg.sendMessage(0x50, TxCode())
                try await Kit.sleep(1)
            }
        }
    },

    "text_sprite_block": Example(summary: "Display rasterized multilingual text, right-to-left scripts included, with TxTextSpriteBlock.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "code", "text_sprite_block"], app: "text_sprite_block_frame_app.lua") { msg in
            // The Python example names Noto font files; here the Mac's own fonts with those scripts.
            let texts: [(String, Int, Int, String?, Double)] = [
                ("Hello, friend!\nこんにちは、友人！\n朋友你好！\nПривет, друг!\n안녕, 친구!", 4, 20, "Hiragino Sans", 5),
                ("שלום, חבר!", 1, 20, "Arial Hebrew", 2),
                ("مرحبا يا صديق", 1, 18, "Geeza Pro", 2),
            ]
            for (text, lines, size, font, wait) in texts {
                let block = TxTextSpriteBlock(width: 256, lineHeight: 30, fontSize: size, maxDisplayLines: lines, fontFamily: font)
                let sprites = block.createTextSprites(text)
                try await msg.sendMessage(0x20, block)
                for sprite in sprites {
                    try await msg.sendMessage(0x20, sprite)
                    try await Kit.sleep(0.5)
                }
                try await Kit.sleep(wait)
                try await msg.sendMessage(0x21, TxCode())
            }
        }
    },

    "audio_clip": Example(summary: "Record a 5-second clip from the device microphone (RxAudio) and save it as a WAV file.") { options in
        try await Kit.withFrameApp(options, libs: ["data", "code", "audio"], app: "audio_frame_app.lua") { msg in
            let clips = RxAudio().attach(msg)
            try await msg.sendMessage(0x30, TxCode(value: 1))
            try await Kit.sleep(5)
            try await msg.sendMessage(0x30, TxCode(value: 0))
            guard let samples = try await Kit.next(clips, timeout: 10), !samples.isEmpty else { throw ExampleFailure.failed("no audio") }
            let wav = RxAudio.toWavBytes(samples, sampleRate: 8000, bitsPerSample: 16)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("frame_audio.wav")
            try wav.write(to: file)
            print("WAV file saved to: \(file.path) (\(samples.count) bytes of audio)")
        }
    },
]
