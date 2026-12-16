# BrilliantKit

A Swift package for building iPhone apps for Brilliant Labs **Halo** glasses: connect, show text, hear the microphone, take photos, and hold a spoken conversation with Google's Gemini Live. No third-party dependencies.

Unofficial. Not affiliated with or endorsed by Brilliant Labs or Google; product names belong to their owners.

## Status

Version 0.8.0. It passes its tests in Brilliant's Halo emulator, and has held conversations with the real Gemini service, photos included, through that virtual Halo. **It has not yet run on a real Halo**, so the speaker, echo cancelling, standby and sound wake added in 0.8.0 are tested only in the emulator. The API may change before 1.0.

- Replies play from Halo's own speaker when the glasses can cancel their echo, so you can talk over a reply. Otherwise they play on the iPhone, and with its loudspeaker you cannot talk over a reply, because the glasses would hear it too. Headphones avoid this.
- The glasses can sleep when idle and wake on the button or a voice (`standbyPolicy`, `enterStandby`, `onWake`), and report battery and charging.
- Not working yet: drawing bitmaps on Halo.
- Frame: the code is here but untested since 0.7.0, and your app must supply six Lua files that are not included: `data.min`, `battery.min`, `camera.min`, `code.min`, `plain_text.min` and `frame_app.min`. They are CitizenOneX's work: `frame_app.min` is in [frame_realtime_gemini_voicevision](https://github.com/brilliantlabsAR/frame_realtime_gemini_voicevision), the rest in the Flutter package [frame_msg](https://pub.dev/packages/frame_msg).

## Use it

iOS 17 or newer, Xcode 16 or newer.

```swift
.package(url: "https://github.com/justintormey/BrilliantKit", from: "0.8.0")
```

Your app's Info.plist needs `NSBluetoothAlwaysUsageDescription` and `NSMicrophoneUsageDescription`; iOS stops the app without them. To keep working with the phone locked, add the background modes `audio` and `bluetooth-central`.

```swift
import BrilliantKit
import SwiftUI

struct TalkView: View {
    let apiKey: String
    @State private var glasses = BrilliantManager()
    @State private var session = VoiceSession()

    var body: some View {
        Form {
            GlassesStatusSection(glasses: glasses)   // Find, choose and connect a pair.
            Button("Say hello") { Task { try? await glasses.displayText("Hello") } }
            Button(session.isActive ? "End" : "Talk") {
                Task {
                    if session.isActive { return await session.end() }
                    try? await session.start(config: VoiceSessionConfig(
                        apiKey: apiKey, systemInstruction: "Answer in one or two sentences.", glasses: glasses
                    ))
                }
            }
        }
    }
}
```

[Athena](https://github.com/justintormey/athena) is a complete app built on it.

| Type | Purpose |
|---|---|
| `BrilliantManager` | Finds, connects to and drives the glasses. The user picks a pair once; only that one is used afterwards. |
| `VoiceSession` | One spoken conversation through the glasses or the iPhone: microphone, reply on the lens, photos when the model asks. |
| `GeminiRealtimeClient` | Client for the Gemini Live API, with tools and reconnects. |
| `LensLayout`, `LensPager` | Fit text to Halo's round screen and reveal it at reading speed. |
| `GlassesStatusSection`, `GlassesStatusPill` | Ready-made SwiftUI for connecting and status. |
| `HaloSpeaker` | Plays replies through Halo's own speaker, paced in real time. `VoiceSession` uses it for you. |
| `HaloStandbyPolicy`, `HaloPan` | When the glasses sleep and how they wake; where the text sits on the lens. |
| `AudioUpsampler` | Converts PCM between 8, 16 and 24 kHz. |

The default model is `gemini-4-live`. `VoiceSessionConfig.model` sets another, but avoid `gemini-2.5-flash-native-audio`: asked to look at something, it ignores the photo and makes up an answer.

### Google Search

Set `searchesWeb: true` in `VoiceSessionConfig` and Gemini looks things up when an answer needs current facts. Google's terms then require your app to show the HTML from `session.onSearchSuggestions`, unchanged, with the answer. Google [charges for searches](https://ai.google.dev/gemini-api/docs/pricing) past a free monthly allowance.

## Firmware

BrilliantKit is tested with Halo firmware 0.8.35. Older firmware still works, with a warning: `BrilliantManager.firmwareAdvice` (shown by `GlassesStatusSection`) tells the user to update.

To update, open Brilliant's Noa app and update the glasses there. Then, in Noa, forget the glasses and close Noa: glasses talk to one app at a time. If Noa's own program still answers when your app connects, `GlassesStatusSection` offers "Remove the Other App's Startup Program".

## Privacy and keys

During a conversation, `VoiceSession` sends microphone sound, photos and your instructions to Google. Outside one it sends nothing. With sound wake on, a loud enough voice wakes the glasses and starts their microphone, with its tone; the glasses stop it themselves after 5 seconds unless the app starts a conversation. Tell your users, and read [Google's Gemini API terms](https://ai.google.dev/gemini-api/terms): on the free tier people at Google may read what is sent, and there are rules about age and region.

Never build a key into an app. Let each user enter their own and keep it in the Keychain. Google's short-lived tokens are not supported yet.

## Test without glasses

```
Tools/halo-emulator/run.sh
```

It runs the glasses program in Brilliant's emulator, then the Swift code against a virtual Halo and a stand-in Gemini. It needs Python 3.10 or newer and an iPhone simulator. The emulator does not copy pairing, radio timing, memory limits or real sound, so passing is not proof on glasses. `swift build` does not work, because the package is for iOS only; use `xcodebuild -scheme BrilliantKit`.

How it works and why: [docs/design.md](docs/design.md).

## License

[MIT](LICENSE), except the parts derived from CitizenOneX's BSD-licensed work and Google's Apache-2.0 [liblc3](https://github.com/google/liblc3) codec in `Sources/CLC3`, both listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). An app that includes BrilliantKit must carry those notices.

LC3 is a Bluetooth SIG codec, and other companies hold patents on it. liblc3's licence grants Google's patents only. BrilliantKit is a personal, non-commercial project and accepts that risk; it does not solve it. Check the LC3 patent position before you ship BrilliantKit in a product.
