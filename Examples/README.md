# BrilliantKit examples

brilliant_sdk's Python examples, ported to Swift on BrilliantKit. Each port keeps its
Python file's name and does the same steps in the same order. It sends the same Lua and
messages, and uses the SDK's own frame apps and pictures, copied here unchanged
(`Sources/brilliant-examples/Lua`, `Images`, `Audio`; BSD-3-Clause, see `../THIRD_PARTY_NOTICES.md`).

A Mac command-line tool (macOS 14 or later):

```bash
swift run --package-path Examples brilliant-examples list
```

```bash
swift run --package-path Examples brilliant-examples hello_world
```

```bash
swift run --package-path Examples brilliant-examples hello_world --name "Halo AB"
```

With no `--name` it connects to the first glasses it finds. Add `--emulator 18765` to
run against the virtual Halo (`Tools/halo-emulator`) instead.

`Examples/run-all.sh` runs every example the virtual Halo can run, each against a fresh
emulator, with waits cut to a tenth (`EXAMPLES_TIME_SCALE=0.1`). It taps the virtual
glasses for the tap examples, gives them a second of sound for `audio_clip`, wakes them
from standby for `wake_on_audio`, and feeds LC3 to the microphone for `audio_duplex_sprites`.
The sound examples run in real time, so `speaker_lc3` takes its 20 seconds.

## Differences from the Python

- **Long Lua lines.** The Python examples assume a desktop Bluetooth link, which takes
  up to 512 bytes a write. An iPhone link, and the virtual Halo, take 182. Where a line
  is longer (`hello_noa`, `halo_bitmap`, `imu_heading`), `Kit.lua` sends it in pieces
  into a global and runs it with `load()`.
- **Fonts.** `text_sprite_block` names Noto font files that the SDK does not ship. The
  port uses the Mac's own fonts for those scripts. `layout` uses Menlo where the Python
  names the dogicapixel font file.
- **Speaker writes.** `speaker_lc3` sends 10 LC3 frames a write and `audio_duplex_sprites`
  fills a 512-byte write in the Python; the ports put as many frames in a write as the
  link carries (4 on the virtual Halo and an iPhone).
- **Endless or interactive.** `camera_sprite_loop` takes a number of photos and stops
  (with none it loops until Ctrl+C, as in Python). `camera_extras` saves the photo
  instead of opening a viewer. `wake_on_audio` gives up after 5 minutes with no wake.
  `audio_duplex_sprites` takes a duration in seconds and `--no-images`, `--no-speaker`,
  `--volume` and `--mic-kbps`; its other flags keep the Python's defaults.
- **Prompts.** `ota_flash` takes `--yes` and `--dangerously-auto-confirm` as in Python.
  `imu_heading` takes a calibration file and a number of readings; it has no
  `--set-north`.
- **The virtual Halo.** It runs a callback only while it is running other Lua, so
  `tap` shows no taps there (`callback_error` and `multi_tap` do). On glasses,
  callbacks run on their own.
- **Replies.** Print replies are shown without the line break the glasses may end them
  with.

## All 55 SDK examples

| Example | Here | Notes |
|---|---|---|
| **brilliant_ble** | | |
| animated_drawing | ✓ | Halo only |
| callback_error | ✓ | |
| clear_display | ✓ | |
| custom_lua_functions | ✓ | fibonacci.lua |
| decompression | ✓ | the example's own LZ4 bytes |
| echo | ✓ | |
| halo_ancs_notifications | ✓ | installs ancs_notifications.lua as main.lua |
| halo_bitmap | ✓ | |
| halo_fetch_logs | ✓ | reads logs only on firmware built with `frame.log`; the virtual Halo has none |
| halo_standby | ✓ | |
| hello_noa | ✓ | |
| hello_world | ✓ | |
| ota_flash | ✓ | real glasses and a signed image only |
| reset_palette | ✓ | |
| send_break | ✓ | |
| send_remove | ✓ | |
| send_reset | ✓ | |
| stay_awake_false | ✓ | |
| stay_awake_true | ✓ | |
| tap | ✓ | |
| **brilliant_msg** | | |
| audio_clip | ✓ | saves a WAV file |
| audio_duplex_sprites | ✓ | speaker, microphone and pictures at once; saves mic.wav |
| audio_stream | – | plays through pvspeaker; `BrilliantManager` streams the microphone instead |
| audio_video_stream | – | as audio_stream |
| auto_exposure | – | Frame only; the virtual glasses are a Halo |
| camera | ✓ | saves a JPEG |
| camera_extras | ✓ | saves the photo |
| camera_sprite | ✓ | |
| camera_sprite_loop | ✓ | stops after the number given |
| code_value | ✓ | |
| compare_alignments | – | a tool across many units' calibration files, not a glasses example |
| compress_decompress | ✓ | |
| compressed_sprite_ind_png | ✓ | |
| imu | ✓ | |
| imu_calibrate | – | interactive; `MagCalibration` covers the calibration itself |
| imu_diagnostic | – | interactive hardware diagnostic |
| imu_direction_verify | – | firmware axis check on real hardware |
| imu_heading | ✓ | no `--set-north` |
| layout | ✓ | Halo only |
| live_camera_feed | – | needs an OpenCV window |
| live_camera_feed_with_params | – | Frame only, and an OpenCV window |
| manual_exposure | – | Frame only |
| metering | – | Frame only |
| multi_tap | ✓ | |
| openai_realtime | – | use `BrilliantGemini` or `BrilliantElevenLabs` for a voice conversation |
| plain_text | ✓ | |
| prog_sprite_jpg | ✓ | |
| sound_effects | ✓ | Halo only |
| speaker_lc3 | ✓ | Halo only |
| sprite_ind_png | ✓ | |
| sprite_jpg | ✓ | |
| sprite_move | ✓ | |
| text_sprite_block | ✓ | the Mac's fonts |
| tx_sound_effect | – | a helper, not an example: `TxSoundEffect` in BrilliantKit |
| wake_on_audio | ✓ | Halo only; saves a WAV file |

42 ported, 41 of them run against the virtual Halo by `run-all.sh`.
