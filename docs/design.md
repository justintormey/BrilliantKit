# Design notes

Requirements for Halo are in [openspec/specs/halo-glasses](../openspec/specs/halo-glasses/spec.md). Where Brilliant's documentation and the firmware source disagree, the source wins. Halo facts here were read from firmware 0.8.33.

## Shape

- The phone does the thinking. The glasses run one small program, `halo_app.lua`, which reports events and does what it is told.
- It is a conversation. The model decides what the user means and calls tools; Swift never matches words.
- `BrilliantManager` talks to a `GlassesTransport`, so a virtual Halo can stand in for Bluetooth.
- There is no official Swift SDK. This talks to the glasses directly over CoreBluetooth.
- Halo and Frame run separate programs. Frame's is frozen.

## Talking to the glasses

- Frame and Halo share service `7a230001`, with writes to `7a230002` and notifications from `7a230003`. Halo adds audio on `7a230005`, which is how the two are told apart.
- One Bluetooth write is one command line. The firmware adds the newline and splits on any inside, so Lua files are uploaded as escaped strings.
- `require` on Halo loads and runs the file every time; it does not cache.
- A break (0x03) raises "interrupted" once, in the innermost `pcall`, so every `pcall` has to hand it on.
- Button and tap codes are defined by `halo_app.lua`, not by the firmware. They arrive as message type `0x09`; see `BrilliantButtonEvent`.
- Halo starts with its display in power save. It has no second buffer, so `show()` does nothing there.
- Speaker audio is raw PCM or LC3 on `7a230005` with no header. The glasses program does not start the speaker yet.
- Holding the button for 2 seconds turns the glasses off.

## Photos and Gemini

Measured against the real service on 2026-12-04, with a picture of a sign whose text changed each time:

- When the model calls `look`, the photo has to be inside the tool result, as `functionResponse.parts`. `gemini-4-live` then read the sign in 16 of 16 tries. With the photo in the live stream or in its own turn just before the result, it read none in 12 tries, and usually said it could not see.
- `gemini-2.5-flash-native-audio-preview-12-2025` gave much the same made-up answer whatever the photo showed, in all five arrangements tried.
- When the user takes the photo, it has to be in the same turn as the question. A photo in the live stream with a question straight after got no answer from either model.

## Google Search and Gemini

Measured against the real service on 2026-12-04, with `gemini-4-live`:

- `googleSearch` works in the same setup as function declarations, and one question can use both: it asked the app where the user was, then searched there.
- The search suggestions (`groundingMetadata`) arrive about when the answer finishes playing, just before `turnComplete`. An answer that is interrupted gets none.

## Sound

`haloMicrophoneRate` defaults to 8000 for apps that convert the sound themselves. `VoiceSession` asks for 16000, which is what Gemini takes.

`haloMicrophoneCodec` defaults to PCM. With `.lc3` the glasses send 16 kHz LC3 (10 ms frames, 32 kbps, 40 bytes a frame) as `[0x11][sequence][whole frames]`, an eighth of the PCM bytes, and the kit decodes it back to 16 kHz PCM before `onAudioData`. A gap in the sequence is filled with up to 300 ms of the codec's concealment. `VoiceSession` uses LC3 with the echo canceller on when the glasses' READY message reports one (capabilities bit 1), and PCM otherwise.
