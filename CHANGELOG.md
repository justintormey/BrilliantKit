# Changelog

This project follows [Semantic Versioning](https://semver.org/).

## [0.18.1] - 2026-12-23

- **New example:** `halo_fetch_logs` prints the log files a Halo keeps, on firmware built with logging, then restarts the app (42 of the SDK's 55 examples). The virtual Halo has no `frame.log`, so there it says so and stops, as the Python does. Reading real logs has not been tried on glasses.
- The README's count of ported examples was still 35.

## [0.18.0] - 2026-12-18

Six more SDK examples in Swift, so every Halo example in brilliant_sdk that needs no window, other glasses or new kit calls is now ported (41 of 55).

- **New examples:** `layout` (the SDK's Lua layout engine), `camera_sprite_loop` (photo after photo on the lens, dithered to 1 bit), `camera_extras` (the frame app's own camera pipeline), `speaker_lc3` (an LC3 file through the speaker), `wake_on_audio` (standby, then audio on wake) and `audio_duplex_sprites` (speaker, microphone and pictures at once, with a report on whether each keeps up). All six run on the virtual Halo and in `Examples/run-all.sh`.
- Examples print the frame app's lines without an extra blank line.

## [0.17.0] - 2026-12-17

The SDK's examples in Swift, and a fix that makes the receivers safe to use the way the SDK does. This finishes the brilliant_sdk parity work.

- **Examples:** a new `Examples/` package, a Mac command-line tool that ports 35 of brilliant_sdk's 55 Python examples to Swift with their own Lua apps and pictures. `--emulator PORT` runs one on the virtual Halo; `Examples/run-all.sh` runs all 34 that the virtual Halo can. `Examples/README.md` maps every SDK example to its port, or says why there is none.
- **Fix:** `RxPhoto`, `RxAudio`, `RxTap`, `RxIMU` and the other receivers stayed alive only while the app held them, so `try RxPhoto().attach(msg)` on its own line never delivered a photo. `BrilliantMsg` now holds a receiver until `detach`, as the SDK does.
- **Fix:** two test expressions too slow for CI's compiler to type-check, which failed the 0.14.0 to 0.16.0 Swift builds there.
- CI also builds the examples.

## [0.16.0] - 2026-12-17

macOS. Nothing that worked on iOS changes.

- **macOS 14 or newer:** every product builds and runs on the Mac. `HUDRenderer` draws through CoreGraphics on both platforms (SF Symbols from UIKit or AppKit); the conversation audio leaves out `AVAudioSession`, which the Mac does not have.
- CI also builds the package and its tests for macOS.
- Tests: 160 unit tests and 20 virtual-Halo tests (lens text, sensors, notifications, SDK examples) pass on macOS; a new `HUDRendererTests` checks the icons on both platforms. Conversations on a Mac with real glasses are still to try.

## [0.15.0] - 2026-12-17

iPhone notifications, sound effects, the clock and system readings on Halo. Kit protocol 6: the glasses program is uploaded again on first connect.

- **iPhone notifications (ANCS):** `setNotifications(_:)`, `onNotification` (`GlassesNotification`), `onNotificationsAvailable`, `notificationText(_:)` (`NotificationText`), `perform(_:on:)` (`NotificationAction`) and `appName(for:)`. The glasses program forwards `frame.ancs`; notifications that were on come back on after a reconnect.
- **Sound effects:** `playSound(_:volume:duration:seed:)` with the firmware's presets (`SoundEffect`). A speaker stream pauses for the effect and starts again after it. The program also plays the SDK example's `TxSoundEffect` on code 0x20.
- **Clock:** `setClock(to:timeZone:)`, and `setsClockOnConnect` (on by default) sets `frame.time.utc` and `frame.time.zone` each time the program starts. The program's own timers are not disturbed by the jump.
- **System readings:** `systemInfo()` (`GlassesSystemInfo`): battery voltage, level, charging, and memory total, free, largest block and Lua use.
- **LZ4:** `BrilliantBle.sendCompressedData`, as the SDK's compress_decompress example sends `lz4.frame.compress` output.
- `LensRow` has a public initializer, so apps can lay out their own rows for `show(_:)`.
- New codes: commands 0x8A `notifications`, 0x8B `soundEffect`, 0x8C `system`; reports 0x99 `notification`, 0x9A `systemInfo`; notices 8 to 10. All in docs/protocol.md.
- Tests: the glasses program against the emulator's ANCS, every sound preset, the clock and the system readings (pytest); the same through `BrilliantManager` on the virtual Halo; the SDK's compress_decompress example on the virtual Halo. Notifications on real glasses with an iPhone are still to try.

## [0.14.0] - 2026-12-17

Firmware updates, as brilliant_sdk does them. Nothing that worked before changes.

- **Halo over Bluetooth:** `BrilliantBle.otaFlashFirmware` (progress, a test boot with `confirm: false`, reboot) and `otaConfirm()`, ports of the SDK's `ota_flash_firmware` and `ota_confirm`, plus `otaImageState()`. `BluetoothTransport` opens Halo's MCUmgr SMP service when asked; `GlassesTransport` gained `openSMP`, `writeSMP` and `closeSMP`, with defaults that say it is not supported.
- **New `CBOR`, `SMPClient`, `SMP` and `OTAError`:** ports of the SDK's `_smp.py`.
- **Frame over Nordic DFU:** `FrameDFU` (packages read from Brilliant's zip), `BluetoothDFUChannel`, ported from the SDK's Flutter `BrilliantDfuDevice`. Not yet tried on a real Frame.
- Tests: CBOR items and every packet of a flash match what the SDK's own `_smp.py` sends (`Tools/sdk-golden/make_smp_fixtures.py`); a simulated MCUboot checks that a test boot reverts unless confirmed; a simulated DFU bootloader checks objects, CRCs and the zip. A flash on a real Halo is still to do.

## [0.13.0] - 2026-12-17

Motion, taps and camera controls, as brilliant_sdk has them. Nothing that worked before changes.

- **New motion types, with the SDK's names:** `RxIMU` (smoothed readings with pitch and roll), `IMUData`, `IMURawData`, `Heading` (basic and tilt-compensated headings, declination, compass points) and `MagCalibration`, which reads and writes the SDK's calibration file and solves hard iron and the magnetometer's alignment from a tumble as the SDK does.
- **New camera messages:** `TxAutoExpSettings`, `TxManualExpSettings`, `RxAutoExpResult` and `RxMeteringData`, packed and read byte for byte as the SDK does, for Frame programs and firmware with `frame.camera.auto`.
- **`BrilliantManager` on Halo:** `startIMU`/`stopIMU` with `onIMU` (on again by itself after a reconnect); `onDoubleTap` and `onTripleTap` next to `onTap` (single taps, as before); `setCameraControl` (white balance, black level, gamma, JPEG quality) and `cameraStats()`; `setManualExposure`, `setAutoExposure`, `autoExposureStep()` and `metering()` where the firmware has exposure control (`HaloCapabilities.exposureControl`; Halo's firmware does not yet, so they throw `notSupported` there).
- Kit protocol 5: new `sensors` (0x88) and `cameraControl` (0x89) commands, the SDK examples' exposure codes, and `imu`, `autoExposureResult`, `metering` and `cameraStats` (0x98) reports. The kit program now also loads the SDK's `imu.lua`.
- Tests: the SDK's heading and calibration test vectors; the solver on the SDK's own tumble data recovers what the SDK recovers; exposure bytes and IMU, auto exposure and metering messages recorded from the SDK (`Tools/sdk-golden/make_sensor_fixtures.py`); on the virtual Halo, a 30° head tilt reads as 30° pitch, a triple tap reaches only `onTripleTap`, and picture controls and stats round-trip.

## [0.12.0] - 2026-12-17

Pictures and text on the lens, as brilliant_sdk draws them. Nothing that worked before changes.

- **New display messages, with the SDK's names and bytes:** `TxSprite` (from an indexed PNG, byte for byte as the SDK packs it, or from any image, quantized to 16 colours), `TxSpriteCoords`, `TxImageSpriteBlock`, `TxTextSpriteBlock`, `TxTextPage` with `PageData`, and `RectangularTextLayout` and `CircularTextLayout` for Halo's round lens. Text is drawn with CoreText in any installed or bundled font.
- **New `LZ4`:** frames the glasses' `frame.compression` reads, so sprites can be sent compressed, as in the SDK's compressed examples.
- **Drawing with `BrilliantManager` on Halo:** `draw(_:)` with `LensDrawing` (clear, pixels, lines, rectangles, circles, polygons, text in the built-in fonts, palette colours, sprites, brightness), `showSprite`, `showTextPage`, `setBrightness` and `brightness()`. `displayBitmap` now draws on Halo too. Text rows shown after a drawing start from a clear lens.
- Kit protocol 4: a new `draw` command (0x87) and `displayState` report (0x97). Glasses still running the 0.11 program are updated on the next connect.
- Tests: the SDK's own sprite examples (plain and LZ4-compressed) run from Swift on the virtual Halo and leave the lens exactly as Python's messages do; a circular text page stays inside the round lens and carries on to a next page; the kit's drawing commands in `test_halo_app.py`.

## [0.11.0] - 2026-12-17

**Breaking:** BrilliantKit speaks brilliant_sdk's protocol. Apps that only use `BrilliantManager`'s calls and callbacks need no change; apps that used the message codes do. Full name map, code table and migration: `docs/protocol.md`.

- **New `BrilliantBle` and `BrilliantMsg`:** Swift ports of the SDK's two Python layers. Connect by name, send Lua and wait for its print, break/reset/remove, upload files (same escaping and chunks as the SDK), list, read, rename and remove files, send messages with the SDK's framing and acknowledgements, upload the SDK's Lua libraries and your own glasses program, and receive messages by code as handlers or `AsyncStream`s. A program written for the SDK runs unchanged from Swift: the SDK's `plain_text` example runs in the tests.
- **New message types:** `TxPlainText`, `TxCode`, `TxCaptureSettings`, `RxPhoto`, `RxAudio`, `RxTap`, `RxClick`, `ClickType`, packed byte for byte as the SDK packs them.
- **SDK Lua libraries bundled:** the 13 libraries, minified and not, vendored unmodified from a pinned SDK commit, with `Tools/sdk-lua/check.sh` to check the copy.
- **Changed codes:** `halo_app.lua` now runs on the SDK's `data.lua` and `camera.lua`. Codes the SDK uses keep the SDK's meaning (clicks `0x0B`, taps `0x09`, microphone `0x05`/`0x06`, photo `0x07`/`0x08`, battery `0x0C`, capture `0x0D`); the kit's own messages moved to `0x80`-`0x9F` (`KitCommand`, `KitReport`). Kit protocol 3; a pair still running an older program is updated on connect.
- **Removed:** `BrilliantMessageType`, `BrilliantButtonEvent`, `BrilliantManager.packets`, `LuaUploadEncoder`, and the kit's own continuation (`0x7F`) and reset (`0x7E`) packets.
- Every data packet is now acknowledged by the glasses, and a packet they could not take is reported as `BrilliantError.messageFailed` instead of being lost silently. On Halo the phone keeps no more unacknowledged bytes than the glasses can hold.
- LC3 microphone: the glasses announce the codec (`micStarted`) and report frames they could not send (`micGap`), which are concealed, instead of numbering packets.
- Frame: the SDK libraries are bundled, so apps supply only `frame_app.min.lua`; photos use `TxCaptureSettings` and text uses `TxPlainText`.
- Tests: golden bytes recorded from the SDK's own Python code (`Tools/sdk-golden/make_fixtures.py`) for packets, uploads and Tx messages; on the virtual Halo, a 40 KB upload read back, 10 KB through the SDK's `data.lua`, and the SDK's `plain_text` example.

## [0.10.0] - 2026-12-16

**Breaking:** each live voice service is its own product, with its own types and only the features that service has. There is no shared conversation interface.

- **Renamed.** Product `BrilliantKitGemini` becomes `BrilliantGemini`. `VoiceSession`, `VoiceSessionConfig`, `VoiceSessionEnd`, `VoiceSessionError` and `ReplyOutput` become `GeminiSession`, `GeminiSessionConfig`, `GeminiSessionEnd`, `GeminiSessionError` and `GeminiReplyOutput`. Before: `import BrilliantKitGemini` and `VoiceSession()`. After: `import BrilliantGemini` and `GeminiSession()`. Nothing else in the Gemini API changes.
- **New product `BrilliantElevenLabs`:** `ElevenLabsSession` holds a spoken conversation with an ElevenLabs agent through the glasses or the iPhone, with the same glasses behaviour as Gemini: reply on the lens and the glasses' speaker, Hush, barge-in, photos through a `look` tool, reconnects. Its own settings: your own agent or one the kit makes (sign-in on, voice recording off, short retention), voice, LLM, first message, language, client tools (`ElevenLabsTool`, answered with `answerTool`). The key goes only in a header, never in a URL, log or error.
- **Fix:** when a conversation ends, the glasses' microphone rate, codec and echo cancelling go back to what the app had set. They used to keep the conversation's values.
- ElevenLabs reply sound (16 kHz) goes to the glasses' speaker without converting to 24 kHz and back.
- If ElevenLabs refuses a conversation (close code 1008), it ends with ElevenLabs' reason instead of reconnecting.
- Tests: `fake_elevenlabs.py`, a stand-in ElevenLabs, and the glasses tests run against both stand-ins. `run.sh` now also needs port 18780. A live test (`ElevenLabsLiveTests`) talks to the real service through the virtual Halo when given a key.

## [0.9.0] - 2026-12-16

**Breaking:** Gemini is now a separate, optional product. The glasses code stays in `BrilliantKit`; `VoiceSession`, `VoiceSessionConfig`, `GeminiRealtimeClient` and the other conversation types move to `BrilliantKitGemini`. Apps that use them add the `BrilliantKitGemini` product to their target and `import BrilliantKitGemini`. Nothing else changes, and apps that only drive the glasses no longer carry the Gemini code.

- The package's own tests now run with the `BrilliantKit-Package` scheme.
- Docs: the README shows the glasses on their own, without Gemini; how to run your own app against the emulator; a sample that shows errors instead of ignoring them; which callbacks the kit takes over; a custom tool; and a support table. `LensPager`, which is not public, is gone from the type table.
- Docs: doc comments on the public API, and CONTRIBUTING.md.
- Issue templates, including a report for real glasses, and a CI workflow that runs the glasses-program tests and compiles the package and its Swift tests.
- Tests: the README's code samples are compiled as part of the tests.
- Docs: the package needs Xcode 26 or newer (Swift 6.2), not Xcode 16 as the README said.

## [0.8.1] - 2026-12-16

Fixes from a review of 0.8.0. Still tested in Brilliant's emulator only.

- Fix: an `enterStandby(soundWake:)` call no longer changes the idle policy's sound wake for every later idle standby.
- Fix: if the glasses cannot enter standby, they tell the phone they are awake (keepalive, wake code 4), so the lens is redrawn and writes do not wait for a wake that never comes.
- Fix: in the standby the glasses enter 10 seconds after the phone goes, a press shows NO PHONE CONNECTED again.
- Fix: a reply cut short by a link drop, standby, a program restart or a speaker failure plays the rest of what was queued on the iPhone (`HaloSpeaker.takeUnplayed()`), and `VoiceSession` no longer stays "speaking" afterwards, which kept the conversation and microphone open.
- Fix: a glasses program restart, or a new READY, closes `HaloSpeaker`, so reply audio falls back to the iPhone instead of going into a stream that is gone.
- Fix: after two quick flushes (Hush, then Gemini's interruption), new reply audio waits for the answer to the latest flush, so the start of the next reply is not flushed away.
- Fix: `HaloSpeaker` is armed only after its lead-in silence and settle time; reply audio meanwhile plays on the iPhone instead of mixing with the silence, and a link drop while arming throws instead of reporting the speaker on.
- Fix: a reply's last part frame is padded only at the end of the reply, not whenever Gemini is late mid-reply.
- Fix: a link whose writes are too short for one LC3 frame counts as busy and fails over instead of keeping the speaker timer running for ever; the timer is cancelled when `HaloSpeaker` goes away.
- Fix: `isCharging` stays nil on firmware that cannot report charging.
- Docs: `HaloWakeSource.tap` and `.charger` are never sent by the kit's program (a charger wake reports `.bluetooth`).

## [0.8.0] - 2026-12-16

Halo speaker, compressed microphone and standby. Tested in Brilliant's emulator only; not yet run on real glasses.

- New: replies play from Halo's own speaker when the glasses can cancel their echo (`VoiceSessionConfig.replyOutput`, `.automatic` by default), paced in real time, with the iPhone as the fallback when the speaker fails or the link drops. `.phone` keeps them on the iPhone.
- New: talking over a reply on the glasses interrupts it, through the glasses' echo canceller. Hush silences the glasses at once.
- New: `haloMicrophoneCodec = .lc3` sends the microphone compressed (16 kHz LC3, an eighth of the bytes). `VoiceSession` uses it when the glasses can cancel their echo. Other apps keep plain PCM at the rate they ask for.
- New: standby. `standbyPolicy` lets the glasses sleep after an idle time and wake on the button or a voice, even with the phone locked; `enterStandby()`, `onWake`, `powerState`, `keepsAwake`. `VoiceSessionConfig.endsWithoutSpeechAfter` ends a conversation quietly (`.noSpeech`) when nobody speaks.
- New: the glasses go to standby by themselves 10 seconds after the link drops with nothing running.
- New: battery every 2 minutes and charging (`isCharging`, a bolt in `GlassesStatusSection` and the pill), heartbeats in standby.
- New: the kit reads the firmware version; `firmwareAdvice` (shown in `GlassesStatusSection`) says to update when it is older than 0.8.35. `capabilities` lists what the glasses can do.
- New: `displayPan` moves the text on the lens, written to the glasses only when it changes.
- New: messages longer than one Bluetooth write; writes refused while the glasses are busy are retried; the lens is woken again when it does not wake after standby.
- Changed: a `look` photo waits for a pause in the reply (up to 2.5 seconds). A double-press photo still does not wait.
- Changed: the glasses program speaks protocol 2 (`READY` carries capabilities and the firmware version); an older program left on the glasses is replaced.
- Changed (breaking): `BrilliantMessageType` has new cases, so an exhaustive `switch` on it needs a `default`. `GlassesTransport` has two new requirements, with default implementations.
- Fix: the lens no longer stays lit from the last program after a reconnect.
- Vendors Google's liblc3 (Apache-2.0) as `CLC3`; see THIRD_PARTY_NOTICES.md.

## [0.7.5] - 2026-12-04

- New: `VoiceSessionConfig.searchesWeb` lets Gemini use Google Search when an answer needs current facts. Off unless the app asks.
- New: `onSearchSuggestions` gives the app the HTML that Google's terms require showing with those answers.

## [0.7.4] - 2026-12-04

- Fix: talking over a reply on the iPhone alone did nothing, because the microphone was ignored while the speaker played. The iPhone's echo cancelling now lets it listen while it speaks.
- Fix: after `stopSpeaking()` the reply started again, because Gemini was still sending it. The rest of that reply is now dropped.

## [0.7.3] - 2026-12-04

First version to hold conversations with the real Gemini service, through a virtual Halo.

- Fix: when Gemini asked to look, it never saw the photo and made up an answer. The photo now travels inside the tool's result (`sendToolResponse(photo:)`).
- Fix: a photo taken with a double press got no answer. It is now sent together with its question (`ask(about:_:)`).
- Changed: the default model is `gemini-4-live`. `gemini-2.5-flash-native-audio` ignores the photo however it is sent.
- Fix: the assistant said goodbye twice, which kept the microphone on for longer.

## [0.7.2] - 2026-12-04

First public version, under the MIT license with third-party notices.

- Fix: a muted conversation turned its microphone back on after the glasses dropped and reconnected.
- Fix: muting while or just after Gemini reconnected still sent the sound already held.
- New: `VoiceSession.isMuted`, the user's choice, separate from `isListening`.
- Fix: the Gemini key is sent in a header, not the address, so it no longer appears inside connection errors.
- Fix: release builds print nothing, and events give the length of a text instead of the text.

## [0.7.1] - 2026-12-04

- Fix: without glasses, a conversation never ended by itself and the iPhone's microphone stayed on. The reply's lens text was waiting for a lens to finish drawing it.

## [0.7.0] - 2026-12-04

Halo support, tested against Brilliant's emulator. Not yet run on glasses.

- New: Halo gets its own program, `halo_app.lua`, shipped in the kit. Apps no longer bundle one for Halo. Frame still uses the app's scripts.
- New: choose a pair by name once; only that pair is connected afterwards, and a dropped link is picked up again. `GlassesStatusSection` has the picker.
- New: `ready` means the glasses said their program started. `problem` holds a plain explanation when they did not.
- New: text layout for the round screen, with replies paced to reading speed.
- New: `takePhoto()` returns one checked photo or throws. Button presses and taps reach the app.
- New: `VoiceSession` gives the model `look` and `end_conversation` tools, ends after 60 quiet seconds, and shows connection problems. Text-only replies are supported.
- New: Gemini conversations survive Google's connection limits when `resumesSessions` is on.
- Changed (breaking): `VoiceSessionConfig` takes `glasses` instead of `useGlasses` and `externalGlasses`. `VoiceSession` takes no automatic photos and leaves the microphone off until a conversation starts. `BrilliantConnectionState` has new cases.
- Changed: Gemini sound and photos use the `audio` and `video` fields; `mediaChunks` is deprecated.
- Fix: a Gemini conversation was cut off after 5 minutes by a URLSession limit.
- Fix: a refused Gemini key left the app waiting for ever, and the next try skipped connecting.
- New: `Tools/halo-emulator` runs the glasses program, and the Swift code against it, with a stand-in for Gemini.

## [0.6.1] - 2026-12-03

- Fix: Lua files now upload to Halo. Halo splits REPL commands on the newline byte, and every upload command contained one, so the first file failed. Content is now sent as an escaped string, with no raw newline and no escape or UTF-8 character split between packets. Checked by unit tests and by replaying the commands through Lua 5.4. Not yet run on glasses.

## [0.6.0] - 2026-08-18

SemVer baseline established.

- 2026-06-01: Extracted from an earlier app: `BrilliantManager` (Frame + Halo BLE core), `GeminiRealtimeClient`, `AudioUpsampler`.
- 2026-06-01: Gemini function-calling + reusable `VoiceSession`; shared glasses UI and app-level connection reuse; `AudioUpsampler` test target.
- 2026-06-01–06-02: Frame connect robustness/diagnostics, MTU-safe upload chunking, transcription + auto-photo + mic/camera state wiring.
- 2026-06-02–06-03: HUD bitmap pipeline (`displayBitmap`, `HUDRenderer`), Lua upload corruption fix.
- 2026-06-03: Stability pass for Frame RAM/OOM limits — reverted to minified `frame_app`, disabled bitmap HUD, killed double-start traffic.
- 2026-06-04: Handle `CBATTError 15` (insufficient encryption) by triggering the bonding handshake.
