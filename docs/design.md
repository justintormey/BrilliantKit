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

## Sound

`haloMicrophoneRate` defaults to 8000 for apps that convert the sound themselves. `VoiceSession` asks for 16000, which is what Gemini takes.
