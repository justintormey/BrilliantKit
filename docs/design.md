# Design notes

Requirements for Halo are in [openspec/specs/halo-glasses](../openspec/specs/halo-glasses/spec.md). Where Brilliant's documentation and the firmware source disagree, the source wins. Halo facts here were read from firmware 0.8.35, the version the kit is tested with; `HaloFirmware.recommended` says so to the user when the glasses report an older one.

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
- Button and tap codes are defined by the glasses program, not by the firmware. Since 0.11.0 they are the SDK's: clicks on `0x0B` (`RxClick`, `ClickType`) and taps on `0x09` (`tap.lua`). All codes: `docs/protocol.md`.
- Halo starts with its display in power save from a cold boot. It has no second buffer, so `show()` does nothing there. After a VM restart (every connect's break and reset) the display keeps whatever the previous program left, so `halo_app.lua` blanks the lens and turns power save on at boot.
- Speaker audio is raw PCM or LC3 on `7a230005` with no header, and the link must be paired. The glasses hold it in an 8 KB ring; a write that does not fit is rejected whole (silently, with write-without-response). Audio sent before `frame.speaker.start` plays once the stream starts, and `stop` flushes the ring. Any write wakes the glasses from standby.
- Releasing the button at the 2-second blip puts Halo into deep sleep. Holding on reaches the pairing window at 5 seconds and ship mode at 15 seconds (when not charging).
- Since 0.8.34, `frame.sound.play_async` returns "speaker is busy" while a speaker stream is open, so a chime cannot play over a reply; the phone plays cues through the stream instead.
- `frame.sleep()` and `frame.sleep(0)` mean deep sleep, and the glasses reboot on wake. The program only passes literal constants to `frame.sleep`.
- Stop the microphone before `frame.standby`; leaving it running leaks its buffers.
- `aad_callback` without a threshold or silent period uses the values saved last time, not 90 dB and 1000 ms, so the program always passes both.
- The program speaks protocol 2: READY is `[2][capabilities][firmware version]`. A READY from an older program makes the kit upload the current one again. Features are detected from the capability bits, not the version.
- A message longer than one write is split; on Halo each further packet is `[0x01][0x7F][type][bytes]`, so it can never look like a first packet, and `0x7E` drops a half-built message. A write refused because the glasses are busy (ATT error 17) is retried a few times before it fails.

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

`haloMicrophoneRate` defaults to 8000 for apps that convert the sound themselves. `GeminiSession` asks for 16000, which is what Gemini takes, and puts the app's own `haloMicrophoneRate`, `haloMicrophoneCodec` and `haloMicrophoneEchoCancelling` back when the conversation ends.

`haloMicrophoneCodec` defaults to PCM. With `.lc3` the glasses send 16 kHz LC3 (10 ms frames, 32 kbps, 40 bytes a frame) as `[0x11][sequence][whole frames]`, an eighth of the PCM bytes, and the kit decodes it back to 16 kHz PCM before `onAudioData`. A gap in the sequence is filled with up to 300 ms of the codec's concealment. `GeminiSession` uses LC3 with the echo canceller on when the glasses' READY message reports one (capabilities bit 1), and PCM otherwise.

## Replies on the glasses

With `GeminiSessionConfig.replyOutput = .automatic` (the default), replies play from Halo's own speaker when the glasses report a speaker and an echo canceller (capabilities bits 0 and 1); otherwise, or when the speaker fails, they play on the iPhone.

- The speaker is opened once per conversation and closed at its end or at standby. Between replies the firmware plays silence, which keeps the echo canceller's reference steady.
- Gemini's 24 kHz sound is resampled to 16 kHz with `AVAudioConverter` and encoded as LC3 (10 ms, 32 kbps, 40 bytes a frame).
- A 10 ms main-actor timer drives `SpeakerPacer`: once a reply has 500 ms queued on the phone (or after 700 ms), it keeps 10 frames (100 ms) ahead in the glasses' ring and never more than 30, because the amplifier has only four buffers and plays silence when the ring runs dry.
- The microphone stays on while the glasses speak, with the firmware's echo canceller, and Gemini's own voice detection interrupts the reply. Hush and `interrupted` flush the glasses' ring; the program acknowledges a flush (0x0F, the same message as a stats answer, so the kit matches answers to requests in order) and new audio waits for the answer to the latest flush, or 300 ms.
- The microphone starts first, without its start tone, so no words are lost while the speaker opens; the listening cue then plays through the speaker stream.
- A `look` photo waits up to 2.5 seconds for a pause in the reply. A double-press photo does not wait.
- When the speaker fails, the link drops, the glasses go to standby or their program restarts mid-reply, what was still queued on the phone is decoded and plays on the iPhone (`HaloSpeaker.takeUnplayed()`); what was already in the glasses' ring is lost. Reply audio that arrives while the speaker opens plays on the iPhone.
- The last part frame of a reply is padded with silence only once no audio has come for 150 ms, so a late chunk mid-reply is not split by padding.

## Standby

- `standbyPolicy` sends the glasses an idle policy, and the glasses run it themselves, so it works with the phone locked and the app suspended. While a conversation runs, `keepsAwake` turns it off.
- In standby the glasses wake on the button, on a voice (with `soundWake`, above 85 dB, never while charging) or on any write. Every 15 seconds they wake briefly and send a heartbeat (`0xFE 00`) and, every 2 minutes or when charging changes, the battery.
- With `listenOnWake` the glasses start the microphone on waking, with its tone, and stop it themselves after 5 seconds unless the app takes it. The words that woke them are not caught: the microphone starts after the wake.
- When the link drops for 10 seconds with nothing running, the glasses go to standby on their own. This is the one power behavior apps do not opt into. A press then wakes them and shows NO PHONE CONNECTED.
- An asked-for standby (`enterStandby`) uses its own sound-wake and listen-on-wake settings once; the idle policy's stay as they were.
- If the firmware refuses to sleep, the program stays awake and sends a keepalive with wake code 4, so the phone knows. Wake codes the program sends: 0 heartbeat, 1 sound, 2 button, 4 anything else (charger included); taps do not wake it.
- Before writing to glasses in standby the kit sends WAKE (`0x33`) and waits up to 1.5 seconds for the keepalive, because a waking write may be consumed rather than delivered.

## Text position

`displayPan` moves the picture on the lens, -50 to 50 each way. The glasses save it, so the program writes it only when it changes, and the kit sends it again after each connect.
