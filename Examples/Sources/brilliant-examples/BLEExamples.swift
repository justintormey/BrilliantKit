import BrilliantKit
import Foundation

// brilliant_ble/examples: Lua straight to the glasses' command line, files, signals.

extension Kit {
    /// Connects, runs `body`, and disconnects however it ends (the examples' try/finally).
    static func withBle(_ options: Options, header: Bool = true,
                        _ body: (BrilliantBle, String) async throws -> Void) async throws {
        let ble = Kit.ble(options)
        let name = try await ble.connect(name: options.name)
        do {
            if header { try await Kit.header(ble, name) }
            try await body(ble, name)
        } catch {
            await ble.disconnect()
            throw error
        }
        await ble.disconnect()
    }
}

/// halo_bitmap.py's default palette.
let haloDefaultPalette: [(Int, Int, Int)] = [
    (0, 0, 0), (255, 255, 255), (128, 128, 128), (255, 0, 0), (255, 192, 203), (101, 67, 33), (150, 75, 0),
    (255, 165, 0), (255, 255, 0), (0, 100, 0), (0, 255, 0), (144, 238, 144), (25, 25, 112), (0, 0, 205),
    (135, 206, 235), (240, 248, 255),
]

private enum BitmapStep {
    case lua(String), palette(String), restoreDefaultPalette, sleep(Double)
}

@MainActor
let bleExamples: [String: Example] = [
    "hello_world": Example(summary: "Print 'Hello' on the device display (Halo or Frame).") { options in
        try await Kit.withBle(options) { ble, _ in
            _ = try await ble.sendLua("frame.display.power_save(false);print(0)", awaitPrint: true)
            if ble.type == .halo {
                _ = try await ble.sendLua("frame.display.clear();print(0)", awaitPrint: true)
                _ = try await ble.sendLua("frame.display.text('Hello, Halo!', 50, 50);print(0)", awaitPrint: true)
            } else {
                _ = try await ble.sendLua("frame.display.text('Hello, Frame!', 1, 1);frame.display.show();print(0)", awaitPrint: true)
            }
            print("'Hello' sent")
            try await Kit.sleep(3)
        }
    },

    "echo": Example(summary: "Send Lua snippets to the device REPL and print the results.") { options in
        try await Kit.withBle(options) { ble, _ in
            ble.printResponseHandler = { print($0, terminator: $0.hasSuffix("\n") ? "" : "\n") }
            print("Sending Lua commands to print literals and computed expressions...")
            _ = try await ble.sendLua("print(123)", awaitPrint: true)
            _ = try await ble.sendLua("print('echo!')", awaitPrint: true)
            _ = try await ble.sendLua("print(5*5*5)", awaitPrint: true)
            print("Printing some API values...")
            _ = try await ble.sendLua("print(frame.HARDWARE_VERSION)", awaitPrint: true)
            _ = try await ble.sendLua("print(frame.battery_level())", awaitPrint: true)
            print("Printing memory usage...")
            _ = try await ble.sendLua("print(collectgarbage('count'))", awaitPrint: true)
            print("Multiple statements in one sendLua() are ok...")
            _ = try await ble.sendLua("my_var = 2^8; print(my_var)", awaitPrint: true)
            print("Lua expressions can be sent with sendLua() and the printed result received as a return value...")
            let exponent = 10
            let response = try await ble.sendLua("my_var = 2^\(exponent); print(my_var)", awaitPrint: true)
            print("Answer was: \(response.trimmed)")
            print("Defining a global Lua function to compute Fibonacci numbers...")
            _ = try await ble.sendLua("fib=setmetatable({[0]=0,[1]=1},{__index=function(t,n) t[n]=t[n-1]+t[n-2]; return t[n] end});print(0)", awaitPrint: true)
            let fibNumber = 20
            let fibAnswer = try await ble.sendLua("print(fib[\(fibNumber)])", awaitPrint: true)
            print("Fibonacci number \(fibNumber) is: \(fibAnswer.trimmed)")
            guard fibAnswer.trimmed == "6765" else { throw ExampleFailure.failed("fib[20] was \(fibAnswer.trimmed)") }
        }
    },

    "tap": Example(summary: "Register a tap callback on the device and print a message each time it is tapped.") { options in
        try await Kit.withBle(options) { ble, _ in
            ble.printResponseHandler = { print($0, terminator: $0.hasSuffix("\n") ? "" : "\n") }
            _ = try await ble.sendLua("frame.imu.tap_callback(function()print('Tap detected!')end)print(0)", awaitPrint: true)
            try await Kit.sleep(20)
        }
    },

    "custom_lua_functions": Example(summary: "Upload a Lua file of helper functions to the device and call them over BLE.") { options in
        try await Kit.withBle(options) { ble, _ in
            ble.printResponseHandler = nil
            try await ble.uploadFile(try Kit.lua("fibonacci.lua"), framePath: "fibonacci.lua")
            _ = try await ble.sendLua("require('fibonacci');print(0)", awaitPrint: true)
            let fibNumber = 20
            let response = try await ble.sendLua("print('Fibonacci(\(fibNumber)) = ' .. fibonacci(\(fibNumber)))", awaitPrint: true)
            print(response.trimmed)
            guard response.trimmed == "Fibonacci(20) = 6765" else { throw ExampleFailure.failed("got \(response.trimmed)") }
        }
    },

    "decompression": Example(summary: "Send compressed data to the device and decompress it on-device with frame.compression.") { options in
        try await Kit.withBle(options) { ble, _ in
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
            // The example's own LZ4 frame, byte for byte.
            let compressed = Data(hex: "04224d186440a76f000000f53d48656c6c6f2120492077617320736f6d6520636f6d7072657373656420646174612e20496e207468697320636173652c20737472696e6773206172656e277420706172746963756c61726c793b00f10169626c652c20627574207370726974654900a020776f756c642062652e000000005fd0a347")
            var printed: [String] = []
            ble.printResponseHandler = { print($0, terminator: $0.hasSuffix("\n") ? "" : "\n"); printed.append($0) }
            try await ble.sendData(compressed)
            try await Task.sleep(for: .seconds(1))
            guard printed.contains(where: { $0.hasPrefix("Hello! I was some compressed data.") }) else {
                throw ExampleFailure.failed("the text did not come back")
            }
        }
    },

    "callback_error": Example(summary: "Show how Lua errors raised inside tap/data callbacks behave, and how to catch them with pcall.") { options in
        try await Kit.withBle(options) { ble, _ in
            ble.printResponseHandler = { print($0, terminator: $0.hasSuffix("\n") ? "" : "\n") }
            print("Setting up tap callback with error...")
            _ = try await ble.sendLua("frame.imu.tap_callback(function()print('tap')error('error in tap handler!')print('after error')end)print(0)", awaitPrint: true)
            try await Kit.sleep(10)
            print("Setting up data callback with error...")
            _ = try await ble.sendLua("frame.bluetooth.receive_callback(function()print('data')error('error in data handler!')print('after error')end)print(0)", awaitPrint: true)
            try await Kit.sleep(1)
            try await ble.sendData(Data("Hello!".utf8))
            try await Kit.sleep(1)
            try await ble.sendData(Data("Hello Again!".utf8))
            try await Kit.sleep(1)
            print("Setting up data callback with error and pcall/print...")
            _ = try await ble.sendLua("frame.bluetooth.receive_callback(function()print(0) rc,err=pcall(error, 'data error') if rc==false then print(err) end print('after error')end)print(0)", awaitPrint: true)
            try await Kit.sleep(1)
            try await ble.sendData(Data("Hello!".utf8))
            try await Kit.sleep(1)
        }
    },

    "hello_noa": Example(summary: "Draw 'NOA' on the display, using a custom-palette bitmap on Halo and text on Frame.") { options in
        try await Kit.withBle(options) { ble, _ in
            if ble.type == .halo {
                _ = try await ble.sendLua("frame.display.power_save(false);frame.display.brightness(25);print(0)", awaitPrint: true)
                _ = try await ble.sendLua("frame.display.clear();print(0)", awaitPrint: true)
                let cols = [0x000000, 0x61A4EA, 0x72B5F9, 0x9FCBFF, 0xECF3FF]
                for i in 0..<4 {
                    _ = try await ble.sendLua("frame.display.text('NOA', 110, \(30 - i), \(cols[i + 1]));print(0)", awaitPrint: true)
                }
                let n = [0b11000110, 0b11100110, 0b11110110, 0b11011110, 0b11001110, 0b11000110]
                let o = [0b01111100, 0b11000110, 0b11000110, 0b11000110, 0b11000110, 0b01111100]
                let a = [0b01111100, 0b11000110, 0b11000110, 0b11111110, 0b11000110, 0b11000110]
                let bitmap = (0..<6).flatMap { [n[$0], o[$0], a[$0]] }
                let bitmapString = bitmap.map { String(format: "\\x%02X", $0) }.joined()
                print("bitmap: \(bitmapString)")
                let paletteString = cols.map { String(format: "\\x%02X\\x%02X\\x%02X", ($0 >> 16) & 0xFF, ($0 >> 8) & 0xFF, $0 & 0xFF) }.joined()
                print("palette: \(paletteString)")
                for i in 0..<4 {
                    try await Kit.lua(ble, "frame.display.bitmap(9, \(46 + 40 - i * 10), 24, 2, \(i), '\(bitmapString)', {x_scale=10, y_scale=10, palette_data='\(paletteString)'});print(0)", awaitPrint: true)
                }
                print("'NOA' sent in text and bitmap with a custom palette")
            } else {
                _ = try await ble.sendLua("frame.display.text('Hello, Frame!', 1, 1);frame.display.show();print(0)", awaitPrint: true)
                print("'Hello, Frame!' sent")
            }
            try await Kit.sleep(5)
            if ble.type == .halo {
                _ = try await ble.sendLua("frame.display.clear();print(0)", awaitPrint: true)
            } else {
                _ = try await ble.sendLua("frame.display.text(' ', 1, 1);frame.display.show();print(0)", awaitPrint: true)
            }
        }
    },

    "halo_bitmap": Example(summary: "Halo-only: assign a custom display palette and draw indexed bitmaps with frame.display.bitmap().") { options in
        try await Kit.withBle(options) { ble, _ in
            guard ble.type == .halo else { return print("This script is for Halo only") }
            let steps: [BitmapStep] = [
            .lua("frame.display.power_save(false);frame.display.brightness(25);frame.display.clear();print(0)"),
            .lua("print(frame.battery_level() .. \" / \" .. collectgarbage(\"count\"))"),
            .lua("frame.display.text('Hello, Halo!', 50, 50);print(0)"),
            .lua("frame.display.bitmap(20, 20, 240, 16, 0, string.rep('\\x10', 4800))print(0)"),
            .lua("frame.display.bitmap(50, 50, 200, 2, 0, string.rep('\\x77', 2000))print(0)"),
            .lua("frame.display.bitmap(60, 70, 100, 2, 0, string.rep('\\x55', 100))print(0)"),
            .lua("frame.display.bitmap(70, 90, 100, 2, 0, string.rep('\\xff\\x00\\xff', 100))print(0)"),
            .lua("frame.display.bitmap(80, 120, 8, 2, 0, string.rep('\\x55\\xAA', 4), {x_scale=20, y_scale=20})print(0)"),
            .sleep(2),
            .lua("frame.display.clear();print(0)"),
            .lua("frame.display.bitmap(48, 48, 48, 0, 0, string.rep('\\xFF\\x00\\x00\\xFF\\x00\\x00\\xFF\\x00\\x00', 800))print(0)"),
            .lua("frame.display.bitmap(96, 48, 48, 0, 0, string.rep('\\x00\\xFF\\x00\\x00\\xFF\\x00\\x00\\xFF\\x00', 800))print(0)"),
            .lua("frame.display.bitmap(144, 48, 48, 0, 0, string.rep('\\x00\\x00\\xFF\\x00\\x00\\xFF\\x00\\x00\\xFF', 800))print(0)"),
            .lua("frame.display.bitmap(48, 164, 24, 2, 0, string.rep('\\x0F', 3), {palette_data='\\x00\\x00\\x00\\x00\\x00\\xFF', x_scale=8, y_scale=8})print(0)"),
            .lua("frame.display.bitmap(48, 180, 24, 4, 0, string.rep('\\x1B', 6), {palette_data='\\x00\\x00\\x00\\xFF\\x00\\x00\\x00\\xFF\\x00\\x00\\x00\\xFF', x_scale=8, y_scale=8})print(0)"),
            .lua("frame.display.bitmap(48, 196, 24, 16, 0, string.rep('\\x01\\x23\\x45\\x67\\x89\\xAB\\xCD\\xEF\\x01\\x23\\x45\\x67', 1), {palette_data='\\x00\\x00\\x00'..string.rep('\\xFF\\x00\\x00\\x00\\xFF\\x00\\x00\\x00\\xFF',5), x_scale=8, y_scale=8})print(0)"),
            .sleep(2),
            .lua("frame.display.clear();print(0)"),
            .palette("0000000000ff"),
            .lua("frame.display.bitmap(48, 64, 24, 2, 0, string.rep('\\x0F', 3), {x_scale=8, y_scale=8})print(0)"),
            .palette("000000ff000000ff000000ff"),
            .lua("frame.display.bitmap(48, 80, 24, 4, 0, string.rep('\\x1B', 6), {x_scale=8, y_scale=8})print(0)"),
            .palette("000000ff000000ff000000ffff000000ff000000ffff000000ff000000ffff000000ff000000ffff000000ff000000ff"),
            .lua("frame.display.bitmap(48, 96, 24, 16, 0, string.rep('\\x01\\x23\\x45\\x67\\x89\\xAB\\xCD\\xEF\\x01\\x23\\x45\\x67', 1), {x_scale=8, y_scale=8})print(0)"),
            .sleep(2),
            .restoreDefaultPalette,
            .lua("frame.display.clear();print(0)"),
            .lua("frame.display.bitmap(48, 96, 24, 16, 0, string.rep('\\x01\\x23\\x45\\x67\\x89\\xAB\\xCD\\xEF\\x01\\x23\\x45\\x67', 1), {x_scale=8, y_scale=8})print(0)"),
            .sleep(5),
            .lua("frame.display.clear();print(0)"),
            ]
            for step in steps {
                switch step {
                case .lua(let lua):
                    let reply = try await Kit.lua(ble, lua)
                    if lua.contains("collectgarbage") { print("Battery Level/Memory used: \(reply.trimmed)") }
                case .palette(let hex):
                    let rgb = [UInt8](Data(hex: hex))
                    for i in stride(from: 0, to: rgb.count - 2, by: 3) {
                        _ = try await ble.sendLua("frame.display.assign_color(\(i / 3),\(rgb[i]),\(rgb[i + 1]),\(rgb[i + 2]))print(0)", awaitPrint: true)
                    }
                case .restoreDefaultPalette:
                    for (i, (r, g, b)) in haloDefaultPalette.enumerated() {
                        _ = try await ble.sendLua("frame.display.assign_color(\(i),\(r),\(g),\(b));print(0)", awaitPrint: true)
                    }
                    print("Default palette set.")
                case .sleep(let seconds):
                    try await Kit.sleep(seconds)
                }
            }
        }
    },

    "animated_drawing": Example(summary: "Halo-only: upload and run a small animated drawing Lua app on the display.") { options in
        try await Kit.withBle(options) { ble, _ in
            guard ble.type == .halo else { return print("animated_drawing example is Halo-only") }
            _ = try await ble.sendLua("frame.display.power_save(false);frame.display.brightness(25);print(0)", awaitPrint: true)
            try await ble.uploadFile(try Kit.lua("animated_drawing.lua"), framePath: "animated_drawing.lua")
            ble.printResponseHandler = { print($0, terminator: $0.hasSuffix("\n") ? "" : "\n") }
            print("Starting animation")
            _ = try await ble.sendLua("require('animated_drawing')", awaitPrint: false)
            try await Kit.sleep(15)
            print("Stopping animation")
            try await ble.sendBreakSignal()
        }
    },

    "halo_ancs_notifications": Example(summary: "Halo-only: install an iOS notification display app (ANCS) as main.lua.") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            guard ble.type == .halo else { return print("halo_ancs_notifications example is Halo-only") }
            try await ble.sendBreakSignal()
            try await Kit.header(ble, name)
            print(try await ble.sendLua("print(frame.ancs ~= nil and 'ancs-ok' or 'ancs-missing')", awaitPrint: true).trimmed)
            print("Uploading ancs_notifications.lua as main.lua")
            try await ble.uploadFile(try Kit.lua("ancs_notifications.lua"), framePath: "main.lua")
            try await ble.sendResetSignal()
            print()
            print("Installed. Now connect the Halo from your iPhone (paired/bonded):")
            print("its notifications will appear on the display. Run send_remove to take it off again.")
        }
    },

    "clear_display": Example(summary: "Clear the device display (blank the screen) on a Halo or Frame.") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            try await ble.sendBreakSignal()
            try await Kit.header(ble, name)
            _ = try await ble.sendLua("frame.display.power_save(false);print(0)", awaitPrint: true)
            if ble.type == .halo {
                _ = try await ble.sendLua("frame.display.clear();print(0)", awaitPrint: true)
            } else {
                _ = try await ble.sendLua("frame.display.text('', 1, 1);frame.display.show();print(0)", awaitPrint: true)
            }
            print("Display cleared")
        }
    },

    "reset_palette": Example(summary: "Restore the device display colour palette to the firmware defaults (Halo or Frame).") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            ble.printResponseHandler = nil
            try await ble.sendBreakSignal()
            try await Kit.header(ble, name)
            if ble.type == .frame {
                let ycbcr: [(String, Int, Int, Int)] = [
                    ("VOID", 0, 4, 4), ("WHITE", 15, 4, 4), ("GREY", 7, 4, 4), ("RED", 5, 3, 6), ("PINK", 9, 3, 5),
                    ("DARKBROWN", 2, 2, 5), ("BROWN", 4, 2, 5), ("ORANGE", 9, 2, 5), ("YELLOW", 13, 2, 4),
                    ("DARKGREEN", 4, 4, 3), ("GREEN", 6, 2, 3), ("LIGHTGREEN", 10, 1, 3), ("NIGHTBLUE", 1, 5, 2),
                    ("SEABLUE", 4, 5, 2), ("SKYBLUE", 8, 5, 2), ("CLOUDBLUE", 13, 4, 3),
                ]
                for (name, y, cb, cr) in ycbcr {
                    _ = try await ble.sendLua("frame.display.assign_color_ycbcr('\(name)', \(y), \(cb), \(cr));print(0)", awaitPrint: true)
                }
            } else {
                for (i, (r, g, b)) in haloDefaultPalette.enumerated() {
                    _ = try await ble.sendLua("frame.display.assign_color(\(i), \(r), \(g), \(b));print(0)", awaitPrint: true)
                }
            }
            print("Default palette set.")
        }
    },

    "send_break": Example(summary: "Send a break signal to stop any running Lua app so the device is ready for REPL commands.") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            try await ble.sendBreakSignal()
            try await Kit.header(ble, name)
            print("Break sent")
        }
    },

    "send_reset": Example(summary: "Soft-reset the device (restart the Lua VM).") { options in
        try await Kit.withBle(options) { ble, _ in
            try await ble.sendResetSignal()
            print("Reset sent")
        }
    },

    "send_remove": Example(summary: "Halo-only: remove main.lua from the device so it stops auto-running an installed app.") { options in
        try await Kit.withBle(options) { ble, _ in
            if ble.type == .halo {
                try await ble.sendRemoveSignal()
                print("Remove sent")
            } else {
                print("This script is intended for the Halo device only.")
            }
        }
    },

    "stay_awake_true": Example(summary: "Keep the device awake even in the charging cradle (useful during development).") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            try await ble.sendBreakSignal()
            try await Kit.header(ble, name)
            _ = try await ble.sendLua("frame.stay_awake(true);print(0)", awaitPrint: true)
            print(ble.type == .halo ? "Halo will stay awake"
                  : "Frame will stay awake - even in the charging cradle - until frame.stay_awake(false)")
        }
    },

    "stay_awake_false": Example(summary: "Restore normal sleep behaviour and put the device to sleep now.") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            try await ble.sendBreakSignal()
            try await Kit.header(ble, name)
            if ble.type == .frame {
                _ = try await ble.sendLua("frame.stay_awake(false);print(0)", awaitPrint: true)
                print("Frame will switch off when placed in the charging cradle, and will be put to sleep now (tap to wake)")
            } else {
                print("Halo will sleep now")
            }
            _ = try await ble.sendLua("frame.sleep()", awaitPrint: false)
        }
    },

    "halo_standby": Example(summary: "Put a Halo into standby (low-power sleep), then disconnect.") { options in
        try await Kit.withBle(options, header: false) { ble, _ in
            try await ble.sendBreakSignal()
            guard ble.type == .halo else { return print("standby() is a Halo-only feature") }
            _ = try await ble.sendLua("frame.standby()", awaitPrint: false)
            print("Halo put into Standby mode (wakes on AAD, tap, bluetooth, button)")
            try await Kit.sleep(1)
        }
    },

    "halo_fetch_logs": Example(summary: "Print the log files a Halo keeps, on firmware built with logging (frame.log).") { options in
        try await Kit.withBle(options, header: false) { ble, name in
            print("# connected to \(name)")
            do {
                // Stop the running app, to have the Lua prompt to ourselves.
                try await ble.sendBreakSignal()
                try await Kit.sleep(0.3)
                try await printLogs(ble)
            } catch {
                // The app was stopped: start it again before the error ends the example.
                if ble.isConnected { try? await ble.sendResetSignal() }
                throw error
            }
            print("\n# restarting main.lua")
            try await ble.sendResetSignal()
        }
    },

    "ota_flash": Example(summary: "Flash signed app firmware to a Halo over the BLE SMP (MCUmgr) OTA service.",
                         realGlassesOnly: true) { options in
        // ota_flash <zephyr.signed.bin> [--yes] [--dangerously-auto-confirm]
        guard let path = options.arguments.first(where: { !$0.hasPrefix("--") }) else {
            throw ExampleFailure.failed("give the signed image: ota_flash zephyr.signed.bin")
        }
        let confirm = options.arguments.contains("--dangerously-auto-confirm")
        let image = try Data(contentsOf: URL(fileURLWithPath: path))
        try await Kit.withBle(options, header: false) { ble, name in
            print("Connected to \(name)")
            if !options.arguments.contains("--yes") {
                print("Flash \(path) to '\(name)'? [y/N] ", terminator: "")
                guard readLine()?.lowercased() == "y" else { return print("Aborted. No firmware was written.") }
            }
            let hash = try await ble.otaFlashFirmware(image, progress: { sent, total in
                print("\rUploaded \(sent)/\(total) bytes (\(sent * 100 / total)%)", terminator: "")
                fflush(stdout)
            }, confirm: confirm)
            print("\nFlashed image with MCUboot hash \(hash.map { String(format: "%02x", $0) }.joined())")
            if !confirm {
                print("Image marked for test boot: after checking the new firmware, reconnect and call otaConfirm() to keep it.")
            }
            print("Device is rebooting...")
        }
    },
]

/// halo_fetch_logs.py's middle: list the files, then print each one in pieces that fit a reply.
/// Released firmware usually has no frame.log.
@MainActor
private func printLogs(_ ble: BrilliantBle) async throws {
    guard try await ble.sendLua("print(frame.log ~= nil)", awaitPrint: true, timeout: .seconds(10)).trimmed == "true" else {
        return print("# this device does not support frame.log - nothing to fetch")
    }
    let files = try await ble.sendLua(
        "local t={} for _,f in ipairs(frame.log.list()) do t[#t+1]=f.name..\":\"..f.size end print(table.concat(t,\",\"))",
        awaitPrint: true, timeout: .seconds(10)).trimmed
    print("# log files: \(files)")
    let chunk = 180
    for entry in files.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !entry.isEmpty {
        print("\n===== \(entry) =====")
        let file = entry.prefix { $0 != ":" && $0 != " " }
        // Load the file into a global, then print it a piece at a time.
        let reply = try await ble.sendLua("__l = frame.log.read(\"\(file)\") print(#__l)", awaitPrint: true, timeout: .seconds(15)).trimmed
        guard let size = Int(reply) else { throw ExampleFailure.failed("reading \(file) answered: \(reply)") }
        for start in stride(from: 1, through: size, by: chunk) {
            let piece = try await ble.sendLua("print(string.sub(__l,\(start),\(start + chunk - 1)))", awaitPrint: true, timeout: .seconds(10))
            // A reply longer than the piece asked for ends with a line break that is not the file's.
            let added = (piece ?? "").utf8.count > min(chunk, size - start + 1) && piece?.last == "\n"
            print((piece ?? "").dropLast(added ? 1 : 0), terminator: "")
        }
        _ = try await ble.sendLua("__l = nil print(1)", awaitPrint: true, timeout: .seconds(10))
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex, let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
