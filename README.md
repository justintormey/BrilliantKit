# BrilliantKit

[![Test](https://github.com/justintormey/BrilliantKit/actions/workflows/test.yml/badge.svg)](https://github.com/justintormey/BrilliantKit/actions/workflows/test.yml)

A native Swift package for building iPhone apps for Brilliant Labs **Halo** glasses: connect, show text, hear the microphone, take photos, and play sound on the glasses. Two separate, optional products hold a spoken conversation through them: `BrilliantGemini` with Google's Gemini Live, and `BrilliantElevenLabs` with an ElevenLabs agent. No third-party dependencies.

Brilliant's own [brilliant_sdk](https://github.com/brilliantlabsAR/brilliant_sdk) covers Python, Flutter and the web; BrilliantKit is its Swift counterpart for iPhone apps. It speaks the SDK's protocol: `BrilliantBle` and `BrilliantMsg` are Swift ports of the SDK's two Python layers, so a glasses program written for the SDK runs unchanged, and the SDK's Lua libraries are bundled. `BrilliantManager` sits on top with a ready-made glasses program (`halo_app.lua`, built on those libraries). Names, codes and the move from 0.10: [docs/protocol.md](docs/protocol.md).

Unofficial. Not affiliated with or endorsed by Brilliant Labs or Google; product names belong to their owners.

## Status

Version 0.18.1. It passes its tests in Brilliant's Halo emulator, and has held conversations with the real Gemini and ElevenLabs services, photos included, through that virtual Halo. **It has not yet run on a real Halo**, so the speaker, echo cancelling, standby and sound wake added in 0.8.0 are tested only in the emulator. The API may change before 1.0.

- Replies play from Halo's own speaker when the glasses can cancel their echo, so you can talk over a reply. Otherwise they play on the iPhone, and with its loudspeaker you cannot talk over a reply, because the glasses would hear it too. Headphones avoid this.
- The glasses can sleep when idle and wake on the button or a voice (`standbyPolicy`, `enterStandby`, `onWake`), and report battery and charging.
- Not working yet: drawing bitmaps on Halo.
- Frame: the code is here but untested since 0.7.0. The SDK's Lua libraries are bundled since 0.11.0, but your app must supply `frame_app.min.lua` (CitizenOneX's, in [frame_realtime_gemini_voicevision](https://github.com/brilliantlabsAR/frame_realtime_gemini_voicevision)) in the app bundle (its root, `Lua/` or `Resources/Lua/`). A library of the same name there replaces the bundled one.

| | Status |
|---|---|
| Halo, firmware 0.8.35 | Tested in the emulator only |
| Halo, older firmware | Works, with a prompt to update |
| Frame | Code present, untested since 0.7.0 |
| iOS Simulator | Emulator only: the Simulator has no Bluetooth, so real glasses need a real iPhone |

### Help wanted on real hardware

If you have Halo glasses and an iPhone, a test run helps more than anything else. Untested on real glasses so far:

- replies on Halo's speaker, and echo cancelling (talking over a reply)
- standby, and waking by button, tap or voice
- the LC3 microphone (`haloMicrophoneCodec = .lc3`)
- photos, battery and charging reports

Run [Athena](https://github.com/justintormey/athena) or your own app and [open a hardware report](https://github.com/justintormey/BrilliantKit/issues/new?template=hardware-report.yml). Frame support is frozen: bug reports are welcome, but it is not being worked on.

## Use it

iOS 17 or macOS 14 or newer, Xcode 26 or newer (Swift 6.2). On a Mac, the app needs Bluetooth permission (`NSBluetoothAlwaysUsageDescription`) and, for conversations, microphone permission; sandboxed apps also need the Bluetooth and audio-input entitlements.

```swift
.package(url: "https://github.com/justintormey/BrilliantKit", from: "0.18.1")
```

Then add the products you use to your target:

- `BrilliantKit`: the glasses. Connecting, the lens, microphone, camera, speaker, standby, and ready-made SwiftUI.
- `BrilliantGemini`: optional, a spoken conversation with Gemini Live (`GeminiSession`). It depends on `BrilliantKit`.
- `BrilliantElevenLabs`: optional, a spoken conversation with an ElevenLabs agent (`ElevenLabsSession`). It depends on `BrilliantKit`.

Each service has its own product, types and settings, because each offers different things (Google Search is Gemini's; voices and agents are ElevenLabs'). They behave the same on the glasses: microphone, reply on the lens and the speaker, Hush, barge-in, photos when asked. Add only the one you use.

Your app's Info.plist needs `NSBluetoothAlwaysUsageDescription`, and `NSMicrophoneUsageDescription` if you use `GeminiSession` or `ElevenLabsSession`, which fall back to the iPhone's microphone when the glasses are not ready; iOS stops the app without them. To keep working with the phone locked, add the background modes `audio` and `bluetooth-central`, and pass a `restoreIdentifier` to `BrilliantManager`.

Pair the glasses from your app (or `GlassesStatusSection`), not from iOS Settings. Close Brilliant's Noa app first: glasses talk to one app at a time. Connecting restarts the glasses' Lua and uploads BrilliantKit's program, replacing whatever program was running.

### Glasses only

`BrilliantManager` works on its own, with no Gemini and no API key. Every call runs on the main actor.

```swift
let glasses = BrilliantManager()
await glasses.connectAndPrepare()      // Finds, connects and starts the glasses program.
guard glasses.connectionState == .ready else {
    // Several pairs nearby (state .choosing): show `glasses.nearby` and call `glasses.choose(_:)`.
    print(glasses.problem ?? "Not ready: \(glasses.connectionState)")
    return
}
try await glasses.displayText("Hello")
let jpeg = try await glasses.takePhoto()          // 640 x 480 JPEG on Halo.

glasses.onAudioData = { pcm in                     // 16-bit little-endian mono PCM,
    // at glasses.microphoneRate samples a second.
}
try await glasses.setMicrophoneEnabled(true)
glasses.onButtonSingle = { print("pressed") }
```

Methods throw `BrilliantError` (with a readable `localizedDescription`), most often `.notReady` before the glasses are ready. `glasses.problem` holds the latest connection problem in words a user can act on.

### Drawing on Halo

Shapes, text, pictures and brightness go through `draw(_:)`, with the SDK's message types for pictures and pages of text. Positions are 1-based, colours `0xRRGGBB`.

```swift
try await glasses.draw([
    .clear,
    .circle(center: LensPoint(x: 128, y: 128), radius: 60, color: 0x4DD2FF),
    .text("12:30", at: LensPoint(x: 89, y: 120), font: .bold, size: 16),
])
let picture = try TxSprite.fromImageBytes(jpeg, maxPixels: 128 * 128, compress: true)
try await glasses.showSprite(picture, at: LensPoint(x: 65, y: 65))

let pages = TxTextPage(layout: CircularTextLayout(fontSize: 22), text: "A longer note, laid out to fit the round lens.")
if let page = pages.rasterizeNextPage() { try await glasses.showTextPage(page) }
try await glasses.setBrightness(50)
```

### Motion, taps and camera controls on Halo

IMU readings with pitch and roll, compass headings with the SDK's magnetometer calibration (`MagCalibration` reads the JSON file its `imu_calibrate.py` writes), taps by count, and Halo's picture controls.

```swift
let calibration = MagCalibration()   // Halo's default alignment; or MagCalibration.load(from:)
glasses.onIMU = { reading in
    let heading = calibration.heading(mag: reading.compass, accel: reading.accel)
    print("pitch \(Int(reading.pitch))°, heading \(Heading.degreesToCardinal(heading))")
}
try await glasses.startIMU(interval: 0.1, smoothing: 5)
glasses.onTripleTap = { print("three taps") }
try await glasses.setCameraControl(.redBalance, 1100)   // Q10: 1024 is 1.0
```

### iPhone notifications, sound effects and the clock on Halo

Halo reads the paired iPhone's notifications itself (Apple's Notification Center Service); the kit forwards them to your app and can read their text and press their buttons. The clock is set from the phone each time the program starts (`setsClockOnConnect`).

```swift
glasses.onNotification = { note in
    guard note.event == .added else { return }
    Task {
        let text = try await glasses.notificationText(note.uid)
        try await glasses.show([LensRow(x: 40, y: 100, text: text.title ?? ""),
                                LensRow(x: 40, y: 124, text: text.message ?? "")])
        try await glasses.playSound(.blip, volume: 40, duration: .milliseconds(200))
    }
}
try await glasses.setNotifications(true)   // iOS asks the user the first time
let info = try await glasses.systemInfo()  // battery volts, memory free
```

### Firmware updates

Halo updates over Bluetooth as the SDK does it (MCUmgr SMP), with a test boot that goes back to the old firmware unless confirmed. Frame updates over Nordic DFU (ported, not yet tried on a real Frame).

```swift
let image = try Data(contentsOf: signedImageURL)   // zephyr.signed.bin
try await glasses.ble.otaFlashFirmware(image, progress: { sent, total in print(sent * 100 / total, "%") }, confirm: false)
// Halo reboots into the new firmware. Once reconnected and happy with it:
try await glasses.ble.otaConfirm()
```

### With Gemini Live

`GeminiSession`, in the `BrilliantGemini` product, builds one spoken conversation on top: microphone, the reply on the lens and the speaker, photos when the model asks for one. Each user needs a Gemini API key from [Google AI Studio](https://aistudio.google.com/apikey).

```swift
import BrilliantKit
import BrilliantGemini
import SwiftUI

struct TalkView: View {
    let apiKey: String                      // The user's own key, kept in the Keychain.
    @State private var glasses = BrilliantManager()
    @State private var session = GeminiSession()
    @State private var message: String?

    var body: some View {
        Form {
            GlassesStatusSection(glasses: glasses)   // Find, choose and connect a pair.
            Button("Say hello") { run { try await glasses.displayText("Hello") } }
                .disabled(glasses.connectionState != .ready)
            Button(session.isActive ? "End" : "Talk") {
                if session.isActive { Task { await session.end() }; return }
                run {
                    try await session.start(config: GeminiSessionConfig(
                        apiKey: apiKey, systemInstruction: "Answer in one or two sentences.", glasses: glasses
                    ))
                }
            }
            if let message { Text(message).foregroundStyle(.red) }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            message = nil
            do { try await work() } catch { message = error.localizedDescription }
        }
    }
}
```

Without glasses (`glasses: nil`, or glasses that are not ready) the conversation uses the iPhone's microphone and speaker. [Athena](https://github.com/justintormey/athena) is a complete app built on it, including key entry and Keychain storage.

**Callbacks that the kit takes over.** Each callback has a single owner, so setting it replaces the previous one:

- `GlassesStatusSection` sets `glasses.onEvent` when it appears.
- `GeminiSession.start` and `ElevenLabsSession.start` set `glasses.onAudioData` and `glasses.onMicrophoneLost` while a conversation uses the glasses, and `end` clears them. Set your own again after a conversation ends.
- `GeminiSession` drives `session.gemini`'s callbacks (all but `onTextReceived`); use the session's own (`onInputTranscript`, `onToolCall` and so on) instead.
- Both hold the glasses awake during a conversation and set `haloMicrophoneRate`, `haloMicrophoneCodec` and `haloMicrophoneEchoCancelling`; when it ends, they put back what the app had before.

| Type | Product | Purpose |
|---|---|---|
| `BrilliantManager` | BrilliantKit | Finds, connects to and drives the glasses. The user picks a pair once; only that one is used afterwards. |
| `GeminiSession` | BrilliantGemini | One spoken conversation with Gemini through the glasses or the iPhone: microphone, reply on the lens, photos when the model asks. |
| `GeminiRealtimeClient` | BrilliantGemini | Client for the Gemini Live API, with tools and reconnects. Used by `GeminiSession`. |
| `ElevenLabsSession` | BrilliantElevenLabs | The same, with an ElevenLabs agent. |
| `ElevenLabsClient` | BrilliantElevenLabs | Client for ElevenLabs' Agents WebSocket. Used by `ElevenLabsSession`. |
| `EmulatorTransport` | BrilliantKit | Debug builds only: connects to a virtual Halo instead of Bluetooth. |
| `LensLayout`, `LensRow` | BrilliantKit | Fit text to Halo's round screen; `glasses.show(_:)` draws the rows. |
| `LensDrawing`, `TxSprite`, `TxTextPage` | BrilliantKit | Shapes, pictures and pages of text in any font on Halo's lens; `glasses.draw(_:)`, `showSprite`, `showTextPage`. |
| `GlassesStatusSection`, `GlassesStatusPill` | BrilliantKit | Ready-made SwiftUI for connecting and status. |
| `HaloSpeaker` | BrilliantKit | Plays replies through Halo's own speaker, paced in real time. The sessions use it for you. |
| `HaloStandbyPolicy`, `HaloPan` | BrilliantKit | When the glasses sleep and how they wake; where the text sits on the lens. |
| `AudioUpsampler` | BrilliantKit | Converts 16-bit PCM 8 to 16 kHz, 16 to 24 kHz and 24 to 16 kHz. |

The default model is `gemini-4-live`. `GeminiSessionConfig.model` sets another, but avoid `gemini-2.5-flash-native-audio`: asked to look at something, it ignores the photo and makes up an answer.

### Google Search

Set `searchesWeb: true` in `GeminiSessionConfig` and Gemini looks things up when an answer needs current facts. Google's terms then require your app to show the HTML from `session.onSearchSuggestions`, unchanged, with the answer. Google [charges for searches](https://ai.google.dev/gemini-api/docs/pricing) past a free monthly allowance.

### Your own tools

Declare functions in `GeminiSessionConfig.functionDeclarations`, in Gemini's [function declaration](https://ai.google.dev/gemini-api/docs/function-calling) format, and answer them from `onToolCall`:

```swift
var config = GeminiSessionConfig(apiKey: apiKey, systemInstruction: "…", glasses: glasses)
config.functionDeclarations = [[
    "name": "battery_level",
    "description": "The glasses' battery level, in percent.",
]]
session.onToolCall = { [weak session] calls in
    for call in calls where call.name == "battery_level" {
        Task { try? await session?.gemini.sendToolResponse(
            id: call.id, name: call.name, result: ["percent": glasses.batteryLevel ?? -1]) }
    }
}
```

### With ElevenLabs

`ElevenLabsSession`, in the `BrilliantElevenLabs` product, holds the same kind of conversation with an [ElevenLabs agent](https://elevenlabs.io/docs/agents-platform/overview). Each user needs an ElevenLabs API key with ElevenAgents access.

```swift
import BrilliantKit
import BrilliantElevenLabs

let session = ElevenLabsSession()
try await session.start(config: ElevenLabsSessionConfig(
    apiKey: apiKey, systemInstruction: "Answer in one or two sentences.", glasses: glasses
))
```

- **The agent.** On first use the kit makes one agent named "BrilliantKit" in the user's account, with sign-in required, voice recording off and conversations kept for `retentionDays` (1 by default), and remembers it. It never changes or deletes anything in the account. To use an agent of your own, pass its `agentID`; the kit then makes nothing.
- **Settings of its own:** `voiceID` (any ElevenLabs voice), `llm` (default `gemini-3.5-flash`, which is fast and can see photos), `firstMessage`, `language`.
- **Tools:** `ElevenLabsSessionConfig.tools` takes `ElevenLabsTool`s, made once as client tools in the account and attached to the kit's agent; answer them with `session.answerTool(id:result:)`. The kit adds its own `look` tool when glasses are used.
- **Speed:** in a live test the first reply sound came about 1.2 s after the user stopped talking, and a photo took about 3 s to reach the agent.
- **Cost:** ElevenLabs charges per minute of conversation, plus the LLM; see [its pricing](https://elevenlabs.io/pricing). A conversation lasts at most 10 minutes; past that the kit goes on in a new one, telling the agent what was said.

## Firmware

BrilliantKit is tested with Halo firmware 0.8.35. Older firmware still works, with a warning: `BrilliantManager.firmwareAdvice` (shown by `GlassesStatusSection`) tells the user to update.

To update, open Brilliant's Noa app and update the glasses there. Then, in Noa, forget the glasses and close Noa: glasses talk to one app at a time. If Noa's own program still answers when your app connects, `GlassesStatusSection` offers "Remove the Other App's Startup Program".

## Privacy and keys

During a conversation, `GeminiSession` sends microphone sound, photos and your instructions to Google, and `ElevenLabsSession` sends them to ElevenLabs and the LLM its agent uses. Outside one it sends nothing. With sound wake on, a loud enough voice wakes the glasses and starts their microphone, with its tone; the glasses stop it themselves after 5 seconds unless the app starts a conversation. Tell your users, and read [Google's Gemini API terms](https://ai.google.dev/gemini-api/terms) (on the free tier people at Google may read what is sent, and there are rules about age and region) or [ElevenLabs' terms](https://elevenlabs.io/terms-of-use).

Never build a key into an app. Let each user enter their own and keep it in the Keychain. Google's short-lived tokens are not supported yet.

## Try it without glasses

Brilliant's [halo-emulator](https://pypi.org/project/halo-emulator/) runs the real glasses firmware's Lua on your Mac. `Tools/halo-emulator/bridge.py` puts a virtual Halo on a local port, and `fake_gemini.py` and `fake_elevenlabs.py` stand in for the services, so you can run your own app in the iOS Simulator with no glasses and no key. Python 3.10 or newer:

```bash
cd Tools/halo-emulator
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python bridge.py 18765        # a virtual Halo on port 18765
.venv/bin/python fake_gemini.py 18770   # optional, in a second terminal: a stand-in Gemini
.venv/bin/python fake_elevenlabs.py 18780   # optional: a stand-in ElevenLabs
```

Then point your app at them, in a Debug build (`EmulatorTransport` exists only in Debug):

```swift
#if DEBUG
let glasses = BrilliantManager(transport: EmulatorTransport(ports: [18765]))
glasses.choose(EmulatorTransport.glasses(port: 18765))
session.gemini.endpoint = URL(string: "ws://127.0.0.1:18770")!   // only with fake_gemini.py
// For ElevenLabs: ElevenLabsSessionConfig(..., apiBase: URL(string: "http://127.0.0.1:18780")!)
#endif
```

Use any non-empty API key with the stand-ins. Each server takes controls as JSON lines on its port plus 1000:

```bash
echo '{"button": "single"}' | nc -w 1 127.0.0.1 19765   # press the virtual Halo's button
echo '{"say": "Hello there"}' | nc -w 1 127.0.0.1 19770 # during a conversation: the stand-in replies
```

The stand-in Gemini says nothing until told to, and only while your app has a conversation open. The top of [bridge.py](Tools/halo-emulator/bridge.py) lists the glasses' controls (button, microphone sound, camera picture, battery, standby wake) and [fake_gemini.py](Tools/halo-emulator/fake_gemini.py) and [fake_elevenlabs.py](Tools/halo-emulator/fake_elevenlabs.py) the stand-ins'. Athena does the same with the `HALO_PORTS` and `GEMINI_ENDPOINT` environment variables.

The emulator does not copy pairing, radio timing, memory limits or real sound, so passing here is not proof on glasses.

### Run the package's tests

```bash
Tools/halo-emulator/run.sh
```

It tests the glasses program in the emulator (Python), then runs the Swift tests in an iPhone simulator against two virtual Halos and both stand-ins. It takes about 7 minutes and needs ports 18765, 18766, 18770, 18780 and those plus 1000 free. The virtual-Halo tests are skipped unless `VIRTUAL_HALO` is set, which `run.sh` does. Pass a simulator id to choose one.

`swift build` builds for the Mac. For iOS:

```bash
xcodebuild build -scheme BrilliantKit-Package -destination 'generic/platform=iOS Simulator'
```

On a Mac, with the virtual Halo running (`cd Tools/halo-emulator && .venv/bin/python bridge.py 18765`), `VIRTUAL_HALO=1 swift test --filter VirtualHaloTests` runs the emulator tests there too.

How it works and why: [docs/design.md](docs/design.md).

## Examples

[Examples/](Examples) ports brilliant_sdk's Python examples to Swift: 42 of its 55, each with its Python name and steps. `swift run --package-path Examples brilliant-examples list` lists them; add `--emulator 18765` to run one on the virtual Halo, and `Examples/run-all.sh` runs them all there. [Examples/README.md](Examples/README.md) says what each of the 55 maps to.

## Contributing

Bug reports, hardware results and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE), except the parts derived from CitizenOneX's BSD-licensed work and Google's Apache-2.0 [liblc3](https://github.com/google/liblc3) codec in `Sources/CLC3`, both listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). An app that includes BrilliantKit must carry those notices.

LC3 is a Bluetooth SIG codec, and other companies hold patents on it. liblc3's licence grants Google's patents only. BrilliantKit is a personal, non-commercial project and accepts that risk; it does not solve it. Check the LC3 patent position before you ship BrilliantKit in a product.
