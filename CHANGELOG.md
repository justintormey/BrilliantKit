# Changelog

This project follows [Semantic Versioning](https://semver.org/).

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
