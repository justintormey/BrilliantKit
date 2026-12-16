"""Brilliant's Halo emulator (halo-emulator 3.0.0, pinned) with the extra
detail these tests need. Used by bridge.py and test_halo_app.py.

- Microphone: remembers the LC3 frame size of the running stream and counts
  starts. Reads stay byte-accurate, as on firmware (lua_microphone.c), so
  halo_app.lua's own frame carry is what gets tested.
- Sound: records the seed of every tone that played.
- Display: `fail_display_wake(n)` makes the next n `power_save(false)` calls
  raise, as a panel that is slow to come back after standby can.
"""
from __future__ import annotations

from typing import Any

from halo_emulator import HaloEmulator
from halo_emulator.display import DisplayBuffer
from halo_emulator.stubs._lua import opt_integer
from halo_emulator.stubs.microphone import MicrophoneStub
from halo_emulator.stubs.sound import SoundStub


class ExtMicrophoneStub(MicrophoneStub):
    def __init__(self) -> None:
        super().__init__()
        self._lc3_frame_bytes = 0
        self.starts = 0

    def start(self, cfg: Any = None) -> None:
        super().start(cfg)
        self.starts += 1
        if self._use_lc3:
            duration = opt_integer(cfg["duration"], 1000)
            bitrate = opt_integer(cfg["bitrate"], 16000)
            self._lc3_frame_bytes = bitrate * duration // 800000
        else:
            self._lc3_frame_bytes = 0

    def state(self) -> dict:
        return {"encoder": "lc3" if self._use_lc3 else "pcm", "aec": self._aec,
                "voice": self._voice, "gain": self._gain}


class ExtSoundStub(SoundStub):
    def __init__(self, stop_event) -> None:
        super().__init__(stop_event)
        self.tones: list[int] = []

    def play_async(self, name: Any = None, opts: Any = None) -> object:
        result = super().play_async(name, opts)
        if result is True:
            seed = opts["seed"] if opts is not None else None
            self.tones.append(int(seed) if seed is not None else 0)
        return result


class ExtDisplayBuffer(DisplayBuffer):
    def __init__(self) -> None:
        super().__init__()
        self.wake_failures = 0

    def power_save(self, enable: object = None) -> bool | None:
        if enable is False and self.wake_failures > 0:
            self.wake_failures -= 1
            raise RuntimeError("display did not wake")
        return super().power_save(enable)


class ExtHaloEmulator(HaloEmulator):
    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        # Swapped before the Lua runtime is built, so frame.* binds to these.
        self._microphone = ExtMicrophoneStub()
        self._sound = ExtSoundStub(self._stop_event)
        self._display = ExtDisplayBuffer()

    def fail_display_wake(self, count: int) -> None:
        """The next `count` calls to power_save(false) raise."""
        self._display.wake_failures = count
