"""Runs the real halo_app.lua in Brilliant's emulator.

The emulator does not model Bluetooth timing, pairing, memory limits or real
audio, so a pass here is not a pass on glasses.
"""
import io
import struct
import time
from pathlib import Path

import pytest
from halo_emulator import HaloEmulator
from PIL import Image

APP = Path(__file__).parents[2] / "Sources/BrilliantKit/Resources/halo_app.lua"
MIC_DATA, MIC_END, PHOTO_DATA, PHOTO_END = 5, 6, 7, 8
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
    assert halo.sent(READY)[0][1] == 1
    assert len(halo.sent(READY)[0]) > 2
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
