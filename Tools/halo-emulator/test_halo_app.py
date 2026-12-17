"""Runs the real halo_app.lua in Brilliant's emulator.

The emulator does not model Bluetooth timing, pairing, memory limits or real
audio, so a pass here is not a pass on glasses.
"""
import io
import struct
import time
from pathlib import Path

import pytest
from halo_ext import ExtHaloEmulator as HaloEmulator
from PIL import Image

RESOURCES = Path(__file__).parents[2] / "Sources/BrilliantKit/Resources"
APP = RESOURCES / "halo_app.lua"
LIBS = [RESOURCES / "sdk-lua" / name for name in ("data.min.lua", "camera.min.lua", "imu.min.lua")]
# Glasses to phone: the SDK's codes, then the kit's own (KitReport in Swift)
ACK = 0x01
MIC_DATA, MIC_END, PHOTO_DATA, PHOTO_END = 5, 6, 7, 8
TAP, CLICK, BATTERY, IMU = 0x09, 0x0B, 0x0C, 0x0A
AUTOEXP_RESULT, METERING = 0x11, 0x12
READY, NOTICE, SPEAKER_STATS, STANDBY_ENTERED, KEEPALIVE = 0x90, 0x91, 0x92, 0x93, 0x94
MIC_GAP, MIC_STARTED, DISPLAY_STATE, CAMERA_STATS = 0x95, 0x96, 0x97, 0x98
# Phone to glasses: TxCaptureSettings, then the kit's own (KitCommand in Swift)
TAKE_PHOTO = 0x0D
MANUAL_EXPOSURE, AUTO_EXPOSURE, AUTO_EXPOSURE_STEP = 0x0C, 0x0E, 0x0F
SCREEN, BUTTON_SEEN, PAN, MIC, SPEAKER, STANDBY, WAKE = 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86
DRAW, SENSE, CAMERA_CONTROL = 0x87, 0x88, 0x89
NOTIFICATIONS, SOUND, SYSTEM, SOUND_EFFECT = 0x8A, 0x8B, 0x8C, 0x20
ANCS, SYSTEM_INFO = 0x99, 0x9A
# TxCaptureSettings(resolution=640, quality_index=2).pack()
PHOTO = bytes([2, 0x01, 0x40, 0x00, 0x8C, 0])


def install(emu):
    """The program and the SDK libraries it requires, as BrilliantManager uploads them."""
    for path in [APP, *LIBS]:
        emu.load_file(path)


def message(kind, payload=b""):
    """One packet: data.lua's first packet, [code][size hi][size lo][payload]."""
    return bytes([kind]) + struct.pack(">H", len(payload)) + payload


def sdk_packets(kind, payload, packet_size):
    """A message as brilliant_ble's send_message() splits it, without the 0x01 marker."""
    packets = [bytes([kind]) + struct.pack(">H", len(payload)) + payload[:packet_size - 3]]
    rest = payload[packet_size - 3:]
    while rest:
        packets.append(bytes([kind]) + rest[:packet_size - 1])
        rest = rest[packet_size - 1:]
    return packets


def screen(*rows):
    body = b"".join(bytes([x, y, color, len(t)]) + t.encode() for x, y, color, t in rows)
    return message(SCREEN, body)


def until(check, seconds=3.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if check():
            return True
        time.sleep(0.01)
    return False


# Every test runs the program under a strict _G: reading or creating a global
# that does not exist is an error. A local used above its declaration compiles
# to a global read, which on the glasses fails silently inside try().
# The SDK's own libraries (vendored unmodified) set a few globals of their own.
SDK_GLOBALS = ("rc", "err", "send_data", "update_if_present")
STRICT_GLOBALS = """
local sdk = {""" + ", ".join(f"{name} = true" for name in SDK_GLOBALS) + """}
setmetatable(_G, {
    __index = function(_, k) if sdk[k] then return nil end error('undefined global ' .. tostring(k), 2) end,
    __newindex = function(t, k, v) if sdk[k] then rawset(t, k, v) return end error('new global ' .. tostring(k), 2) end,
})
"""


def boot(sandbox, body, globals_lua=""):
    """Writes boot.lua: test overrides, then the strict _G, then `body`."""
    (Path(sandbox) / "boot.lua").write_text(globals_lua + "\n" + STRICT_GLOBALS + body)
    return "boot.lua"


class Halo:
    def __init__(self, sandbox, globals_lua="", before_start=None):
        self.printed = []
        self.emu = HaloEmulator(sandbox, print_handler=self.printed.append)
        install(self.emu)
        if before_start:
            before_start(self.emu)
        self.emu.start(boot(sandbox, "require('halo_app')\n", globals_lua))
        assert until(lambda: self.sent(READY)), (self.printed, self.emu.get_error())

    def sent(self, kind):
        return [p for p in self.emu.get_bluetooth_sent() if p and p[0] == kind]

    def acks(self):
        return [p for p in self.emu.get_bluetooth_sent() if p in (b"\x01\x00\x00", b"\x01\x00\x01")]

    def send(self, data):
        self.emu.inject_bluetooth_data(data)

    def lit(self):
        picture = self.emu.get_framebuffer().convert("L")
        return {(i % 256, i // 256) for i, v in enumerate(picture.getdata()) if v}


@pytest.fixture
def halo(tmp_path):
    h = Halo(tmp_path)
    yield h
    error = h.emu.get_error()
    stopped = [n for n in h.sent(NOTICE) if n[1] == 3]
    h.emu.stop()
    assert error is None
    assert not stopped, stopped  # the program never ended by itself
    assert not [p for p in h.printed if "global" in p], h.printed


def test_ready_message_and_battery(halo):
    ready = halo.sent(READY)[0]
    assert ready[1] == 6
    assert ready[2] & 128  # the emulator has picture controls
    assert not ready[2] & 64  # but no exposure control
    assert ready[2] & 0b10  # the emulator has an echo canceller
    assert ready[3:].decode() == "0.8.34-emulator"
    assert until(lambda: halo.sent(BATTERY))
    assert halo.sent(BATTERY)[0][1] == 85


def test_each_press_and_tap_is_reported_once_with_sdk_codes(halo):
    halo.emu.inject_button_single()
    halo.emu.inject_button_double()
    halo.emu.inject_button_long()
    for kind in ("single", "double", "triple"):
        halo.emu.inject_imu_tap(kind)
    assert until(lambda: len(halo.sent(CLICK)) == 3 and len(halo.sent(TAP)) == 3)
    time.sleep(0.2)
    # RxClick: [0x0B][1 single, 2 double, 3 long]; tap.lua: [0x09][1 single, 2 double, 3 triple]
    assert halo.sent(CLICK) == [bytes([CLICK, 1]), bytes([CLICK, 2]), bytes([CLICK, 3])]
    assert halo.sent(TAP) == [bytes([TAP, 1]), bytes([TAP, 2]), bytes([TAP, 3])]


def test_second_screen_leaves_nothing_behind(halo):
    halo.send(screen((40, 60, 0, "LONG FIRST"), (40, 84, 0, "SECOND ROW")))
    assert until(halo.lit)
    time.sleep(0.1)
    halo.send(screen((100, 60, 0, "HI")))
    time.sleep(0.3)
    after = halo.lit()
    assert after and all(60 <= y < 80 and x >= 100 for x, y in after)
    halo.send(screen())
    assert until(lambda: not halo.lit())


def test_no_sound_until_the_mic_is_started_and_none_after(halo):
    halo.emu.inject_microphone_data(b"\x01\x02" * 2000)
    time.sleep(0.3)
    assert not halo.sent(MIC_DATA)
    halo.send(message(MIC, b"\x01\x10"))
    time.sleep(0.1)
    sound = bytes(range(256)) * 40
    halo.emu.inject_microphone_data(sound)
    heard = lambda: b"".join(p[1:] for p in halo.sent(MIC_DATA))
    assert until(lambda: sound in heard())
    assert all(len(p) <= 241 and len(p) % 2 == 1 for p in halo.sent(MIC_DATA))
    halo.send(message(MIC, b"\x00"))
    assert until(lambda: halo.sent(MIC_END))
    count = len(halo.sent(MIC_DATA))
    halo.emu.inject_microphone_data(sound)
    time.sleep(0.3)
    assert len(halo.sent(MIC_DATA)) == count


def test_photo_arrives_whole_while_the_mic_runs(halo):
    halo.send(message(MIC, b"\x01\x10"))
    time.sleep(0.1)
    halo.send(message(TAKE_PHOTO, PHOTO))
    halo.emu.inject_microphone_data(b"\x05\x06" * 4000)
    assert until(lambda: halo.sent(PHOTO_END), 8)
    jpeg = b"".join(p[1:] for p in halo.sent(PHOTO_DATA))
    assert halo.sent(PHOTO_END) == [bytes([PHOTO_END])]  # empty, as camera.lua sends it
    assert Image.open(io.BytesIO(jpeg)).size == (640, 480)
    assert until(lambda: sum(len(p) - 1 for p in halo.sent(MIC_DATA)) == 8000)
    assert until(lambda: halo.emu._camera._active is False)


def test_failed_photo_says_so_and_the_next_one_works(halo):
    halo.emu.inject_camera_capture_error()
    halo.send(message(TAKE_PHOTO, PHOTO))
    assert until(lambda: halo.sent(NOTICE))
    assert halo.sent(NOTICE)[0][1] == 1
    assert not halo.sent(PHOTO_END)
    halo.send(message(TAKE_PHOTO, PHOTO))
    assert until(lambda: halo.sent(PHOTO_END), 8)


def test_phone_taking_the_mic_is_reported(halo):
    halo.send(message(MIC, b"\x01\x10"))
    time.sleep(0.1)
    halo.emu.set_le_audio_active(mic=True)
    assert until(lambda: halo.sent(NOTICE))
    assert halo.sent(NOTICE)[0][1] == 2
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(CLICK))


def test_losing_the_phone_stops_mic_and_camera(halo):
    halo.send(message(MIC, b"\x01\x10"))
    halo.send(message(TAKE_PHOTO, PHOTO))
    time.sleep(0.1)
    halo.emu.set_bluetooth_connected(False)
    assert until(lambda: halo.emu._microphone._streaming is False)
    assert until(lambda: halo.emu._camera._active is False)
    assert until(halo.lit)
    assert until(lambda: not halo.lit(), 6)


def test_unanswered_press_is_shown_and_answered_press_is_not(halo):
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(CLICK))
    halo.send(message(BUTTON_SEEN))
    time.sleep(4.5)
    assert not halo.lit()
    halo.emu.inject_button_single()
    assert until(halo.lit, 6)


def test_damaged_messages_are_ignored(halo):
    for junk in (b"", b"\x21", b"\x21\x00", b"\x21\x00\x09abc", b"\xff\x00\x00", screen((0, 0, 99, "X"))[:-1]):
        halo.send(junk)
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(CLICK))


@pytest.mark.parametrize("error, crashed", [("interrupted", False), ("boom", True)])
@pytest.mark.parametrize("calls_before", [1, 5, 60])
def test_a_break_or_crash_leaves_nothing_on(tmp_path, error, crashed, calls_before):
    """Halo raises a break once, inside whatever is running. Here it lands in
    frame.bluetooth.is_connected or frame.sleep, with the mic and camera on."""
    printed = []
    emu = HaloEmulator(tmp_path, print_handler=printed.append)
    install(emu)
    emu.start(boot(tmp_path, f"""
        local sleep, left, started = frame.sleep, nil, false
        local send = frame.bluetooth.send
        frame.bluetooth.send = function(data)
            if left then left = left - 1 end
            if left == 0 then left = nil error('{error}', 0) end
            return send(data)
        end
        frame.sleep = function(t)
            if frame.camera.is_awake() and not started then started = true left = {calls_before} end
            if left then left = left - 1 end
            if left == 0 then left = nil error('{error}', 0) end
            return sleep(t)
        end
        require('halo_app')
        print('command line')
    """))
    sent = lambda kind: [p for p in emu.get_bluetooth_sent() if p and p[0] == kind]
    assert until(lambda: sent(READY)), printed
    emu.inject_bluetooth_data(message(MIC, b"\x01\x10"))
    emu.inject_bluetooth_data(message(TAKE_PHOTO, PHOTO))
    emu.inject_microphone_data(b"\x01\x02" * 50000)
    if crashed and calls_before != 1:
        time.sleep(1)  # a failed send is retried, so a crash there is survivable
    else:
        assert until(lambda: "command line" in printed, 5), printed
    if "command line" in printed:
        assert emu._microphone._streaming is False
        assert emu._camera._active is False
        assert emu._bluetooth._receive_cb is None
        assert bool([n for n in sent(NOTICE) if n[1] == 3]) is crashed
    emu.stop()


def test_long_mixed_use(halo):
    """Compressed soak: 300 screens, 60 presses, 10 photos, mic on throughout."""
    halo.send(message(MIC, b"\x01\x10"))
    for i in range(300):
        halo.send(screen((60, 60, 0, f"ROW {i}"), (60, 84, 1, "x" * (i % 9))))
        halo.emu.inject_microphone_data(b"\x07\x08" * 320)
        if i % 5 == 0:
            halo.emu.inject_button_single()
            halo.send(message(BUTTON_SEEN))
        if i % 30 == 0:
            before = len(halo.sent(PHOTO_END))
            halo.send(message(TAKE_PHOTO, PHOTO))
            assert until(lambda: len(halo.sent(PHOTO_END)) == before + 1, 8)
        time.sleep(0.02)
    assert until(lambda: len(halo.sent(CLICK)) == 60)
    assert until(lambda: sum(len(p) - 1 for p in halo.sent(MIC_DATA)) == 300 * 640)
    assert not halo.sent(NOTICE)
    assert halo.printed == []


def test_lc3_mic_sends_whole_frames_in_order(halo):
    halo.send(message(MIC, bytes([1, 16, 1, 3])))
    mic = halo.emu._microphone
    assert until(lambda: mic._streaming)
    assert mic._use_lc3 and mic._aec and mic._voice
    assert mic.started_with == {"aec": True, "voice": True}  # start{} asks, not only the aec() after it
    assert mic._lc3_frame_bytes == 40
    assert 7 in halo.emu._sound.tones
    assert halo.sent(MIC_STARTED) == [bytes([MIC_STARTED, 1, 16])]  # LC3 at 16 kHz follows
    sound = bytes((i * 37 + 11) % 256 for i in range(10 * 40 + 17))
    at = 0
    for size in (13, 61, 7, 99, 40, 1, 83, 113):  # reads that end mid-frame
        halo.emu.inject_microphone_data(sound[at:at + size])
        at += size
        time.sleep(0.03)
    assert at == len(sound)
    lc3 = lambda: halo.sent(MIC_DATA)
    assert until(lambda: sum(len(p) - 1 for p in lc3()) == 400)
    time.sleep(0.2)
    packets = lc3()
    # The SDK's framing: [0x05][whole LC3 frames], as audio_duplex_sprites_frame_app.lua
    assert all((len(p) - 1) % 40 == 0 and len(p) - 1 >= 40 for p in packets)
    assert all(len(p) <= halo.emu._bluetooth.max_length() for p in packets)
    assert b"".join(p[1:] for p in packets) == sound[:400]
    assert not halo.sent(MIC_GAP)
    halo.send(message(MIC, b"\x00"))
    assert until(lambda: halo.sent(MIC_END))


def test_lc3_mic_fills_packets(halo):
    halo.send(message(MIC, bytes([1, 16, 1, 3])))
    assert until(lambda: halo.emu._microphone._streaming)
    sound = bytes(i % 251 for i in range(300 * 240))
    for at in range(0, len(sound), 4800):
        halo.emu.inject_microphone_data(sound[at:at + 4800])
        time.sleep(0.02)
    assert until(lambda: sum(len(p) - 1 for p in halo.sent(MIC_DATA)) == len(sound), 8)
    packets = halo.sent(MIC_DATA)
    assert max(len(p) for p in packets) == 241  # 6 frames: as many as one packet holds
    assert b"".join(p[1:] for p in packets) == sound


def test_lc3_frames_that_cannot_go_are_counted(tmp_path):
    """A send that fails for good is reported as a gap before the next frames."""
    h = Halo(tmp_path, globals_lua="""
        local send, since, done = frame.bluetooth.send, nil, false
        frame.bluetooth.send = function(data)
            if data:byte(1) == 0x05 and #data > 1 and not done then
                since = since or frame.time.utc()
                if frame.time.utc() - since < 0.3 then error('busy') end
                done = true
            end
            return send(data)
        end
    """)
    h.send(message(MIC, bytes([1, 16, 1, 3])))
    assert until(lambda: h.emu._microphone._streaming)
    h.emu.inject_microphone_data(bytes(40 * 6))   # one packet: lost
    time.sleep(0.4)
    h.emu.inject_microphone_data(bytes(40 * 2))   # the next one goes, after the gap report
    assert until(lambda: h.sent(MIC_GAP), 3)
    assert h.sent(MIC_GAP)[0] == bytes([MIC_GAP, 6])
    sent = [p for p in h.emu.get_bluetooth_sent() if p[0] in (MIC_GAP, MIC_DATA)]
    assert sent.index(h.sent(MIC_GAP)[0]) < sent.index(h.sent(MIC_DATA)[0])
    h.emu.stop()


def test_pcm_mic_unchanged_for_two_byte_message(halo):
    halo.send(message(MIC, b"\x01\x10"))
    mic = halo.emu._microphone
    assert until(lambda: mic._streaming)
    assert not mic._use_lc3 and not mic._aec and not mic._voice
    sound = bytes(range(256)) * 4
    halo.emu.inject_microphone_data(sound)
    assert until(lambda: b"".join(p[1:] for p in halo.sent(MIC_DATA)) == sound)
    assert halo.sent(MIC_STARTED) == [bytes([MIC_STARTED, 0, 16])]  # PCM at 16 kHz


def test_pcm_mic_with_four_byte_message_and_quiet_start(halo):
    halo.send(message(MIC, bytes([1, 8, 0, 4])))
    mic = halo.emu._microphone
    assert until(lambda: mic._streaming)
    assert not mic._use_lc3
    time.sleep(0.1)
    assert halo.emu._sound.tones == []
    halo.emu.inject_microphone_data(b"\x01\x02" * 100)
    assert until(lambda: sum(len(p) - 1 for p in halo.sent(MIC_DATA)) == 200)


def test_lc3_mic_restarts_only_for_a_new_config(halo):
    mic = halo.emu._microphone
    halo.send(message(MIC, bytes([1, 16, 1, 3])))
    assert until(lambda: mic.starts == 1)
    halo.send(message(MIC, bytes([1, 16, 1, 7])))  # only the quiet bit differs
    halo.send(message(MIC, bytes([1, 16, 1, 3])))
    time.sleep(0.2)
    assert mic.starts == 1 and not halo.sent(MIC_END)
    halo.emu.inject_microphone_data(b"\x09" * 70)
    assert until(lambda: halo.sent(MIC_DATA))
    halo.send(message(MIC, bytes([1, 16, 0, 0])))  # back to PCM: stopped, then started again
    assert until(lambda: mic.starts == 2)
    assert until(lambda: halo.sent(MIC_END))
    assert not mic._use_lc3 and not mic._aec
    halo.send(message(MIC, bytes([1, 16, 1, 1])))  # LC3 again: the half frame starts over
    assert until(lambda: mic.starts == 3)
    assert until(lambda: len(halo.sent(MIC_END)) == 2)
    assert until(lambda: len(halo.sent(MIC_STARTED)) == 3)
    count = len(halo.sent(MIC_DATA))
    halo.emu.inject_microphone_data(b"\x0a" * 40)
    assert until(lambda: len(halo.sent(MIC_DATA)) == count + 1)
    assert halo.sent(MIC_DATA)[-1] == bytes([MIC_DATA]) + b"\x0a" * 40
    assert mic._aec and not mic._voice


def test_no_stray_globals(tmp_path):
    """The strict _G every test boots with really catches a local used above its declaration."""
    printed = []
    emu = HaloEmulator(tmp_path, print_handler=printed.append)
    emu.start(boot(tmp_path, """
        local function early() return later end   -- compiles to a global read
        local later = 1
        print(select(2, pcall(early)))
        print(select(2, pcall(function() made_up = true end)))
        print(later)
    """))
    assert until(lambda: len(printed) == 3), (printed, emu.get_error())
    emu.stop()
    assert "undefined global later" in printed[0]
    assert "new global made_up" in printed[1]


# brilliant_sdk's framing, read by its own data.lua --------------------------


def long_screen():
    return screen(*[(20, y, 0, f"ROW AT {y} " + "x" * 30) for y in (32, 60, 84, 108, 132)])


def drawn_alone(halo, data):
    """What `data`, sent as one message onto a blank lens, lights."""
    halo.send(screen())
    assert until(lambda: not halo.lit())
    for packet in data:
        halo.send(packet)
    assert until(halo.lit)
    time.sleep(0.2)
    return halo.lit()


def body(whole):
    return whole[3:]


def test_message_in_packets_like_send_message(halo):
    packets = sdk_packets(SCREEN, body(long_screen()), 100)
    assert len(packets) == 3
    halo.send(packets[0])
    halo.send(packets[1])
    time.sleep(0.2)
    assert not halo.lit()  # part of a screen is not drawn
    halo.send(packets[2])
    assert until(halo.lit)
    time.sleep(0.2)
    lit = halo.lit()
    assert lit == drawn_alone(halo, [long_screen()])


def test_every_packet_is_acknowledged(halo):
    before = len(halo.acks())
    packets = sdk_packets(SCREEN, body(long_screen()), 60)
    for packet in packets:
        halo.send(packet)
    halo.send(message(BUTTON_SEEN))
    assert until(lambda: len(halo.acks()) == before + len(packets) + 1)
    assert set(halo.acks()) == {b"\x01\x00\x00"}  # data.lua's "taken"


def test_other_codes_between_packets(halo):
    packets = sdk_packets(SCREEN, body(long_screen()), 120)
    halo.send(packets[0])
    halo.send(message(MIC, b"\x01\x10"))
    for packet in packets[1:]:
        halo.send(packet)
    assert until(halo.lit)
    assert until(lambda: halo.emu._microphone._streaming)


def test_a_half_message_from_a_lost_link_is_dropped(halo):
    packets = sdk_packets(SCREEN, body(long_screen()), 100)
    halo.send(packets[0])
    time.sleep(0.2)
    halo.emu.set_bluetooth_connected(False)
    time.sleep(0.3)
    halo.emu.set_bluetooth_connected(True)
    time.sleep(0.2)
    halo.send(screen((100, 60, 0, "HI")))  # whole; not taken as the rest of the old one
    assert until(halo.lit)
    time.sleep(0.2)
    lit = halo.lit()
    assert lit and all(60 <= y < 80 and x >= 100 for x, y in lit)


def test_ten_kilobytes_through_the_sdk_data_lua(tmp_path):
    """The SDK's unmodified data.lua, under a tiny program, takes 10 KB intact."""
    printed = []
    emu = HaloEmulator(tmp_path, print_handler=printed.append)
    install(emu)
    emu.start(boot(tmp_path, """
        local data = require('data.min')
        print('ready')
        while true do
            for _, item in ipairs(data.process_raw_items()) do
                local sum = 0
                for i = 1, #item[2] do sum = (sum * 31 + item[2]:byte(i)) % 1000000007 end
                print(item[1] .. ':' .. #item[2] .. ':' .. sum)
            end
            frame.sleep(0.005)
        end
    """))
    assert until(lambda: "ready" in printed), printed
    payload = bytes((i * 7 + 3) % 256 for i in range(10 * 1024))
    packets = sdk_packets(0x42, payload, 243)
    for packet in packets:
        emu.inject_bluetooth_data(packet)
    expected = 0
    for byte in payload:
        expected = (expected * 31 + byte) % 1000000007
    assert until(lambda: f"66:{len(payload)}:{expected}" in printed, 5), printed[-3:]
    acks = [p for p in emu.get_bluetooth_sent() if p == b"\x01\x00\x00"]
    assert len(acks) == len(packets)
    emu.stop()


# Lens -------------------------------------------------------------------


def test_lens_wake_retries(halo):
    halo.emu.fail_display_wake(3)
    halo.send(screen((60, 60, 0, "THREE TRIES")))
    assert until(halo.lit)
    assert halo.emu._display._suspended is False
    time.sleep(0.2)
    assert not halo.sent(NOTICE)

    halo.send(screen())
    assert until(lambda: halo.emu._display._suspended is True)
    halo.emu.fail_display_wake(9)  # more than the 8 tries one screen gets
    halo.send(screen((60, 60, 0, "NOT YET")))
    assert until(lambda: [n for n in halo.sent(NOTICE) if n[1] == 5])
    assert not halo.lit()
    halo.send(screen((60, 60, 0, "NOW")))  # one failure left, then it wakes
    assert until(halo.lit)
    assert halo.emu._display._suspended is False
    assert len([n for n in halo.sent(NOTICE) if n[1] == 5]) == 1


def test_lens_power_save_at_boot(tmp_path):
    def lit_by_the_last_program(emu):
        emu._display._suspended = False

    h = Halo(tmp_path, before_start=lit_by_the_last_program)
    assert h.emu._display._suspended is True
    h.emu.stop()


# Pan --------------------------------------------------------------------

def pan(x, y):
    return message(PAN, bytes([x + 50, y + 50]))


def test_pan_message_sets_and_clamps(halo):
    assert halo.sent(READY)[0][2] & 16  # the emulator can pan
    halo.send(message(PAN, bytes([0, 100])))
    assert until(lambda: halo.emu._display.get_pan() == (-50, 50))
    halo.send(message(PAN, bytes([255, 7])))  # past the edge: kept to 50
    assert until(lambda: halo.emu._display.get_pan() == (50, -43))
    halo.send(pan(-3, 12))
    assert until(lambda: halo.emu._display.get_pan() == (-3, 12))
    halo.send(message(PAN, bytes([60])))  # too short: ignored
    halo.send(pan(4, -4))
    assert until(lambda: halo.emu._display.get_pan() == (4, -4))
    assert halo.emu._display.pan_calls == [(-50, 50), (50, -43), (-3, 12), (4, -4)]


def test_same_pan_is_not_written_again(halo):
    time.sleep(0.2)
    assert halo.emu._display.pan_calls == []  # nothing written at boot
    halo.send(pan(10, -5))
    halo.send(pan(10, -5))
    halo.send(pan(-20, 30))  # the next change shows both were handled
    assert until(lambda: halo.emu._display.get_pan() == (-20, 30))
    assert halo.emu._display.pan_calls == [(10, -5), (-20, 30)]
    halo.send(pan(-20, 30))
    halo.send(screen((60, 60, 0, "AFTER")))
    assert until(halo.lit)
    assert halo.emu._display.pan_calls == [(10, -5), (-20, 30)]


def test_pan_saved_by_the_last_program_is_not_written_at_boot(tmp_path):
    def panned_before(emu):
        emu._display.set_pan(8, 9)
        emu._display.pan_calls.clear()

    h = Halo(tmp_path, before_start=panned_before)
    try:
        time.sleep(0.2)
        assert h.emu._display.pan_calls == []
        h.send(pan(8, 9))  # the phone re-sends it after READY: no flash write
        h.send(screen((60, 60, 0, "SAME")))
        assert until(h.lit)
        assert h.emu._display.pan_calls == []
        assert h.emu._display.get_pan() == (8, 9)
        assert h.emu.get_error() is None
    finally:
        h.emu.stop()


# Speaker ----------------------------------------------------------------

# [op][volume][gain][budget]: what Swift sends to arm the speaker
SPEAKER_START = message(SPEAKER, bytes([1, 60, 3, 50]))


def stats_of(packet):
    names = ("ble_bytes", "ble_rejected_bytes", "frames_decoded", "frames_plc", "bytes_misaligned")
    return dict(zip(names, struct.unpack(">5I", packet[1:])))


def finish(h):
    error = h.emu.get_error()
    h.emu.stop()
    assert error is None
    assert not [n for n in h.sent(NOTICE) if n[1] == 3]
    assert not [p for p in h.printed if "global" in p], h.printed


def test_speaker_start_stop_flush(halo):
    speaker = halo.emu._speaker
    halo.send(SPEAKER_START)
    assert until(lambda: speaker._streaming)
    assert speaker.config == {"encoder": "lc3", "sample_rate": 16000, "channels": 1, "duration": 1000,
                              "bitrate": 32000, "volume": 60, "gain": 3, "budget": 50}
    frames = bytes(range(40)) * 30
    halo.emu.speaker_ble(frames[:480])
    halo.emu.speaker_ble(frames[480:])
    assert until(lambda: bytes(speaker.received) == frames)  # played at 10 ms a frame
    assert speaker.counters()["frames_decoded"] >= 30

    halo.emu.speaker_ble(bytes(40) * 200)  # 8 s of sound, most of it still waiting
    halo.send(message(SPEAKER, b"\x02"))  # flush: the ring is emptied and the phone told
    assert until(lambda: halo.sent(SPEAKER_STATS))
    assert speaker._streaming
    assert speaker.counters()["ble_flushed_bytes"] > 4000
    before = len(speaker.received)
    time.sleep(0.2)
    assert len(speaker.received) == before  # nothing left to play
    halo.emu.speaker_ble(bytes([9]) * 400)  # sound sent after the ack still plays
    assert until(lambda: bytes(speaker.received[before:]) == bytes([9]) * 400)
    stats = stats_of(halo.sent(SPEAKER_STATS)[0])
    assert stats["ble_bytes"] == 1200 + 8000 and stats["ble_rejected_bytes"] == 0
    assert stats["frames_decoded"] >= 30

    halo.send(message(SPEAKER, b"\x03"))
    assert until(lambda: len(halo.sent(SPEAKER_STATS)) == 2)
    halo.send(message(SPEAKER, b"\x00"))
    assert until(lambda: not speaker._streaming)
    assert not [n for n in halo.sent(NOTICE) if n[1] == 4]


def test_speaker_ring_refuses_what_does_not_fit(halo):
    speaker = halo.emu._speaker
    halo.emu.speaker_ble(bytes(40) * 100)  # kept although the stream has not started
    for _ in range(5):
        halo.emu.speaker_ble(bytes(40) * 25)
    stats = speaker.counters()
    assert stats["ble_rejected"] == 1 and stats["ble_rejected_bytes"] == 1000  # the fifth: 9000 > 8192
    halo.send(SPEAKER_START)
    assert until(lambda: len(speaker.received) == 8000, 5)


def test_speaker_starts_even_right_after_a_tone(halo):
    halo.send(message(MIC, b"\x01\x10"))  # plays a 150 ms tone, which holds the speaker
    halo.send(SPEAKER_START)
    assert until(lambda: halo.emu._speaker._streaming)
    assert halo.emu._sound.tones == [7]
    time.sleep(0.1)
    assert not [n for n in halo.sent(NOTICE) if n[1] == 4]


def test_no_tone_while_speaker_streams(halo):
    halo.send(SPEAKER_START)
    assert until(lambda: halo.emu._speaker._streaming)
    halo.send(message(MIC, b"\x01\x10"))
    halo.send(message(TAKE_PHOTO, PHOTO))
    assert until(lambda: halo.sent(PHOTO_END), 8)
    assert halo.emu._microphone._streaming
    assert halo.emu._sound.tones == []
    assert halo.emu._sound.asked == 0  # the program did not even try (0.8.33 would play over the stream)
    halo.send(message(SPEAKER, b"\x00"))
    assert until(lambda: not halo.emu._speaker._streaming)
    halo.send(message(TAKE_PHOTO, PHOTO))
    assert until(lambda: halo.emu._sound.tones == [21])


def test_phone_lost_stops_speaker(halo):
    halo.send(SPEAKER_START)
    assert until(lambda: halo.emu._speaker._streaming)
    halo.emu.speaker_ble(bytes(40) * 100)
    halo.emu.set_bluetooth_connected(False)
    assert until(lambda: not halo.emu._speaker._streaming)
    assert halo.emu._speaker.counters()["ring_bytes"] == 0


def test_speaker_missing_gives_notice(tmp_path):
    h = Halo(tmp_path, globals_lua="frame.speaker = nil")
    assert h.sent(READY)[0][2] & 1 == 0
    h.send(SPEAKER_START)
    assert until(lambda: [n for n in h.sent(NOTICE) if n[1] == 4])
    h.send(message(SPEAKER, b"\x02"))  # a flush is still answered
    assert until(lambda: h.sent(SPEAKER_STATS))
    assert stats_of(h.sent(SPEAKER_STATS)[0])["ble_bytes"] == 0
    finish(h)


def test_speaker_stats_answer_without_stats_function(tmp_path):
    h = Halo(tmp_path, globals_lua="frame.speaker.stats = nil")
    h.send(SPEAKER_START)
    assert until(lambda: h.emu._speaker._streaming)
    h.send(message(SPEAKER, b"\x02"))
    assert until(lambda: h.sent(SPEAKER_STATS))
    assert stats_of(h.sent(SPEAKER_STATS)[0]) == dict.fromkeys(
        ("ble_bytes", "ble_rejected_bytes", "frames_decoded", "frames_plc", "bytes_misaligned"), 0)
    assert h.emu._speaker._streaming
    finish(h)


# Standby ----------------------------------------------------------------

FAST = "HALO_HEARTBEAT = 0.2\nHALO_BATTERY_EVERY = 0.5\nHALO_PHONE_GONE = 0.5\n"
LC3_AEC = message(MIC, bytes([1, 16, 1, 3]))


def standby_now(sound=True, listen=True):
    """STANDBY with bit2 set; the wake microphone is LC3 with echo cancelling."""
    return message(STANDBY, bytes([4 | sound | listen << 1, 16, 1, 3, 0]))


def idle_policy(seconds, sound=False, listen=False):
    return message(STANDBY, bytes([sound | listen << 1, 16, 1, 3, seconds]))


def keepalives(h, code):
    return [p for p in h.sent(KEEPALIVE) if p[1] == code]


def asleep(h, seconds=3.0):
    return until(lambda: h.emu.in_standby, seconds)


def aad_armed(h):
    # A bool, never the Lua function: printing that from a failed assert waits
    # for the Lua thread, which is asleep in standby.
    return h.emu._microphone._aad_cb is not None


def test_standby_stops_everything_and_reports(halo):
    halo.send(LC3_AEC)
    halo.send(SPEAKER_START)
    halo.send(screen((60, 60, 0, "ON THE LENS")))
    assert until(lambda: halo.emu._microphone._streaming and halo.emu._speaker._streaming and halo.lit())
    halo.send(standby_now())
    assert asleep(halo)
    assert halo.sent(STANDBY_ENTERED) == [bytes([STANDBY_ENTERED, 0])]
    assert halo.sent(MIC_END)
    assert not halo.emu._microphone._streaming
    assert not halo.emu._speaker._streaming
    assert halo.emu._display._suspended is True and not halo.lit()
    assert aad_armed(halo)  # listening for a voice


def test_sound_wake(halo):
    halo.send(standby_now())
    assert asleep(halo)
    time.sleep(1.1)  # sooner than 1 s is the microphone settling
    halo.emu.inject_aad(95)
    assert until(lambda: keepalives(halo, 1))
    assert until(lambda: halo.emu._microphone._streaming)
    mic = halo.emu._microphone.state()
    assert mic["encoder"] == "lc3" and mic["aec"] and mic["voice"]
    assert halo.emu._sound.tones == [7]  # never quiet: the wearer hears the microphone go on
    assert not aad_armed(halo)
    assert not halo.emu.in_standby


def test_wake_mic_stops_itself_after_5s(tmp_path):
    h = Halo(tmp_path, globals_lua="HALO_WAKE_MIC = 0.5")
    h.send(standby_now(sound=False))
    assert asleep(h)
    h.emu.inject_button_single()  # a button wake listens too
    assert until(lambda: keepalives(h, 2))
    assert until(lambda: h.emu._microphone._streaming)
    assert until(lambda: not h.emu._microphone._streaming, 2)  # nobody asked for it
    assert h.sent(MIC_END)
    finish(h)


def test_mic_on_after_wake_keeps_it(tmp_path):
    h = Halo(tmp_path, globals_lua="HALO_WAKE_MIC = 0.5")
    h.send(standby_now(sound=False))
    assert asleep(h)
    h.emu.inject_button_single()
    assert until(lambda: h.emu._microphone._streaming)
    starts = h.emu._microphone.starts
    h.send(message(MIC, bytes([1, 16, 1, 3 | 4])))  # the same microphone, as a voice session (GeminiSession) asks for it
    time.sleep(1.2)
    assert h.emu._microphone._streaming
    assert h.emu._microphone.starts == starts  # the running stream was kept, not restarted
    assert not h.sent(MIC_END)
    finish(h)


def test_idle_policy_standby_after_idle_not_while_busy(halo):
    entered = lambda: len(halo.sent(STANDBY_ENTERED))
    asked = time.monotonic()
    halo.send(idle_policy(1))
    assert asleep(halo)
    assert time.monotonic() - asked >= 1
    assert entered() == 1

    for busy, done in ((message(MIC, b"\x01\x10"), message(MIC, b"\x00")),
                       (SPEAKER_START, message(SPEAKER, b"\x00"))):
        halo.send(message(WAKE))
        assert until(lambda: not halo.emu.in_standby)
        halo.send(busy)
        count = entered()
        time.sleep(2)
        assert entered() == count and not halo.emu.in_standby  # no standby while busy
        halo.send(done)
        assert until(lambda: entered() == count + 1, 3)

    halo.send(message(WAKE))
    assert until(lambda: not halo.emu.in_standby)
    count = entered()
    halo.send(idle_policy(0))  # off
    time.sleep(2)
    assert entered() == count and not halo.emu.in_standby


@pytest.mark.parametrize("policy_sound", [True, False])
def test_asked_for_standby_leaves_the_policy_sound_wake_alone(halo, policy_sound):
    halo.send(idle_policy(1, sound=policy_sound))
    halo.send(standby_now(sound=not policy_sound, listen=False))  # the opposite, once
    assert asleep(halo)
    halo.send(message(WAKE))
    assert until(lambda: keepalives(halo, 4))
    assert until(lambda: len(halo.sent(STANDBY_ENTERED)) == 2, 4)  # now the idle policy's standby
    assert asleep(halo)
    time.sleep(0.8)  # past the settle sleeps
    assert aad_armed(halo) == policy_sound


def test_no_standby_while_a_photo_runs(tmp_path):
    # The picture never develops, so the photo runs until it gives up after 10 s.
    h = Halo(tmp_path, globals_lua="frame.camera.image_ready = function() return false end")
    h.send(idle_policy(1))
    h.send(message(TAKE_PHOTO, PHOTO))
    time.sleep(2.5)
    assert not h.sent(STANDBY_ENTERED) and not h.emu.in_standby
    finish(h)


def test_standby_failure_stays_awake(tmp_path):
    # wakeup_source() still says 'timeout' from before, as it would on the glasses.
    h = Halo(tmp_path, globals_lua="frame.standby = function() print('standby tried') error('failed to enter standby') end",
             before_start=lambda emu: emu.set_wakeup_source("timeout"))
    h.send(standby_now(sound=False))
    assert until(lambda: h.sent(STANDBY_ENTERED))
    time.sleep(1)
    assert h.printed.count("standby tried") == 1  # no loop: it stays awake
    assert len(h.sent(STANDBY_ENTERED)) == 1
    assert not aad_armed(h)
    assert keepalives(h, 4)  # the phone, told it sleeps, hears it is awake
    h.emu.inject_button_single()
    assert until(lambda: h.sent(CLICK))  # still answering
    finish(h)


def test_quiet_sound_does_not_wake(halo):
    halo.send(standby_now())
    assert asleep(halo)
    time.sleep(1.1)
    halo.emu.inject_aad(70)  # below the 85 dB threshold
    time.sleep(0.5)
    assert halo.emu.in_standby
    assert not [p for p in halo.sent(KEEPALIVE) if p[1] != 0]


def test_early_sound_does_not_wake(halo):
    halo.send(standby_now())
    assert asleep(halo)
    halo.emu.inject_aad(95)  # straight after going to sleep: the microphone settling
    assert until(lambda: halo.emu.standby_entries >= 2)  # back to sleep
    assert asleep(halo)
    assert not keepalives(halo, 1)
    assert not halo.emu._microphone._streaming


def test_heartbeat_and_battery_in_standby(tmp_path):
    h = Halo(tmp_path, globals_lua=FAST)
    h.send(standby_now(sound=False))
    assert asleep(h)
    reports = len(h.sent(BATTERY))
    assert until(lambda: len(keepalives(h, 0)) >= 3, 2)
    assert until(lambda: len(h.sent(BATTERY)) > reports, 1.5)  # every 0.5 s here
    assert h.emu.in_standby or until(lambda: h.emu.in_standby)
    assert not [p for p in h.sent(KEEPALIVE) if p[1] != 0]
    h.emu.set_battery_charging(True)
    assert until(lambda: h.sent(BATTERY)[-1][2] == 1, 1)
    finish(h)


def test_button_wake_is_not_also_a_press(halo):
    halo.send(standby_now(sound=False, listen=False))
    assert asleep(halo)
    halo.emu.inject_button_single()
    assert until(lambda: keepalives(halo, 2))
    halo.emu.inject_button_single()  # the same press, delivered again after the wake
    time.sleep(0.6)
    assert not halo.sent(CLICK)
    assert not halo.emu._microphone._streaming  # listen on wake was off
    halo.emu.inject_button_single()  # a press after that counts
    assert until(lambda: halo.sent(CLICK))


def test_no_sound_wake_on_charger(halo):
    halo.emu.set_battery_charging(True)
    halo.send(standby_now())
    assert asleep(halo)
    assert halo.sent(STANDBY_ENTERED) == [bytes([STANDBY_ENTERED, 1])]
    assert not aad_armed(halo)
    time.sleep(1.1)
    halo.emu.inject_aad(100)
    time.sleep(0.5)
    assert halo.emu.in_standby


def test_break_in_standby_leaves_nothing_on(tmp_path):
    printed = []
    emu = HaloEmulator(tmp_path, print_handler=printed.append)
    install(emu)
    emu.start(boot(tmp_path, """
        frame.standby = function() error('interrupted', 0) end
        require('halo_app')
        print('command line')
    """))
    sent = lambda kind: [p for p in emu.get_bluetooth_sent() if p and p[0] == kind]
    assert until(lambda: sent(READY)), printed
    emu.inject_bluetooth_data(LC3_AEC)
    emu.inject_bluetooth_data(SPEAKER_START)
    assert until(lambda: emu._microphone._streaming and emu._speaker._streaming)
    emu.inject_bluetooth_data(standby_now())
    assert until(lambda: "command line" in printed, 5), printed
    assert emu._microphone._aad_cb is None  # the program has ended: nothing waits on Lua
    assert not emu._microphone._streaming and not emu._speaker._streaming
    assert emu._bluetooth._receive_cb is None
    assert not [n for n in sent(NOTICE) if n[1] == 3]
    assert not [p for p in printed if "global" in p], printed
    emu.stop()


def test_battery_three_bytes_and_on_charge_change(halo):
    assert until(lambda: halo.sent(BATTERY))
    assert halo.sent(BATTERY)[0] == bytes([BATTERY, 85, 0])
    halo.emu.set_battery_level(40)
    halo.emu.set_battery_charging(True)
    assert until(lambda: halo.sent(BATTERY)[-1] == bytes([BATTERY, 40, 1]), 3)  # at once, not in 2 minutes


def test_phone_gone_goes_to_standby_after_10s(tmp_path):
    h = Halo(tmp_path, globals_lua="HALO_PHONE_GONE = 0.5")
    h.send(LC3_AEC)
    assert until(lambda: h.emu._microphone._streaming)
    h.emu.set_bluetooth_connected(False)
    assert asleep(h, 3)
    assert not aad_armed(h)  # no sound wake without a phone
    assert not h.emu._microphone._streaming
    h.emu.set_bluetooth_connected(True)  # the phone comes back: that wakes it
    assert until(lambda: keepalives(h, 4))
    assert not h.emu.in_standby
    finish(h)


def test_press_with_no_phone_says_so_after_phone_gone_standby(tmp_path):
    h = Halo(tmp_path, globals_lua="HALO_PHONE_GONE = 0.5")
    h.emu.set_bluetooth_connected(False)
    assert asleep(h, 3)
    assert not h.lit()
    h.emu.inject_button_single()
    assert until(lambda: not h.emu.in_standby)
    assert until(h.lit)  # NO PHONE CONNECTED, as when awake
    finish(h)


def test_wake_message_wakes_standby(halo):
    halo.send(standby_now(sound=False))
    assert asleep(halo)
    halo.send(message(WAKE))
    assert until(lambda: keepalives(halo, 4))
    halo.send(screen((60, 60, 0, "AWAKE")))
    assert until(halo.lit)


def test_wake_for_a_message_sent_while_settling(halo):
    halo.send(standby_now())  # sound wake: 0.6 s of settling before it sleeps
    assert until(lambda: halo.sent(STANDBY_ENTERED))
    halo.send(screen((60, 60, 0, "STRAIGHT AWAY")))
    assert until(lambda: keepalives(halo, 4))
    assert until(halo.lit)  # the message was kept, not lost


# DRAW: the app's own drawing (BrilliantManager.draw, LensDrawing in Swift)

def u16(*values):
    return b"".join(struct.pack(">H", v) for v in values)


def rgb(colour):
    return colour.to_bytes(3, "big")


def sprite_bytes(width, height, pixels, palette=b"\x00\x00\x00\xff\x00\x00", compressed=None):
    """TxSprite.pack() for 1 bit a pixel; `compressed` replaces the packed pixels."""
    packed = bytearray((len(pixels) + 7) // 8)
    for i, p in enumerate(pixels):
        packed[i // 8] |= (p & 1) << (7 - i % 8)
    body = compressed(bytes(packed)) if compressed else bytes(packed)
    return u16(width, height) + bytes([1 if compressed else 0, 1, len(palette) // 3]) + palette + body


def drawn(halo, payload):
    halo.send(message(DRAW, payload))
    time.sleep(0.3)
    return halo.emu.get_framebuffer().convert("RGB")


def test_draw_shapes_and_text(halo):
    picture = drawn(halo, bytes([0])
                    + bytes([3]) + u16(11, 21, 20, 10) + rgb(0xFF0000) + b"\x01"
                    + bytes([4]) + u16(101, 101, 10) + rgb(0x00FF00) + b"\x01"
                    + bytes([2]) + u16(1, 200, 50, 200) + rgb(0x0000FF)
                    + bytes([1]) + u16(250, 5) + rgb(0xFFFFFF)
                    + bytes([5, 3]) + u16(150, 10, 170, 10, 160, 30) + rgb(0xFFFF00)
                    + bytes([6]) + u16(20, 150) + rgb(0xFFFFFF) + bytes([1, 16, 1]) + u16(2) + b"Hi")
    assert picture.getpixel((15, 25)) == (255, 0, 0)  # 1-based: rect from (10, 20)
    assert picture.getpixel((100, 100)) == (0, 255, 0)
    assert picture.getpixel((30, 199)) == (0, 0, 255)
    assert picture.getpixel((249, 4)) == (255, 255, 255)
    assert picture.getpixel((159, 15)) == (255, 255, 0)
    assert picture.crop((19, 149, 60, 170)).getbbox()  # the text
    assert not halo.sent(NOTICE)


def test_draw_sprite_plain_and_compressed_light_the_same_pixels(halo):
    lz4 = pytest.importorskip("lz4.frame")
    pixels = [(x + y) % 2 for y in range(8) for x in range(16)]
    plain = drawn(halo, bytes([0, 8]) + u16(31, 41) + b"\x00" + struct.pack(">H", len(sprite_bytes(16, 8, pixels)))
                  + sprite_bytes(16, 8, pixels))
    assert plain.getpixel((30, 40)) == (0, 0, 0) and plain.getpixel((31, 40)) == (255, 0, 0)
    squeezed = sprite_bytes(16, 8, pixels, compressed=lz4.compress)
    again = drawn(halo, bytes([0, 8]) + u16(31, 41) + b"\x00" + struct.pack(">H", len(squeezed)) + squeezed)
    assert again.tobytes() == plain.tobytes()
    assert not halo.sent(NOTICE)


def test_rows_after_drawing_start_from_a_clear_lens(halo):
    drawn(halo, bytes([3]) + u16(1, 1, 256, 256) + rgb(0xFF0000) + b"\x01")
    halo.send(screen((10, 100, 0, "ROW")))
    time.sleep(0.3)
    picture = halo.emu.get_framebuffer().convert("RGB")
    assert (255, 0, 0) not in set(picture.getdata())
    assert halo.lit()


def test_brightness_is_set_and_reported(halo):
    halo.send(message(DRAW, bytes([9, 50, 10])))
    assert until(lambda: halo.sent(DISPLAY_STATE))
    assert halo.sent(DISPLAY_STATE)[0] == bytes([DISPLAY_STATE, 50])
    assert not halo.lit()  # brightness alone does not light the lens


def test_palette_colour_is_assigned(halo):
    halo.send(message(DRAW, bytes([7, 3, 10, 20, 30])))
    assert until(lambda: halo.emu._display._palette[3] == (10, 20, 30))


def test_a_bad_drawing_is_reported_and_the_program_goes_on(halo):
    halo.send(message(DRAW, bytes([99])))
    assert until(lambda: [n for n in halo.sent(NOTICE) if n[1] == 6])
    halo.send(message(DRAW, bytes([3]) + u16(1, 1, 4)))  # cut short
    assert until(lambda: len([n for n in halo.sent(NOTICE) if n[1] == 6]) == 2)
    halo.send(screen((10, 100, 0, "STILL HERE")))
    assert until(lambda: halo.lit())


# Motion and camera controls (sdk-parity group 3)

def test_imu_streams_while_asked_and_pitch_reads_the_tilt(halo):
    # Halo's accelerometer die: host (x, y, z) = (-dev.z, dev.y, dev.x) / 1000 (imu.lua).
    # Device (866, 500, 0) is the head tilted 30 degrees forward.
    halo.emu.set_imu_raw(compass=(10.0, 20.0, 30.0), accel=(866.0, 500.0, 0.0))
    halo.send(message(SENSE, bytes([5])))  # every 50 ms
    assert until(lambda: len(halo.sent(IMU)) >= 3)
    reading = halo.sent(IMU)[0]
    assert len(reading) == 26
    compass = struct.unpack("<3f", reading[2:14])
    ax, ay, az = struct.unpack("<3f", reading[14:26])
    assert compass == (10.0, 30.0, -20.0)
    import math
    assert abs(math.degrees(math.atan2(ay, az)) - 30) < 0.5
    halo.send(message(SENSE, bytes([0])))
    time.sleep(0.2)
    count = len(halo.sent(IMU))
    time.sleep(0.3)
    assert len(halo.sent(IMU)) == count


def test_picture_control_is_set_and_stats_come_back(halo):
    halo.send(message(CAMERA_CONTROL, bytes([1, 2]) + struct.pack(">i", 1200)))  # RED_BALANCE
    assert until(lambda: halo.emu._camera._ctrls[2] == 1200)
    halo.send(message(CAMERA_CONTROL, bytes([2])))
    assert until(lambda: halo.sent(CAMERA_STATS))
    assert len(halo.sent(CAMERA_STATS)[0]) == 37
    assert not halo.sent(NOTICE)


def test_a_bad_camera_control_and_exposure_on_halo_are_noticed(halo):
    halo.send(message(CAMERA_CONTROL, bytes([1, 99]) + struct.pack(">i", 1)))
    halo.send(message(MANUAL_EXPOSURE, bytes(9)))
    assert until(lambda: len([n for n in halo.sent(NOTICE) if n[1] == 7]) == 2)
    halo.send(screen((10, 100, 0, "STILL HERE")))
    assert until(lambda: halo.lit())


FAKE_AUTO = """
frame.camera.set_shutter = function(v) applied = {shutter = v} end
frame.camera.set_gain = function(v) applied.gain = v end
frame.camera.set_white_balance = function(r, g, b) applied.wb = {r, g, b} end
frame.camera.auto = function(s)
    return {error = 0.5, shutter = applied.shutter, analog_gain = applied.gain, red_gain = applied.wb[1],
            green_gain = applied.wb[2], blue_gain = applied.wb[3],
            brightness = {center_weighted_average = 0.25, scene = 0.5,
                          matrix = {r = 0.1, g = 0.2, b = 0.3, average = 0.2},
                          spot = {r = 0.4, g = 0.5, b = 0.6, average = 0.5}}}
end
frame.fpga_read = function(addr, n) return string.char(1, 2, 3, 4, 5, 6) end
"""


def test_exposure_messages_run_through_camera_lua_where_the_firmware_has_them(tmp_path):
    # Halo firmware has no frame.camera.auto; Frame's does. Stand-ins prove the kit
    # program hands the SDK's messages to camera.lua and its replies come back.
    h = Halo(tmp_path, globals_lua="applied = {}\n" + FAKE_AUTO)
    try:
        assert h.sent(READY)[0][2] & 64
        # TxManualExpSettings(manual_shutter=4000, manual_analog_gain=20, red 300, green 64, blue 500)
        h.send(message(MANUAL_EXPOSURE, bytes.fromhex("0fa014012c00400" + "1f4")))
        h.send(message(AUTO_EXPOSURE_STEP))
        assert until(lambda: h.sent(AUTOEXP_RESULT))
        values = struct.unpack("<16f", h.sent(AUTOEXP_RESULT)[0][1:65])
        assert values[:6] == (0.5, 4000.0, 20.0, 300.0, 64.0, 500.0)
        h.send(message(METERING))
        assert until(lambda: h.sent(METERING))
        assert h.sent(METERING)[0] == bytes([METERING, 1, 2, 3, 4, 5, 6])
        assert not h.sent(NOTICE)
    finally:
        h.emu.stop()


def test_raw_capture_sends_the_jpeg_without_its_header(halo):
    halo.send(message(TAKE_PHOTO, PHOTO[:5] + b"\x01"))
    assert until(lambda: halo.sent(PHOTO_END), seconds=6)
    data = b"".join(p[1:] for p in halo.sent(PHOTO_DATA))
    assert data and not data.startswith(b"\xff\xd8")


def ancs(halo, kind):
    return [p for p in halo.sent(ANCS) if p[1] == kind]


def test_notifications_reach_the_phone_with_their_text_and_actions(halo):
    emu = halo.emu
    emu.set_ancs_available(True)
    before = emu.inject_ancs_notification("Old", "there before", category="email")
    halo.send(message(NOTIFICATIONS, b"\x01"))
    assert until(lambda: ancs(halo, 0) and ancs(halo, 1))
    assert ancs(halo, 0)[0] == bytes([ANCS, 0, 1])
    old = ancs(halo, 1)[0]
    assert struct.unpack(">BBBIBBBB", old)[2:5] == (0, before, 6) and old[9] & 4  # added, email, there before

    long = "word " * 60  # 300 bytes: the phone sends 256, in more than one packet
    uid = emu.inject_ancs_notification("Ana", long, subtitle="Re: lunch", app_identifier="com.apple.MobileSMS",
                                       category="social", positive_action_label="Reply",
                                       negative_action_label="Clear")
    assert until(lambda: len(ancs(halo, 1)) == 2)
    event = ancs(halo, 1)[1]
    assert struct.unpack(">I", event[3:7])[0] == uid and event[7] == 4 and event[9] == 8 | 16

    halo.send(message(NOTIFICATIONS, b"\x02" + struct.pack(">I", uid)))
    assert until(lambda: [p for p in ancs(halo, 2) if p[6] == 255])
    fields = {}
    for p in ancs(halo, 2):
        assert struct.unpack(">I", p[2:6])[0] == uid
        fields[p[6]] = fields.get(p[6], b"") + p[7:]
    # 1 app identifier, 2 title, 3 subtitle, 4 message, 5 date, 6 and 7 the action labels
    assert fields[1] == b"com.apple.MobileSMS" and fields[2] == b"Ana" and fields[3] == b"Re: lunch"
    assert fields[4] == long.encode()[:256] and fields[255] == b""
    assert fields[6] == b"Reply" and fields[7] == b"Clear"

    emu.set_ancs_app_name("com.apple.MobileSMS", "Messages")
    halo.send(message(NOTIFICATIONS, b"\x04com.apple.MobileSMS"))
    assert until(lambda: ancs(halo, 3))
    assert ancs(halo, 3)[0] == bytes([ANCS, 3, 0, 19]) + b"com.apple.MobileSMS" + bytes([8]) + b"Messages"

    halo.send(message(NOTIFICATIONS, b"\x03" + struct.pack(">I", uid) + b"\x01"))
    assert until(lambda: ancs(halo, 4))
    assert ancs(halo, 4)[0] == bytes([ANCS, 4]) + struct.pack(">I", uid) + b"\x01\x00"
    assert emu.get_ancs_actions() == [(uid, "negative")]

    halo.send(message(NOTIFICATIONS, b"\x00"))
    time.sleep(0.2)
    emu.inject_ancs_notification("Later", "not sent")
    time.sleep(0.3)
    assert len(ancs(halo, 1)) == 2


def test_notification_requests_that_fail_say_why(halo):
    halo.emu.set_ancs_available(True)
    halo.send(message(NOTIFICATIONS, b"\x02" + struct.pack(">I", 7)))  # before turning them on
    assert until(lambda: [n for n in halo.sent(NOTICE) if n[1] == 8])
    assert [n for n in halo.sent(NOTICE) if n[1] == 8][0][2:] == b"notifications are off"
    halo.send(message(NOTIFICATIONS, b"\x01"))
    halo.send(message(NOTIFICATIONS, b"\x02" + struct.pack(">I", 999)))  # no such notification
    assert until(lambda: [p for p in ancs(halo, 2) if p[6] == 255])
    assert [p for p in ancs(halo, 2) if p[6] == 255][0][7:] == b"invalid_parameter"


def test_sound_effects_play_with_their_options_and_the_speaker_comes_back(halo):
    sound, speaker = halo.emu._sound, halo.emu._speaker
    halo.send(SPEAKER_START)
    assert until(lambda: speaker._streaming)
    halo.send(message(SOUND, struct.pack(">BHI", 50, 300, 42) + b"pickup"))
    assert until(lambda: sound.played)
    assert sound.played[-1] == ("pickup", 42, 50, 300)
    assert not speaker._streaming  # the stream waits for the sound
    assert until(lambda: speaker._streaming, 2)
    assert speaker.config["volume"] == 60
    # The SDK example's TxSoundEffect, on its own code
    halo.send(message(SOUND_EFFECT, struct.pack(">I", 123456) + b"jump"))
    assert until(lambda: sound.played[-1][:2] == ("jump", 123456))
    assert not [n for n in halo.sent(NOTICE) if n[1] in (4, 9)]


@pytest.mark.parametrize("preset", ["pickup", "laser", "explosion", "powerup", "hit", "jump", "blip"])
def test_every_preset_plays(halo, preset):
    halo.send(message(SOUND, struct.pack(">BHI", 100, 10000, 0xFFFFFFFF) + preset.encode()))
    assert until(lambda: halo.emu._sound.played and halo.emu._sound.played[-1][0] == preset)
    assert not [n for n in halo.sent(NOTICE) if n[1] == 9]


def test_a_bad_sound_is_noticed(halo):
    halo.send(message(SOUND, struct.pack(">BHI", 50, 300, 1) + b"kazoo"))
    assert until(lambda: [n for n in halo.sent(NOTICE) if n[1] == 9])
    assert [n for n in halo.sent(NOTICE) if n[1] == 9][0][2:] == b"unknown sound preset"


def test_setting_the_clock_does_not_disturb_the_program(halo):
    halo.send(message(STANDBY, bytes([0, 16, 0, 0, 5])))  # idle standby after 5 s
    stamp = int(time.time())
    halo.send(message(SYSTEM, struct.pack(">BIHh", 1, stamp, 500, -300)))
    halo.send(message(SYSTEM, b"\x02"))
    assert until(lambda: halo.sent(SYSTEM_INFO))
    clock = halo.emu._time
    assert abs(clock._utc_base + time.monotonic() - (stamp + 0.5)) < 1
    assert clock._format_zone() == "-05:00"
    time.sleep(0.5)
    assert not halo.emu.in_standby  # the clock jumped years, the idle timer did not


def test_system_info_reports_voltage_and_memory(halo):
    halo.send(message(SYSTEM, b"\x02"))
    assert until(lambda: halo.sent(SYSTEM_INFO))
    mv, level, charging, total, free, largest, lua = struct.unpack(">HBBIIII", halo.sent(SYSTEM_INFO)[0][1:])
    assert 3000 < mv < 4500 and 0 < level <= 100 and charging in (0, 1)
    assert total > free > 0 and 0 < largest <= free and lua > 0
