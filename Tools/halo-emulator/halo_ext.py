"""Brilliant's Halo emulator (halo-emulator 3.0.0, pinned) with the extra
detail these tests need. Used by bridge.py and test_halo_app.py.

- Microphone: remembers the LC3 frame size of the running stream and counts
  starts. Reads stay byte-accurate, as on firmware (lua_microphone.c), so
  halo_app.lua's own frame carry is what gets tested.
- Sound: records the seed of every tone that played.
- Display: `fail_display_wake(n)` makes the next n `power_save(false)` calls
  raise, as a panel that is slow to come back after standby can.
  `pan_calls` lists the (x, y) of every set_pan call as the program passed
  them (each one is a flash write on firmware, and 0.8.33 wrapped values past
  +/-50 instead of clamping).
- Events: `events` lists microphone and speaker starts and stops in order
  ("mic_start", "mic_stop", "speaker_start", "speaker_stop"), so tests can
  check which came first and spot a flush (a speaker stop then start).
- Speaker: `speaker_ble(data)` is a write to the audio characteristic. Like
  firmware ble_lua.c, bytes go into an 8192-byte ring (kept even before
  start()); a write that does not fit is refused whole. While an LC3 stream
  runs, a thread plays one frame per 10 ms out of the ring into
  `speaker_received`; an empty ring plays a silence block. stop() empties the
  ring. stats() reports these counters.
- Standby: `inject_aad(level_db)` is a sound for the microphone's activity
  detector. In standby it wakes the glasses with 'microphone' only when a
  callback is set and the sound reaches its threshold (else it is dropped);
  awake, it calls the callback. `in_standby` and `standby_entries` say
  whether the program is inside frame.standby() and how often it went in.
  A phone connecting wakes standby with 'ble', as on firmware.
"""
from __future__ import annotations

import threading
import time
from typing import Any

from halo_emulator import HaloEmulator
from halo_emulator.display import DisplayBuffer
from halo_emulator.event_queue import Event
from halo_emulator.stubs import system as system_stubs
from halo_emulator.stubs._lua import opt_integer
from halo_emulator.stubs.microphone import MicrophoneStub
from halo_emulator.stubs.sound import SoundStub
from halo_emulator.stubs.speaker import SpeakerStub
from halo_emulator.stubs.system import EmulatorStopException, SystemStub, call_protected

SPEAKER_RING = 8192  # bytes, CONFIG_HALO_SPEAKER_BLE_RING_SIZE

# The firmware drains the activity detector after the button and taps.
system_stubs._SOURCE_ORDER.setdefault("aad", 3)


class ExtMicrophoneStub(MicrophoneStub):
    def __init__(self, events: list[str]) -> None:
        self._events = events
        super().__init__()
        self._lc3_frame_bytes = 0
        self.starts = 0
        self.started_with: dict = {}
        self.aad_threshold, self.aad_silent_period = 90, 1000

    def start(self, cfg: Any = None) -> None:
        super().start(cfg)
        self.starts += 1
        # What start{} itself asked for, before any separate aec() or voice() call.
        self.started_with = {"aec": self._aec, "voice": self._voice}
        self._events.append("mic_start")
        if self._use_lc3:
            duration = opt_integer(cfg["duration"], 1000)
            bitrate = opt_integer(cfg["bitrate"], 16000)
            self._lc3_frame_bytes = bitrate * duration // 800000
        else:
            self._lc3_frame_bytes = 0

    def stop(self) -> None:
        if self._streaming:
            self._events.append("mic_stop")
        super().stop()

    def aad_callback(self, func: Any = None, threshold: Any = None, silent_period: Any = None) -> None:
        super().aad_callback(func, threshold, silent_period)
        if self._aad_cb is not None:
            self.aad_threshold = opt_integer(threshold, 90)
            self.aad_silent_period = opt_integer(silent_period, 1000)

    def state(self) -> dict:
        return {"encoder": "lc3" if self._use_lc3 else "pcm", "aec": self._aec,
                "voice": self._voice, "gain": self._gain}


class ExtSystemStub(SystemStub):
    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self.in_standby = False
        self.standby_entries = 0

    def standby(self, seconds: Any = None) -> None:
        self.standby_entries += 1
        self.in_standby = True
        try:
            super().standby(seconds)
        finally:
            self.in_standby = False

    def _wait_for_wake(self, seconds: float | None) -> str:
        """As the emulator's, plus the activity detector and a phone connecting."""
        deadline = None if seconds is None else time.monotonic() + seconds
        held = []
        try:
            while deadline is None or time.monotonic() < deadline:
                if self._stop_event.is_set():
                    raise EmulatorStopException("Emulator stopped")
                for event in self._event_queue.drain():
                    if event.type == "stop":
                        raise EmulatorStopException("Emulator stopped")
                    if event.type == "connect":
                        return "ble"
                    if event.type == "aad":
                        mic = self._microphone
                        if mic is not None and mic._aad_cb is not None and event.data >= mic.aad_threshold:
                            return "microphone"
                        continue  # too quiet, or nothing listening: dropped
                    source = system_stubs._WAKE_SOURCES.get(event.type)
                    if source is not None:
                        return source
                    if event.type == "ancs":
                        held.append(event)
                time.sleep(0.001)
            return "timeout"
        finally:
            for event in held[:1]:
                self._event_queue.put(event)


class ExtSoundStub(SoundStub):
    def __init__(self, stop_event) -> None:
        super().__init__(stop_event)
        self.tones: list[int] = []
        self.played: list[tuple] = []  # (name, seed, volume, duration_ms) of every sound that started
        self.asked = 0

    def play_async(self, name: Any = None, opts: Any = None) -> object:
        self.asked += 1  # every try, also those the firmware refuses as busy
        result = super().play_async(name, opts)
        if result is True:
            seed = opts["seed"] if opts is not None else None
            self.tones.append(int(seed) if seed is not None else 0)
            name = name.decode("latin-1") if isinstance(name, bytes) else name
            field = (lambda key: opts[key] if opts is not None else None)
            self.played.append((name, field("seed"), field("volume"), field("duration_ms")))
        return result


class ExtDisplayBuffer(DisplayBuffer):
    def __init__(self) -> None:
        super().__init__()
        self.wake_failures = 0
        self.pan_calls: list[tuple[Any, Any]] = []

    def set_pan(self, x: int = None, y: int = None) -> None:
        self.pan_calls.append((x, y))
        super().set_pan(x, y)

    def power_save(self, enable: object = None) -> bool | None:
        if enable is False and self.wake_failures > 0:
            self.wake_failures -= 1
            raise RuntimeError("display did not wake")
        return super().power_save(enable)


class ExtSpeakerStub(SpeakerStub):
    def __init__(self, events: list[str]) -> None:
        self._events = events
        super().__init__()
        self._lock = threading.Lock()
        self._ring = bytearray()
        self._player: threading.Thread | None = None
        self._generation = 0  # one player thread per start(); an older one stops
        self.config: dict = {}
        self.received = bytearray()  # every frame played, in order
        self.writes: list[int] = []  # the size of every write, refused ones too

    def speaker_ble(self, data: bytes) -> None:
        """One write to the audio characteristic."""
        with self._lock:
            self.writes.append(len(data))
            if len(self._ring) + len(data) > SPEAKER_RING:
                self._stats["ble_rejected"] += 1
                self._stats["ble_rejected_bytes"] += len(data)
                return
            self._ring += data
            self._stats["ble_writes"] += 1
            self._stats["ble_bytes"] += len(data)
            self._stats["ring_bytes"] = len(self._ring)
            self._stats["ring_peak"] = max(self._stats["ring_peak"], len(self._ring))

    def start(self, cfg: Any = None) -> None:
        super().start(cfg)
        self._events.append("speaker_start")
        self.config = {key: cfg[key] for key in
                       ("encoder", "sample_rate", "channels", "duration", "bitrate", "volume", "gain", "budget")}
        if self._use_lc3:
            # A new thread each time: after a quick stop() and start() (a flush) the
            # old thread may be on its way out and must not be counted on.
            with self._lock:
                self._generation += 1
                generation = self._generation
            self._player = threading.Thread(target=self._play, args=(generation,), daemon=True)
            self._player.start()

    def _play(self, generation: int) -> None:
        """Plays one frame per 10 ms for as long as this stream runs."""
        started, played = time.monotonic(), 0
        while self._streaming and self._generation == generation:
            due = int((time.monotonic() - started) / 0.01)
            with self._lock:
                size = self._lc3_frame_bytes * self._channels
                while played < due and self._streaming and self._generation == generation and size:
                    played += 1
                    if len(self._ring) >= size:
                        self.received += self._ring[:size]
                        del self._ring[:size]
                        self._stats["frames_decoded"] += 1
                    else:
                        self._stats["silence_blocks"] += 1
                self._stats["ring_bytes"] = len(self._ring)
            time.sleep(0.002)

    def stop(self) -> None:
        with self._lock:
            if self._streaming:
                self._stats["ble_flushed_bytes"] += len(self._ring)
                self._ring.clear()
                self._stats["ring_bytes"] = 0
                self._events.append("speaker_stop")
            super().stop()

    def drop_link(self) -> None:
        """The firmware empties the ring when the phone disconnects."""
        with self._lock:
            self._ring.clear()
            self._stats["ring_bytes"] = 0

    def reset_capture(self) -> None:
        with self._lock:
            self.received.clear()
            self.writes.clear()

    def counters(self) -> dict:
        with self._lock:
            return {key: value - self._stats_base.get(key, 0) if key not in ("ring_bytes", "ring_peak") else value
                    for key, value in self._stats.items()}


class ExtHaloEmulator(HaloEmulator):
    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        # Swapped before the Lua runtime is built, so frame.* binds to these.
        self.events: list[str] = []
        self._microphone = ExtMicrophoneStub(self.events)
        self._sound = ExtSoundStub(self._stop_event)
        self._display = ExtDisplayBuffer()
        self._speaker = ExtSpeakerStub(self.events)
        self._system = ExtSystemStub(
            event_queue=self._event_queue, dispatch_fn=self._dispatch_event, stop_event=self._stop_event,
        )

    @property
    def in_standby(self) -> bool:
        return self._system.in_standby

    @property
    def standby_entries(self) -> int:
        return self._system.standby_entries

    def inject_aad(self, level_db: int = 100) -> None:
        """A sound of `level_db` reaches the microphone's activity detector."""
        self._event_queue.put(Event(type="aad", data=int(level_db)))

    def _dispatch_event(self, event: Event) -> None:
        if event.type == "aad":
            callback = self._microphone._aad_cb
            if callback is not None and event.data >= self._microphone.aad_threshold:
                call_protected("AAD", callback)
        elif event.type != "connect":
            super()._dispatch_event(event)

    def speaker_ble(self, data: bytes) -> None:
        """A write to the audio characteristic (7a230005)."""
        self._speaker.speaker_ble(data)

    def set_bluetooth_connected(self, connected: bool = True) -> None:
        if not connected:
            self._speaker.drop_link()
        elif not self._bluetooth._connected:
            self._event_queue.put(Event(type="connect"))  # a new connection wakes standby
        super().set_bluetooth_connected(connected)

    def fail_display_wake(self, count: int) -> None:
        """The next `count` calls to power_save(false) raise."""
        self._display.wake_failures = count
