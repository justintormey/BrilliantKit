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
RESET_PARTIAL, CONT = 0x7E, 0x7F
SPEAKER, SPEAKER_STATS = 0x31, 0x0F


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


# Every test runs the program under a strict _G: reading or creating a global
# that does not exist is an error. A local used above its declaration compiles
# to a global read, which on the glasses fails silently inside try().
STRICT_GLOBALS = """
setmetatable(_G, {
    __index = function(_, k) error('undefined global ' .. tostring(k), 2) end,
    __newindex = function(_, k) error('new global ' .. tostring(k), 2) end,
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
        self.emu.load_file(APP)
        if before_start:
            before_start(self.emu)
        self.emu.start(boot(sandbox, "require('halo_app')\n", globals_lua))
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
    stopped = [n for n in h.sent(NOTICE) if n[1] == 3]
    h.emu.stop()
    assert error is None
    assert not stopped, stopped  # the program never ended by itself
    assert not [p for p in h.printed if "global" in p], h.printed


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


# Messages in more than one write -----------------------------------------


def split(whole, at):
    """A first packet of `at` bytes and the continuation with the rest."""
    return whole[:at], bytes([CONT, whole[0]]) + whole[at:]


def long_screen():
    return screen(*[(20, y, 0, f"ROW AT {y} " + "x" * 30) for y in (32, 60, 84, 108, 132)])


def drawn_alone(halo, data):
    """What `data`, sent as one write onto a blank lens, lights."""
    halo.send(screen())
    assert until(lambda: not halo.lit())
    halo.send(data)
    assert until(halo.lit)
    time.sleep(0.2)
    return halo.lit()


def test_message_in_two_writes(halo):
    whole = long_screen()
    assert len(whole) > 200
    first, rest = split(whole, 150)
    halo.send(first)
    time.sleep(0.2)
    assert not halo.lit()  # half a screen is not drawn
    halo.send(rest)
    assert until(halo.lit)
    time.sleep(0.2)
    lit = halo.lit()
    assert lit == drawn_alone(halo, whole)


def test_continuation_that_looks_like_a_header(halo):
    # The continuation's first two bytes, 00 and 26, are exactly the number of
    # bytes after them: read as a first packet it would be a whole message.
    rows = [(4, 60, 0, "HELLO WORLD"), (0, 26, 0, "ABCDEFGHIJ"), (0, 84, 0, "KLMNOPQRST")]
    whole = screen(*rows)
    at = 3 + 4 + len(rows[0][3])
    first, rest = split(whole, at)
    assert rest[2] == 0 and rest[3] == len(rest) - 4
    halo.send(first)
    halo.send(rest)
    assert until(halo.lit)
    time.sleep(0.2)
    lit = halo.lit()
    assert lit == drawn_alone(halo, whole)
    # Sent on its own, a continuation is never drawn.
    halo.send(screen())
    assert until(lambda: not halo.lit())
    halo.send(rest)
    time.sleep(0.3)
    assert not halo.lit()


def test_other_types_between_packets(halo):
    first, rest = split(long_screen(), 120)
    halo.send(first)
    halo.send(message(MIC, b"\x01\x10"))
    halo.send(rest)
    assert until(halo.lit)
    assert until(lambda: halo.emu._microphone._streaming)


def test_reset_drops_half_message(halo):
    first, rest = split(long_screen(), 150)
    halo.send(first)
    halo.send(message(RESET_PARTIAL, bytes([SCREEN])))
    halo.send(rest)  # nothing to continue any more
    time.sleep(0.3)
    assert not halo.lit()
    small = screen((100, 60, 0, "HI"))
    halo.send(small)
    assert until(halo.lit)
    time.sleep(0.2)
    lit = halo.lit()
    assert lit and all(60 <= y < 80 and x >= 100 for x, y in lit)


def test_half_message_does_not_swallow_the_next_whole_one(halo):
    first, rest = split(long_screen(), 150)
    halo.send(first)
    small = screen((100, 60, 0, "HI"))
    halo.send(small)
    assert until(halo.lit)
    halo.send(rest)  # its first half was replaced, so this is dropped
    time.sleep(0.3)
    lit = halo.lit()
    assert lit and all(60 <= y < 80 and x >= 100 for x, y in lit)


def test_partial_expires_after_2s(halo):
    first, rest = split(long_screen(), 150)
    halo.send(first)
    time.sleep(2.3)
    halo.send(rest)
    time.sleep(0.3)
    assert not halo.lit()
    halo.emu.inject_button_single()
    assert until(lambda: halo.sent(BUTTON))  # still answering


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
    halo.send(message(TAKE_PHOTO, b"\x02"))
    assert until(lambda: halo.sent(PHOTO_END), 8)
    assert halo.emu._microphone._streaming
    assert halo.emu._sound.tones == []
    assert halo.emu._sound.asked == 0  # the program did not even try (0.8.33 would play over the stream)
    halo.send(message(SPEAKER, b"\x00"))
    assert until(lambda: not halo.emu._speaker._streaming)
    halo.send(message(TAKE_PHOTO, b"\x02"))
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
