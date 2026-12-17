# brilliant-sdk-parity Specification

## Purpose

BrilliantKit is the Swift counterpart of Brilliant Labs' brilliant_sdk: same layers, names, wire protocol and device features, so the SDK's Lua apps, examples and docs apply to Swift apps unchanged.

## Requirements

### Requirement: Connect like brilliant_sdk
The kit SHALL connect to the first Halo or Frame found or to one named pair, report the device type, and call the app when the link drops.

#### Scenario: Connect by name
- **WHEN** an app connects with the name "Halo AB" and two pairs are in range
- **THEN** it links to "Halo AB" only and reports the type Halo

#### Scenario: Link drops
- **WHEN** the link drops
- **THEN** the app's disconnect handler runs once

### Requirement: Lua command line
The kit SHALL send any Lua string to the glasses and return what the glasses print, and SHALL send the break, reset and remove signals.

#### Scenario: Print round trip
- **WHEN** an app sends `print(1+1)` and waits for the answer
- **THEN** it gets "2"

#### Scenario: Break a running program
- **WHEN** a program loops forever and the app sends break
- **THEN** the command line answers again within 1 second

### Requirement: Files on the glasses
The kit SHALL upload a file of any size from a string or a local file, and SHALL list, remove, rename and make folders.

#### Scenario: Large upload
- **WHEN** an app uploads a 40 KB Lua file
- **THEN** reading it back on the glasses gives the same bytes

### Requirement: Same packet format as brilliant_sdk
Messages SHALL use the SDK's framing (first packet code plus 16-bit length, then code plus data) and its acknowledgement window on Halo, so that the SDK's `data.lua` receives every message intact.

#### Scenario: SDK library receives a Swift message
- **WHEN** the SDK's unmodified `data.lua` runs on the glasses and Swift sends a 10 KB message
- **THEN** the glasses get all 10 KB in order, without loss

#### Scenario: Same bytes as Python
- **WHEN** Swift and the Python SDK frame the same message for the same packet size
- **THEN** the packets are byte for byte the same

### Requirement: Run your own glasses program
An app SHALL be able to upload the SDK's standard Lua libraries and its own program, start and stop it, and receive messages by code.

#### Scenario: An SDK example runs from Swift
- **WHEN** an app uploads the SDK's `plain_text_frame_app.lua` with its libraries and sends a `TxPlainText`
- **THEN** the text shows on the glasses exactly as it does from Python

#### Scenario: Subscribe by code
- **WHEN** an app subscribes to code 0x0B and the glasses send a click
- **THEN** only that subscriber receives it

### Requirement: Typed messages with the SDK's names and bytes
Every brilliant_sdk message class SHALL exist in Swift under the same name, and each SHALL pack or parse the same bytes as the Python SDK.

#### Scenario: Golden bytes
- **WHEN** each Tx class packs the SDK test suite's inputs
- **THEN** the output matches the Python SDK's bytes

#### Scenario: Parse a photo
- **WHEN** the glasses send a JPEG in 0x07 chunks and a final 0x08
- **THEN** `RxPhoto` gives one complete JPEG

### Requirement: The kit's own program speaks the SDK protocol
The kit's glasses program SHALL use the SDK's framing and the SDK's code for every message the SDK defines, and SHALL put any message the SDK lacks in one documented reserved block.

#### Scenario: Click code
- **WHEN** the wearer single-presses the button with the kit's program running
- **THEN** the phone receives 0x0B with byte 1, as `RxClick` expects

#### Scenario: Tap code
- **WHEN** the wearer double-taps
- **THEN** the phone receives 0x09 with byte 2, as `RxTap` expects

#### Scenario: LC3 microphone
- **WHEN** the microphone runs with LC3
- **THEN** its frames arrive on 0x05/0x06, as `RxAudio` expects

#### Scenario: Old program on the glasses
- **WHEN** glasses still hold the previous kit program
- **THEN** the kit replaces it on connect, and no message is misread

### Requirement: Ready-made layer keeps working
`BrilliantManager`'s public calls SHALL keep their behavior on top of the new layers.

#### Scenario: Existing app
- **WHEN** an app built on 0.10 is rebuilt against 0.11
- **THEN** it compiles, and text, photos, the microphone, the speaker and standby work as before

### Requirement: Sprites and images on Halo
The kit SHALL show indexed-colour sprites, progressive image blocks and moved sprites on Halo and Frame.

#### Scenario: Picture
- **WHEN** an app sends a PNG as a 16-colour sprite
- **THEN** the emulator's display matches the Python SDK's render pixel for pixel

### Requirement: Drawing and display settings
The kit SHALL offer lines, rectangles, circles, polygons, pixels, palette colours, fonts and brightness.

#### Scenario: Brightness
- **WHEN** an app sets brightness to 50
- **THEN** the glasses report 50

### Requirement: Rich text
The kit SHALL rasterize text in any TrueType font and lay out pages in rectangular and circular layouts.

#### Scenario: Circular page
- **WHEN** an app sends a long text as a page with the circular layout
- **THEN** no line crosses the round edge, and the remaining text goes to the next page

### Requirement: Motion sensor
The kit SHALL stream IMU readings with pitch and roll, compute a compass heading, and calibrate the magnetometer.

#### Scenario: Head tilt
- **WHEN** the emulator's IMU is tilted 30° forward
- **THEN** the pitch reads 30° ± 2°

### Requirement: All tap gestures
The kit SHALL report single, double and triple taps separately.

#### Scenario: Triple tap
- **WHEN** the wearer triple-taps
- **THEN** the triple-tap callback runs once and the single-tap callback does not

### Requirement: Camera controls
The kit SHALL set auto and manual exposure and white balance, read metering and auto-exposure results, and capture raw Bayer frames.

#### Scenario: Manual exposure
- **WHEN** an app sets a manual shutter and gain
- **THEN** the glasses apply those values, and the auto-exposure result shows them

### Requirement: Firmware update
The kit SHALL update Halo firmware over Bluetooth with progress, a test boot and a confirm step, and SHALL update Frame firmware over Nordic DFU.

#### Scenario: Halo update
- **WHEN** an app flashes a signed Halo image with test boot
- **THEN** progress reaches 100%, the glasses reboot on the new version, and after `confirm` they keep it

#### Scenario: Test boot not confirmed
- **WHEN** a test-booted Halo reboots without `confirm`
- **THEN** it comes back on the previous firmware

### Requirement: iPhone notifications on the glasses
The kit SHALL let the glasses receive iPhone notifications (ANCS), read their text and perform their actions.

#### Scenario: New message
- **WHEN** a notification arrives on the paired iPhone while the app has notifications on
- **THEN** the app is told its title and message, and can show it on the glasses

### Requirement: Sound effects
The kit SHALL play the firmware's sound-effect presets with their options.

#### Scenario: Preset
- **WHEN** an app plays "pickup" at volume 50
- **THEN** the glasses play it, and the speaker stream (if open) resumes after it

### Requirement: System calls
The kit SHALL set the glasses' clock, send LZ4-compressed data, and read memory and battery voltage.

#### Scenario: Clock
- **WHEN** an app sets the clock on connect
- **THEN** `frame.time.utc()` on the glasses is within 1 second of the phone's

### Requirement: macOS
The kit SHALL build and run on macOS as well as iOS.

#### Scenario: Mac connect
- **WHEN** a Mac app connects to the emulator and shows text
- **THEN** it behaves as on iOS

### Requirement: Developer docs
The kit SHALL document every wire code, map every brilliant_sdk name to its Swift name, and give a migration guide.

#### Scenario: Name lookup
- **WHEN** a developer looks up `send_lua` in the docs
- **THEN** the map gives its Swift name and signature
