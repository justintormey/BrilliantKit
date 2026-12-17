"""Writes Tests/BrilliantKitTests/Fixtures/sdk_sensors.json: what brilliant_sdk's
Python exposure messages pack, and what its RxIMU, RxAutoExpResult and
RxMeteringData read from bytes the SDK's own imu.lua and camera.lua send on
Brilliant's Halo emulator.

    python make_sensor_fixtures.py <path to a brilliant_sdk clone at the commit in sdk-lua/VENDORED.md>

Needs numpy, pillow, lz4 and halo-emulator==3.0.0.
"""
import json
import shutil
import struct
import sys
import tempfile
from pathlib import Path

sdk = Path(sys.argv[1]).resolve()
sys.path[:0] = [str(sdk / "python/packages/brilliant_ble/src"), str(sdk / "python/packages/brilliant_msg/src")]

from halo_emulator import HaloEmulator  # noqa: E402

from brilliant_msg import TxAutoExpSettings, TxManualExpSettings  # noqa: E402
from brilliant_msg.rx_imu import IMUData  # noqa: E402

kit = Path(__file__).parents[2]
lua = kit / "Sources/BrilliantKit/Resources/sdk-lua"


def tx():
    out = []
    for s in (TxAutoExpSettings(), TxAutoExpSettings(0, 0.33, 1.0, 20000, 248, 0.999, 1023),
              TxAutoExpSettings(2, 0.0, 0.5, 4, 1, 0.0, 0)):
        out.append({"name": "TxAutoExpSettings", "fields": vars(s), "pack": s.pack().hex()})
    for s in (TxManualExpSettings(), TxManualExpSettings(16383, 248, 1023, 0, 512),
              TxManualExpSettings(20000, 300, 1100, 64, 140)):
        out.append({"name": "TxManualExpSettings", "fields": vars(s), "pack": s.pack().hex()})
    return out


def emulator():
    folder = Path(tempfile.mkdtemp(prefix="sdksensors_"))
    for lib in ("imu", "camera"):
        shutil.copy(lua / f"{lib}.lua", folder)
    emu = HaloEmulator(folder, print_handler=lambda *_: None)
    emu.connect()
    emu.set_bluetooth_connected(True)
    return emu


def rx():
    out = []
    emu = emulator()
    for compass, accel in (((12.5, -30.25, 41.0), (866.0, 500.0, 0.0)), ((-1.0, 2.0, 3.0), (0.0, 0.0, 1000.0)),
                           ((100.0, 0.0, -50.0), (707.0, -707.0, 120.0))):
        emu.clear_bluetooth_sent()
        emu.set_imu_raw(compass=compass, accel=accel)
        emu.execute_lua("require('imu').send_imu_data(0x0A)")
        data = emu.get_bluetooth_sent()[0]
        values = struct.unpack("<6f", data[2:26])
        reading = IMUData(compass=values[:3], accel=values[3:])
        out.append({"name": "RxIMU", "data": data.hex(), "values": [*values, reading.pitch, reading.roll]})
    emu.clear_bluetooth_sent()
    emu.execute_lua("require('camera').send_autoexp_result({error=0.25, shutter=3072, analog_gain=16, red_gain=121,"
                    " green_gain=64, blue_gain=140, brightness={center_weighted_average=0.5, scene=0.125,"
                    " matrix={r=0.1, g=0.2, b=0.3, average=0.2}, spot={r=0.4, g=0.5, b=0.6, average=0.5}}})")
    data = emu.get_bluetooth_sent()[0]
    out.append({"name": "RxAutoExpResult", "data": data.hex(), "values": list(struct.unpack("<16f", data[1:65]))})
    data = bytes([0x12, 10, 20, 30, 200, 210, 255])
    out.append({"name": "RxMeteringData", "data": data.hex(), "values": list(data[1:7])})
    emu.stop()
    return out


def calibration():
    """test_calibration.py's synthetic tumble, and what compute_calibration makes of it."""
    import math

    import numpy as np

    from brilliant_msg.calibration import _rot, compute_calibration

    rng = np.random.default_rng(1)
    r_true = _rot(np.deg2rad([18.0, -22.0, 0.0]))
    hard = np.array([120.0, -80.0, 60.0])
    incl = math.radians(64.0)
    field, gravity = np.array([0, math.cos(incl), math.sin(incl)]), np.array([0, 0, 1.0])
    accel, mag = [], []
    for _ in range(400):
        d = _rot(rng.uniform(-math.pi, math.pi, 3))
        accel.append(((d.T @ gravity) * 1000.0).tolist())
        mag.append(((r_true @ (d.T @ field)) * 470.0 + hard).tolist())
    cal, info = compute_calibration(mag, accel)
    return {"mag": mag, "accel": accel, "offset": list(cal.offset), "matrix": [list(r) for r in cal.matrix],
            "field_uT": cal.field_uT, "dip_std_before_deg": info["dip_std_before_deg"],
            "dip_std_after_deg": info["dip_std_after_deg"]}


out = {"sdk": (sdk / ".git/HEAD").read_text().strip()[:40], "tx": tx(), "rx": rx(), "calibration": calibration()}
target = kit / "Tests/BrilliantKitTests/Fixtures/sdk_sensors.json"
target.write_text(json.dumps(out, indent=1) + "\n")
print("wrote", target)
