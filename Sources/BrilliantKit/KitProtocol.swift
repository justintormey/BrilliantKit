import Foundation

/// Messages the phone sends to the kit's glasses program (`halo_app.lua`), or to a
/// Frame program the app bundles. Framed by `BrilliantBle.sendMessage`.
///
/// A code the SDK's Lua libraries use keeps the SDK's meaning. 0x80 to 0x8F are
/// the kit's own; the SDK uses nothing above 0x7F. The table is in
/// `docs/protocol.md`.
public enum KitCommand: UInt8, Sendable, CaseIterable {
    /// Frame: `TxPlainText` for the app's Frame program.
    case textDisplay = 0x0B
    /// `TxManualExpSettings` (SDK `camera.lua`; firmware with `frame.camera.auto`).
    case manualExposure = 0x0C
    /// `TxAutoExpSettings` (SDK `camera.lua`; firmware with `frame.camera.auto`).
    case autoExposure = 0x0E
    /// Empty: run one auto exposure step and send `autoExposureResult`.
    case autoExposureStep = 0x0F
    /// Empty: send `metering` (SDK `camera.lua`).
    case metering = 0x12
    /// `TxCaptureSettings`: take a photo (SDK `camera.lua`).
    case capture = 0x0D
    /// Frame: a 1-bit bitmap for the app's Frame program.
    case hudBitmap = 0x20
    /// Halo: a whole screen of text rows, `[x][y][colour][length][text]` repeated.
    case lensRows = 0x80
    /// Halo: the phone is handling the press (else the lens says it is not answering).
    case buttonSeen = 0x81
    /// Halo: `[x + 50][y + 50]`, where the picture sits in view.
    case displayPan = 0x82
    /// Halo: `[on][rate/1000][codec][flags]`; flags bit0 echo cancelling, bit1 voice filter, bit2 quiet.
    case microphone = 0x83
    /// Halo: `[op][volume][gain][budget]`; op 0 stop, 1 start, 2 flush, 3 stats.
    case speaker = 0x84
    /// Halo: `[flags][rate/1000][codec][mic flags][idle s]`. Flags: bit0 sound wake,
    /// bit1 listen on wake, bit2 now (else the idle policy; idle 0 is off).
    case standby = 0x85
    /// Halo: empty; any write wakes standby.
    case wake = 0x86
    /// Halo: the app's own drawing, `[op][arguments]` repeated (`LensDrawing`); op 10 asks for `displayState`.
    case draw = 0x87
    /// Halo: `[IMU interval in 10 ms]`; 0 stops the IMU readings.
    case sensors = 0x88
    /// Halo: `[1][control][value Int32 BE]` sets a picture control; `[2]` asks for `cameraStats`.
    case cameraControl = 0x89
    /// Halo: `[0]` off, `[1]` on, `[2][uid u32]` text, `[3][uid u32][0 positive, 1 negative]`
    /// performs an action, `[4][app identifier]` the app's name. Answers are `notification` reports.
    case notifications = 0x8A
    /// Halo: `[volume 0-100][duration ms u16][seed u32][preset name]` plays a sound effect.
    case soundEffect = 0x8B
    /// Halo: `[1][UTC seconds u32][ms u16][zone minutes i16]` sets the clock; `[2]` asks for `systemInfo`.
    case system = 0x8C
}

/// Messages from the kit's glasses program. Codes from the SDK's Lua libraries
/// keep their SDK meaning, so `RxAudio`, `RxPhoto`, `RxTap` and `RxClick` read
/// them as they are; 0x90 to 0x9F are the kit's own.
public enum KitReport: UInt8, Sendable, CaseIterable {
    /// data.lua's per-packet acknowledgement, `[0x00][status]`. `BrilliantBle` uses it.
    case ack = 0x01
    /// Microphone sound (SDK `audio.lua`): PCM, or whole LC3 frames, as `micStarted` said.
    case micData = 0x05
    /// The microphone stopped (SDK `audio.lua`).
    case micEnd = 0x06
    /// Part of a photo (SDK `camera.lua`).
    case photoData = 0x07
    /// The end of a photo (SDK `camera.lua`), empty.
    case photoEnd = 0x08
    /// A tap, `[1 single, 2 double, 3 triple]` (SDK `tap.lua`).
    case tap = 0x09
    /// An IMU reading, `[pad][6 × Float32 LE]` (SDK `imu.lua`, `RxIMU`).
    case imu = 0x0A
    /// A press of Halo's button, `[ClickType]` (SDK `RxClick`).
    case click = 0x0B
    /// `[level 0-100][charging 0/1]` (SDK `battery.lua`, plus the charging byte).
    case battery = 0x0C
    /// 16 × Float32 LE (SDK `camera.lua`, `RxAutoExpResult`).
    case autoExposureResult = 0x11
    /// `[spot r g b][matrix r g b]` (SDK `camera.lua`, `RxMeteringData`).
    case metering = 0x12
    /// The kit program started: `[protocol][capabilities][firmware version]`.
    case ready = 0x90
    /// Something went wrong on the glasses: `[code][text]`.
    case notice = 0x91
    /// Speaker counters, 5 × UInt32 big-endian: the answer to a flush or stats request.
    case speakerStats = 0x92
    /// The glasses went to standby: `[charging 0/1]`.
    case standbyEntered = 0x93
    /// `[HaloWakeSource]`; 0 is the standby heartbeat.
    case keepalive = 0x94
    /// `[frames]`: LC3 microphone frames the glasses could not send.
    case micGap = 0x95
    /// `[codec][rate/1000]`: a microphone stream starts; its sound follows on `micData`.
    case micStarted = 0x96
    /// `[brightness 0-100]`: the answer to `BrilliantManager.brightness()`.
    case displayState = 0x97
    /// 9 × Int32 BE: the last frame's RGB average, minimum and maximum.
    case cameraStats = 0x98
    /// iPhone notifications, by the second byte: 0 availability, 1 an event, 2 a piece of a
    /// notification's text (field 255 ends it), 3 an app's name, 4 an action's result.
    case notification = 0x99
    /// `[battery mV u16][level][charging][memory total][free][largest][lua]`, u32 each.
    case systemInfo = 0x9A
}

/// The kit program's protocol version, sent in `KitReport.ready`. A program that
/// reports less is replaced.
let kitProtocolVersion: UInt8 = 6
