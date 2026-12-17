# Protocol and the brilliant_sdk name map

BrilliantKit speaks brilliant_sdk's protocol since 0.11.0. A program written for
the SDK runs unchanged from Swift, and BrilliantKit's own glasses program
(`halo_app.lua`) is built on the SDK's Lua libraries, vendored byte for byte in
`Sources/BrilliantKit/Resources/sdk-lua` (commit in `VENDORED.md`;
`Tools/sdk-lua/check.sh` checks the copy).

## Layers

| Layer | brilliant_sdk (Python) | BrilliantKit (Swift) |
|---|---|---|
| Bluetooth, Lua, files | `brilliant_ble.BrilliantBle` | `BrilliantBle` |
| Messages, std libs, app | `brilliant_msg.BrilliantMsg` | `BrilliantMsg` |
| Ready-made glasses app | none | `BrilliantManager` (runs `halo_app.lua`, uses `ble` and `msg`) |

`BrilliantManager.ble` and `BrilliantManager.msg` are the layers the manager runs
on. Use them to add your own message codes next to the kit's, or use
`BrilliantBle`/`BrilliantMsg` alone to run your own glasses program.

## Wire format

As brilliant_sdk:

- A Lua line is one UTF-8 write. `0x03` breaks, `0x04` resets, `0x05` removes `main.lua`.
- A data write starts `0x01`. A message is `[0x01][code][size hi][size lo][payload…]`,
  and each further packet is `[0x01][code][payload…]`. A packet is at most
  `ble_write_size(min(max write, 512)) - 1` bytes after the `0x01`.
- The SDK's `data.lua` answers every data packet with `01 00 00`, or `01 00 01`
  when it could not take it; the phone sees `01 01 00 status`. On Halo the phone
  keeps at most `receiveBufferSize` (4096) bytes unacknowledged; on Frame it waits
  for each acknowledgement. A failed packet makes the next `waitForAcks` (or the
  manager's next send) throw `BrilliantError.messageFailed` with what Lua printed.
- File uploads are `f=frame.file.open('path','w');print(1)`, then
  `f:write("…");print(1)` chunks, then `f:close();print(nil)`, escaped and chunked
  as `upload_file_from_string`.

`Tests/BrilliantKitTests/SDKGoldenTests.swift` checks these byte for byte against
writes recorded from the SDK's own Python code (`Tools/sdk-golden/make_fixtures.py`).

## Message codes (kit protocol 6)

Codes the SDK uses keep the SDK's meaning. BrilliantKit's own messages use
`0x80`-`0x8F` (phone to glasses) and `0x90`-`0x9F` (glasses to phone), which the
SDK does not use.

### Phone to glasses (`KitCommand`)

| Code | Name | Payload | SDK |
|---|---|---|---|
| `0x0B` | `textDisplay` | `TxPlainText` (Frame) | example code |
| `0x0C` | `manualExposure` | `TxManualExpSettings` | `camera.lua`, example code |
| `0x0D` | `capture` | `TxCaptureSettings` | `camera.lua` |
| `0x0E` | `autoExposure` | `TxAutoExpSettings` | `camera.lua`, example code |
| `0x0F` | `autoExposureStep` | empty; the glasses answer `autoExposureResult` | `camera.lua`, example code |
| `0x12` | `metering` | empty; the glasses answer `metering` | `camera.lua`, example code |
| `0x20` | `hudBitmap` | sprite (Frame) | example code |
| `0x20` | (Halo) `TxSoundEffect` | `[seed UInt32][preset name]` | `sound_effects.py` example |
| `0x80` | `lensRows` | `LensLayout.payload` | kit |
| `0x81` | `buttonSeen` | empty | kit |
| `0x82` | `displayPan` | `[x, y]` | kit |
| `0x83` | `microphone` | `[on, rate/1000, codec, flags]` | kit |
| `0x84` | `speaker` | `[command, …]` | kit |
| `0x85` | `standby` | policy | kit |
| `0x86` | `wake` | empty | kit |
| `0x87` | `draw` | `[op][arguments]` repeated (`LensDrawing`, below) | kit |
| `0x88` | `sensors` | `[IMU interval in 10 ms]`, 0 stops | kit |
| `0x89` | `cameraControl` | `[1, control, value Int32]` or `[2]` (stats) | kit |
| `0x8A` | `notifications` | `[0]` off, `[1]` on, `[2, uid UInt32]` text, `[3, uid UInt32, 0 positive / 1 negative]` action, `[4, app identifier…]` app name | kit |
| `0x8B` | `soundEffect` | `[volume, duration ms UInt16, seed UInt32, preset name…]` | kit |
| `0x8C` | `system` | `[1, UTC seconds UInt32, ms UInt16, zone minutes Int16]` sets the clock; `[2]` asks for `systemInfo` | kit |

### Glasses to phone (`KitReport`)

| Code | Name | Payload | SDK |
|---|---|---|---|
| `0x01` | `ack` | `[0, status]` | `data.lua` |
| `0x05` | `micData` | PCM, or whole LC3 frames | `audio.lua` (`RxAudio`) |
| `0x06` | `micEnd` | empty | `audio.lua` (`RxAudio`) |
| `0x07` | `photoData` | JPEG bytes | `camera.lua` (`RxPhoto`) |
| `0x08` | `photoEnd` | last JPEG bytes, or empty | `camera.lua` (`RxPhoto`) |
| `0x09` | `tap` | `[1 single, 2 double, 3 triple]` | `tap.lua` (`RxTap`) |
| `0x0A` | `imu` | `[pad]`, 6 × little-endian `Float32` (compass, accelerometer) | `imu.lua` (`RxIMU`) |
| `0x0B` | `click` | `[1 single, 2 double, 3 long]` (`ClickType`) | `RxClick` |
| `0x0C` | `battery` | `[level, charging]` | `battery.lua` |
| `0x11` | `autoExposureResult` | 16 × little-endian `Float32` | `camera.lua` (`RxAutoExpResult`) |
| `0x12` | `metering` | `[spot r, g, b, matrix r, g, b]` | `camera.lua` (`RxMeteringData`) |
| `0x90` | `ready` | `[6, capabilities, firmware…]` | kit |
| `0x91` | `notice` | `[kind, text…]` | kit |
| `0x92` | `speakerStats` | 5 × big-endian `UInt32` | kit |
| `0x93` | `standbyEntered` | `[reason]` | kit |
| `0x94` | `keepalive` | `[wake source]` | kit |
| `0x95` | `micGap` | `[frames lost]` | kit |
| `0x96` | `micStarted` | `[codec, rate/1000]` | kit |
| `0x97` | `displayState` | `[brightness 0-100]` | kit |
| `0x98` | `cameraStats` | 9 × big-endian `Int32`: RGB average, minimum, maximum | kit |
| `0x99` | `notification` | `[kind, …]`, below | kit |
| `0x9A` | `systemInfo` | `[battery mV UInt16, level, charging, memory total, free, largest, Lua]`, `UInt32` each | kit |

A program that answers `ready` with a protocol below 6 (or sends the old `0x0A`
ready, with protocol 1 or 2 where an IMU reading has its pad byte 0) is stale,
and the manager uploads `halo_app.lua` again.

`ready`'s capability bits: 0 speaker, 1 echo cancelling, 2 sound wake, 3 standby,
4 display pan, 5 charging report, 6 exposure control (`frame.camera.auto`, which
Halo's firmware does not have yet), 7 picture controls (`frame.camera.mpix`).
`notice` kinds: 1 photo failed, 2 microphone lost, 3 program stopped, 4 speaker
failed, 5 lens did not wake, 6 drawing failed, 7 camera control failed,
8 notifications request refused (off, `busy`, `unavailable`, `not_subscribed`),
9 sound effect did not play, 10 system call failed.

The exposure codes are the SDK examples' (`exposure_wb_frame_app.lua`): the kit
program hands them to the SDK's `camera.lua`. Picture controls are
`frame.camera.mpix.cid` 0 `BLACK_LEVEL`, 1 `GAMMA_LEVEL`, 2 `RED_BALANCE`,
3 `BLUE_BALANCE`, 4 `JPEG_QUALITY` (`CameraControl`).

### iPhone notifications (`notification`, 0x99)

The kit program forwards `frame.ancs` once `notifications` `[1]` turns it on. All
numbers big-endian; `s1` is a string after its length byte.

| Kind | Payload after `[0x99, kind]` |
|---|---|
| 0 | `[available]` |
| 1 | `[event 0 added / 1 modified / 2 removed, uid UInt32, category, count, flags, dropped]`; flags: bit 0 silent, 1 important, 2 there before, 3 positive action, 4 negative action |
| 2 | `[uid UInt32, field, piece of text…]`, as many as needed, then field 255 with the phone's error (empty when fine). Fields: 1 app identifier, 2 title, 3 subtitle, 4 message, 5 date, 6 positive action label, 7 negative action label |
| 3 | `[error s1, app identifier s1, display name s1]` |
| 4 | `[uid UInt32, 0 positive / 1 negative, error s1]` |

The phone allows one request at a time. Halo asks for the title and subtitle up
to 64 bytes and the message up to 256.

The clock: the program keeps its own timers on the clock it started with, so
setting `frame.time.utc` does not fire them.

### Drawing (`draw`, 0x87)

`BrilliantManager.draw(_:)` sends `LensDrawing`s as `[op][arguments]`, repeated.
Numbers are big-endian, colours `0xRRGGBB` in 3 bytes, positions 1-based as in
`frame.display`. A drawing the glasses cannot do comes back as `notice` kind 6.

| Op | Drawing | Arguments |
|---|---|---|
| 0 | `clear` | none |
| 1 | `pixel` | x, y (u16), colour |
| 2 | `line` | x0, y0, x1, y1 (u16), colour |
| 3 | `rect` | x, y, width, height (u16), colour, filled (u8) |
| 4 | `circle` | x, y, radius (u16), colour, filled (u8) |
| 5 | `polygon` | count (u8), count × (x, y) (u16), colour |
| 6 | `text` | x, y (u16), colour, font, size, scale (u8), length (u16), UTF-8 |
| 7 | `paletteColor` | index, r, g, b (u8) |
| 8 | `sprite` | x, y (u16), palette offset (u8), length (u16), `TxSprite.pack()` |
| 9 | `brightness` | 0-100 (u8) |
| 10 | (`brightness()`) | none; the glasses answer `displayState` |

Compressed sprites are LZ4 frames, decompressed on the glasses with
`frame.compression`.

## Name map

Every public BrilliantKit type. "Kit" means brilliant_sdk has no counterpart.

### brilliant_ble → `BrilliantBle`

| Python | Swift |
|---|---|
| `BrilliantBle(…)`, `connect(name=, timeout=, print_response_handler=, data_response_handler=, disconnect_handler=)` | `BrilliantBle(transport:)`, `connect(name:timeout:printResponseHandler:dataResponseHandler:disconnectHandler:)` |
| `disconnect()`, `is_connected()` | `disconnect()`, `isConnected` |
| `BrilliantDeviceType` | `BrilliantDeviceType` (`.halo`, `.frame`, `.unknown`) |
| `max_lua_payload()`, `max_data_payload()`, `ble_write_size` | `maxLuaPayload()`, `maxDataPayload()`, `BrilliantBle.bleWriteSize(_:)` |
| `receive_buffer_size` | `receiveBufferSize` |
| `send_lua(string, await_print=)` | `sendLua(_:awaitPrint:timeout:)` |
| `send_data(data, await_data=)` | `sendData(_:awaitData:timeout:)` |
| `send_message(code, payload)` | `sendMessage(_:_:)` |
| `wait_for_acks()` | `waitForAcks(timeout:)` |
| `send_audio(data)` | `sendAudio(_:)` |
| `send_break_signal()`, `send_reset_signal()`, `send_remove_signal()` | `sendBreakSignal()`, `sendResetSignal()`, `sendRemoveSignal()`; codes in `BrilliantSignal` |
| `upload_file(local, frame_file)`, `upload_file_from_string(content, frame_file)` | `uploadFile(_:framePath:)`, `uploadFileFromString(_:framePath:)` |
| `drain_print_channel()` | `drainPrintChannel(quiet:maxTotal:)` |
| `frame.ancs.*` (Lua) | `setNotifications(_:)`, `onNotification`, `onNotificationsAvailable`, `notificationText(_:)`, `perform(_:on:)`, `appName(for:)` |
| `TxSoundEffect` (example), `frame.sound.play_async` | `TxSoundEffect`, `playSound(_:volume:duration:seed:)`, `SoundEffect` |
| `frame.time.utc`, `frame.time.zone` | `setClock(to:timeZone:)`, `setsClockOnConnect` |
| `frame.battery_voltage`, `frame.memory` | `systemInfo()` (`GlassesSystemInfo`) |
| `send_data(lz4.frame.compress(data))` | `sendCompressedData(_:awaitData:timeout:)` |
| `ota_flash_firmware(firmware, progress_handler=, confirm=, reboot=, chunk_size=)`, `ota_confirm()` | `otaFlashFirmware(_:progress:confirm:reboot:chunkSize:)`, `otaConfirm()`; kit: `otaImageState()` |
| `_smp`: `SmpClient`, `cbor_encode`, `cbor_decode`, `OtaError` | `SMPClient`, `CBOR` (`encoded()`, `CBOR.decode(_:)`), `SMP`, `OTAError` |
| Flutter `BrilliantDfuDevice.updateFirmware` (Frame) | `FrameDFU.update(_:over:progress:)`, `FrameDFU.Package`, `BluetoothDFUChannel`, `FrameDFUChannel` (untested on a real Frame) |
| file listing helpers | `listFiles(_:)` → `[GlassesFile]`, `removeFile(_:)`, `renameFile(_:to:)`, `makeDirectory(_:)`, `readFile(_:)` |
| print and data handlers | `printResponseHandler`, `dataResponseHandler`, `disconnectHandler` |
| Bleak | `GlassesTransport` (protocol), `GlassesTransportEvent`, `DiscoveredGlasses`, `BrilliantUUIDs`; `EmulatorTransport` (kit: a virtual Halo over TCP) |

### brilliant_msg → `BrilliantMsg`

| Python | Swift |
|---|---|
| `BrilliantMsg()`, `connect(initialize=, name=)`, `disconnect()`, `is_connected()` | `BrilliantMsg(ble:)`, `connect(initialize:name:)`, `disconnect()`, `isConnected` |
| `print_short_text(text)` | `printShortText(_:)` |
| `upload_stdlua_libs(lib_names, minified=)` | `uploadStdLuaLibs(_:minified:)`; `BrilliantMsg.stdLuaLib(_:minified:)` reads one |
| `upload_frame_app(local_filename, frame_filename=)` | `uploadFrameApp(_:frameFilename:)`, `uploadFrameApp(source:frameFilename:)` |
| `start_frame_app(frame_app_name=, await_print=)`, `stop_frame_app(reset=)` | `startFrameApp(_:awaitPrint:)`, `stopFrameApp(reset:)` |
| `attach_print_response_handler(handler)`, `detach_print_response_handler()` | `attachPrintResponseHandler(_:)`, `detachPrintResponseHandler()` |
| `send_message(code, payload)` | `sendMessage(_:_:)` with `Data` or any `TxMessage` |
| `register_data_response_handler(subscriber, codes, handler)`, `unregister_data_response_handler(subscriber)` | `registerDataResponseHandler(_:codes:handler:)`, `unregisterDataResponseHandler(_:)`; also `messages(codes:)` as an `AsyncStream` |
| `TxPlainText`, `TxCode`, `TxCaptureSettings` (`pack()`) | `TxPlainText`, `TxCode`, `TxCaptureSettings` (`pack()`), all `TxMessage` |
| `RxPhoto`, `RxAudio` (`to_wav_bytes`), `RxTap`, `RxClick`, click types | `RxPhoto`, `RxAudio` (`toWavBytes`), `RxTap`, `RxClick`, `ClickType` |
| `TxSprite` (`from_indexed_png_bytes`, `from_image_bytes`, `bpp`, `pack()`) | `TxSprite` (`fromIndexedPngBytes(_:compress:)`, `fromImageBytes(_:maxPixels:compress:)`, `fromImage(_:maxPixels:compress:)`, `bpp`, `pack()`); `SpriteError` |
| `TxSpriteCoords`, `TxImageSpriteBlock` (`sprite_lines`) | `TxSpriteCoords`, `TxImageSpriteBlock` (`spriteLines`) |
| `TxTextSpriteBlock` (`create_text_sprites`) | `TxTextSpriteBlock` (`createTextSprites(_:)`) |
| `TextLayout`, `RectangularTextLayout`, `CircularTextLayout` (`get_line_layout`) | `TextLayout` (protocol), `RectangularTextLayout`, `CircularTextLayout` (`lineLayout(lineY:lineHeight:)`); `TextAlign` |
| `TxTextPage` (`measure_next_page`, `rasterize_next_page`, `has_more_text`), `PageData` (`rasterize`, `pack`, `to_png_bytes`) | `TxTextPage` (`measureNextPage()`, `rasterizeNextPage()`, `hasMoreText`), `PageData` (`rasterize()`, `pack()`, `pngData()`, `lineOffsets`) |
| `lz4.frame` (a dependency) | `LZ4` (`compressFrame(_:)`, `decompressFrame(_:)`) |
| `RxIMU`, `IMUData`, `IMURawData`, `SensorBuffer` | `RxIMU`, `IMUData`, `IMURawData`, `Vector3` |
| `heading`: `basic_heading`, `tilt_compensated_heading`, `apply_declination`, `degrees_to_cardinal` | `Heading.basicHeading`, `tiltCompensatedHeading`, `applyDeclination`, `degreesToCardinal` |
| `calibration`: `MagCalibration` (`apply`, `heading`, `save`, `load`), `HALO_DEFAULT_ALIGNMENT`, `fit_hard_iron`, `solve_heading_offset`, `compute_calibration` | `MagCalibration` (same JSON file), `haloDefaultAlignment`, `fitHardIron`, `solveHeadingOffset`, `computeCalibration` |
| `TxAutoExpSettings`, `TxManualExpSettings` | `TxAutoExpSettings`, `TxManualExpSettings` |
| `RxAutoExpResult`, `RxMeteringData` | `RxAutoExpResult` → `AutoExpResult`, `RxMeteringData` → `MeteringData` |

### Audio

| Python | Swift |
|---|---|
| `lc3py` encoder and decoder | `LC3Encoder`, `LC3Decoder`, `LC3Configuration`, `LC3Error` |
| resampling in examples | `AudioUpsampler` (kit) |

### Kit only

| Swift | What it is |
|---|---|
| `BrilliantManager` | Connects, uploads and runs `halo_app.lua`, and gives the lens, microphone, camera, speaker, buttons, battery and standby as Swift calls. |
| `KitCommand`, `KitReport` | The message codes above. |
| `BrilliantConnectionState`, `BrilliantError` | Connection state and errors. |
| `HaloCapabilities`, `HaloFirmware`, `HaloFirmwareVersion` | What the running program and firmware can do, and update advice. |
| `HaloMicrophoneCodec` | PCM or LC3 from the glasses' microphone. |
| `HaloSpeaker`, `HaloSpeakerStats` | Speaker streaming and its counters. |
| `HaloPowerState`, `HaloStandbyPolicy`, `HaloWakeSource` | Standby and wake. |
| `HaloPan` | Moving the lens image. |
| `LensLayout`, `LensRow`, `LensColor` | Text rows for the lens. |
| `FrameBitmap`, `HUDRenderer`, `HUDMicState`, `HUDCameraState` | 1-bit bitmaps (`displayBitmap`, Halo and Frame). |
| `LensDrawing`, `LensPoint`, `LensFont` | Drawing on Halo's lens: `draw(_:)`, `showSprite`, `showTextPage`, `setBrightness`, `brightness()`. |
| `CameraControl`, `CameraStats` | Halo's picture controls: `setCameraControl`, `cameraStats()`. Motion: `startIMU`, `stopIMU`, `onIMU`; taps: `onTap`, `onDoubleTap`, `onTripleTap`. |
| `GlassesStatus`, `GlassesStatusPill`, `GlassesStatusSection` | SwiftUI status and pairing views. |
| `GlassesFile` | An entry from `listFiles`. |

## Moving from 0.10 to 0.11

Breaking, for apps that used the codes or the manager's internals. Apps that only
use `BrilliantManager`'s calls and callbacks need no change.

- `BrilliantMessageType` and `BrilliantButtonEvent` are gone. Use `KitReport`,
  `KitCommand` and `ClickType`. Taps are `KitReport.tap` with `[1]`, `[2]` or `[3]`.
- `BrilliantManager.packets(…)` is gone; `BrilliantBle.messagePackets(_:_:packetSize:)`
  builds SDK packets (without the leading `0x01`).
- The old continuation (`0x7F`) and reset (`0x7E`) packets are gone: messages use
  SDK framing and every packet is acknowledged.
- LC3 microphone packets no longer start with a sequence number. The glasses send
  `micStarted` with the codec first, whole frames on `micData`, and `micGap` with
  the number of frames they could not send; the manager conceals them as before.
- `photoEnd` carries no size; a photo is checked by its JPEG start and end markers.
- The glasses program is `halo_app.lua` plus the SDK's `data.min.lua` and
  `camera.min.lua`. A pair still running a 0.10 program is detected as stale and
  updated on the next connect.
- `LuaUploadEncoder` is gone; use `BrilliantBle.uploadFileFromString`.
- New: `BrilliantError.messageFailed` and `BrilliantError.luaError`.
- On Frame, `takePhoto` now sends `TxCaptureSettings` and `showText` sends `TxPlainText`.
  Frame apps still supply their own `frame_app.min` (see the README); the other SDK
  libraries are now bundled.
