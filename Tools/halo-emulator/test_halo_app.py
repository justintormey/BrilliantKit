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

APP = Path(__file__).parents[2] / "Sources/BrilliantKit/Resources/halo_app.lua"
MIC_DATA, MIC_END, PHOTO_DATA, PHOTO_END = 5, 6, 7, 8
MIC_LC3 = 0x11
BUTTON, READY, BATTERY, NOTICE = 9, 0x0A, 0x0C, 0x0E
TAKE_PHOTO, SCREEN, BUTTON_SEEN, MIC = 0x0D, 0x21, 0x22, 0x30


def message(kind, payload=b""):
    return bytes([kind]) + struct.pack(">H", len(payload)) + payload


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


class Halo:
    def __init__(self, sandbox):
        self.printed = []
        self.emu = HaloEmulator(sandbox, print_handler=self.printed.append)
        self.emu.load_file(APP)
        self.emu.start(APP.name)
        assert until(lambda: self.sent(READY)), (self.printed, self.emu.get_error())

    def sent(self, kind):
        return [p for p in self.emu.get_bluetooth_sent() if p and p[0] == kind]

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
    h.emu.stop()
    assert error is None


def test_ready_message_and_battery(halo):
    ready = halo.sent(READY)[0]
    assert ready[1] == 2
    assert ready[2] & 0b10  # the emulator has an echo canceller
    assert ready[3:].decode() == "0.8.34-emulator"
    assert until(lambda: halo.sent(BATTERY))
    assert halo.sent(BATTERY)[0][1] == 85


def test_each_press_and_tap_is_reported_once(halo):
    halo.emu.inject_button_single()
    halo.emu.inject_button_double()
    halo.emu.inject_button_long()
    for kind in ("single", "double", "triple"):
        halo.emu.inject_imu_tap(kind)
    assert until(lambda: len(halo.sent(BUTTON)) == 6)
    time.sleep(0.2)
    assert [p[1] for p in halo.sent(BUTTON)] == [1, 2, 3, 4, 5, 6]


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
    halo.send(message(TAKE_PHOTO, b"\x02"))
    halo.emu.inject_microphone_data(b"\x05\x06" * 4000)
    assert until(lambda: halo.sent(PHOTO_END), 8)
    jpeg = b"".join(p[1:] for p in halo.sent(PHOTO_DATA))
    assert struct.unpack(">I", halo.sent(PHOTO_END)[0][1:])[0] == len(jpeg)
    assert Image.open(io.BytesIO(jpeg)).size == (640, 480)
    assert until(lambda: sum(len(p) - 1 for p in halo.sent(MIC_DATA)) == 8000)
    assert until(lambda: halo.emu._camera._active is False)


def test_failed_photo_says_so_and_the_next_one_works(halo):
    halo.emu.inject_camera_capture_error()
    halo.send(message(TAKE_PHOTO, b"\x02"))
    assert until(lambda: halo.sent(NOTICE))
    assert halo.sent(NOTICE)[0][1] == 1
    assert not halo.sent(PHOTO_END)
    halo.send(message(TAKE_PHOTO, b"\x02"))
    assert until(lambda: halo.sent(PHOTO_END), 8)


def test_phone_taking_the_mic_is_reported(halo):
    halo.send(message(MIC, b"\x01\x10"))
    time.sleep(0.1)
    halo.emu.set_le_audio_active(mic=True)
    assert until(lambda: halo.sent(NOTICE))
    assert halo.sent(NOTICE)[0][1] == 2
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(BUTTON))


def test_losing_the_phone_stops_mic_and_camera(halo):
    halo.send(message(MIC, b"\x01\x10"))
    halo.send(message(TAKE_PHOTO, b"\x02"))
    time.sleep(0.1)
    halo.emu.set_bluetooth_connected(False)
    assert until(lambda: halo.emu._microphone._streaming is False)
    assert until(lambda: halo.emu._camera._active is False)
    assert until(halo.lit)
    assert until(lambda: not halo.lit(), 6)


def test_unanswered_press_is_shown_and_answered_press_is_not(halo):
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(BUTTON))
    halo.send(message(BUTTON_SEEN))
    time.sleep(4.5)
    assert not halo.lit()
    halo.emu.inject_button_single()
    assert until(halo.lit, 6)


def test_damaged_messages_are_ignored(halo):
    for junk in (b"", b"\x21", b"\x21\x00", b"\x21\x00\x09abc", b"\xff\x00\x00", screen((0, 0, 99, "X"))[:-1]):
        halo.send(junk)
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(BUTTON))


@pytest.mark.parametrize("error, crashed", [("interrupted", False), ("boom", True)])
@pytest.mark.parametrize("calls_before", [1, 5, 60])
def test_a_break_or_crash_leaves_nothing_on(tmp_path, error, crashed, calls_before):
    """Halo raises a break once, inside whatever is running. Here it lands in
    frame.bluetooth.is_connected or frame.sleep, with the mic and camera on."""
    printed = []
    emu = HaloEmulator(tmp_path, print_handler=printed.append)
    emu.load_file(APP)
    (tmp_path / "boot.lua").write_text(f"""
        local sleep, left = frame.sleep, nil
        BREAK_SOON = function() left = {calls_before} end
        local send = frame.bluetooth.send
        frame.bluetooth.send = function(data)
            if left then left = left - 1 end
            if left == 0 then left = nil error('{error}', 0) end
            return send(data)
        end
        frame.sleep = function(t)
            if frame.camera.is_awake() and not STARTED then STARTED = true BREAK_SOON() end
            if left then left = left - 1 end
            if left == 0 then left = nil error('{error}', 0) end
            return sleep(t)
        end
        require('halo_app')
        print('command line')
    """)
    emu.start("boot.lua")
    sent = lambda kind: [p for p in emu.get_bluetooth_sent() if p and p[0] == kind]
    assert until(lambda: sent(READY)), printed
    emu.inject_bluetooth_data(message(MIC, b"\x01\x10"))
    emu.inject_bluetooth_data(message(TAKE_PHOTO, b"\x02"))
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
            halo.send(message(TAKE_PHOTO, b"\x02"))
            assert until(lambda: len(halo.sent(PHOTO_END)) == before + 1, 8)
        time.sleep(0.02)
    assert until(lambda: len(halo.sent(BUTTON)) == 60)
    assert until(lambda: sum(len(p) - 1 for p in halo.sent(MIC_DATA)) == 300 * 640)
    assert not halo.sent(NOTICE)
    assert halo.printed == []


def test_lc3_mic_sends_whole_frames_in_order(halo):
    halo.send(message(MIC, bytes([1, 16, 1, 3])))
    mic = halo.emu._microphone
    assert until(lambda: mic._streaming)
    assert mic._use_lc3 and mic._aec and mic._voice
    assert mic._lc3_frame_bytes == 40
    assert 7 in halo.emu._sound.tones
    sound = bytes((i * 37 + 11) % 256 for i in range(10 * 40 + 17))
    at = 0
    for size in (13, 61, 7, 99, 40, 1, 83, 113):  # reads that end mid-frame
        halo.emu.inject_microphone_data(sound[at:at + size])
        at += size
        time.sleep(0.03)
    assert at == len(sound)
    lc3 = lambda: halo.sent(MIC_LC3)
    assert until(lambda: sum(len(p) - 2 for p in lc3()) == 400)
    time.sleep(0.2)
    packets = lc3()
    assert all((len(p) - 2) % 40 == 0 and len(p) - 2 >= 40 for p in packets)
    assert all(len(p) <= halo.emu._bluetooth.max_length() for p in packets)
    assert [p[1] for p in packets] == list(range(len(packets)))
    assert b"".join(p[2:] for p in packets) == sound[:400]
    assert not halo.sent(MIC_DATA)
    halo.send(message(MIC, b"\x00"))
    assert until(lambda: halo.sent(MIC_END))


def test_lc3_mic_fills_packets_and_wraps_the_sequence(halo):
    halo.send(message(MIC, bytes([1, 16, 1, 3])))
    assert until(lambda: halo.emu._microphone._streaming)
    sound = bytes(i % 251 for i in range(300 * 240))
    for at in range(0, len(sound), 4800):
        halo.emu.inject_microphone_data(sound[at:at + 4800])
        time.sleep(0.02)
    assert until(lambda: sum(len(p) - 2 for p in halo.sent(MIC_LC3)) == len(sound), 8)
    packets = halo.sent(MIC_LC3)
    assert max(len(p) for p in packets) == 242  # 6 frames: as many as one packet holds
    assert [p[1] for p in packets] == [i & 0xFF for i in range(len(packets))]
    assert len(packets) > 256
    assert b"".join(p[2:] for p in packets) == sound


def test_pcm_mic_unchanged_for_two_byte_message(halo):
    halo.send(message(MIC, b"\x01\x10"))
    mic = halo.emu._microphone
    assert until(lambda: mic._streaming)
    assert not mic._use_lc3 and not mic._aec and not mic._voice
    sound = bytes(range(256)) * 4
    halo.emu.inject_microphone_data(sound)
    assert until(lambda: b"".join(p[1:] for p in halo.sent(MIC_DATA)) == sound)
    assert not halo.sent(MIC_LC3)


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
    assert until(lambda: halo.sent(MIC_LC3))
    halo.send(message(MIC, bytes([1, 16, 0, 0])))  # back to PCM: stopped, then started again
    assert until(lambda: mic.starts == 2)
    assert until(lambda: halo.sent(MIC_END))
    assert not mic._use_lc3 and not mic._aec
    halo.send(message(MIC, bytes([1, 16, 1, 1])))  # LC3 again: the sequence and the half frame start over
    assert until(lambda: mic.starts == 3)
    assert until(lambda: len(halo.sent(MIC_END)) == 2)
    halo.emu.inject_microphone_data(b"\x0a" * 40)
    assert until(lambda: len(halo.sent(MIC_LC3)) == 2)
    assert halo.sent(MIC_LC3)[1] == bytes([MIC_LC3, 0]) + b"\x0a" * 40
    assert mic._aec and not mic._voice
