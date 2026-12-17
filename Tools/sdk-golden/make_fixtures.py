"""Writes Tests/BrilliantKitTests/Fixtures/sdk_golden.json: what brilliant_sdk's
own Python code sends, byte for byte, for fixed inputs. The Swift tests check
BrilliantBle and the Tx types against it.

    python make_fixtures.py <path to a brilliant_sdk clone at the commit in sdk-lua/VENDORED.md>

Needs bleak, numpy, pillow and lz4 (the SDK's own dependencies). No glasses:
a stand-in Bluetooth client records every write and answers like data.lua.
"""
import asyncio
import json
import sys
from pathlib import Path

sdk = Path(sys.argv[1]).resolve()
sys.path[:0] = [str(sdk / "python/packages/brilliant_ble/src"), str(sdk / "python/packages/brilliant_msg/src")]

from brilliant_ble import BrilliantBle, BrilliantDeviceType  # noqa: E402
from brilliant_ble.brilliant_ble import ble_write_size  # noqa: E402
from brilliant_msg.rx_audio import RxAudio  # noqa: E402
from brilliant_msg.tx_capture_settings import TxCaptureSettings  # noqa: E402
from brilliant_msg.tx_code import TxCode  # noqa: E402
from brilliant_msg.tx_plain_text import TxPlainText  # noqa: E402


class Client:
    """Records writes; answers a data write with data.lua's ACK and a Lua line with a print."""

    def __init__(self, ble, mtu):
        self.ble, self.mtu_size, self.is_connected, self.writes = ble, mtu, True, []

    async def write_gatt_char(self, _char, data, response=False):
        data = bytes(data)
        self.writes.append(data)
        if data[0] == 1:
            answer = b"\x01\x01\x00\x00"
        elif data[0] >= 0x20:
            answer = b"nil" if data.endswith(b"print(nil)") else b"1"
        else:
            return
        asyncio.get_running_loop().call_soon(
            lambda: asyncio.ensure_future(self.ble._notification_handler(None, bytearray(answer))))


def ble_for(kind, mtu):
    ble = BrilliantBle()
    # BrilliantBle.__init__'s placeholder handlers take no argument; connect() replaces
    # them with one-argument ones, but this stand-in skips connect(), so set those here.
    ble._user_data_response_handler = ble._user_print_response_handler = lambda *_: None
    ble._client = Client(ble, mtu)
    ble._type = kind
    ble._tx_characteristic = "tx"
    return ble


def payload(n):
    return bytes((i * 7 + 3) % 256 for i in range(n))


async def messages():
    cases = []
    for kind, mtu in ((BrilliantDeviceType.HALO, 185), (BrilliantDeviceType.HALO, 247),
                      (BrilliantDeviceType.HALO, 515), (BrilliantDeviceType.FRAME, 185)):
        for code, size in ((0x80, 0), (0x0a, 5), (0x20, 178), (0x20, 179), (0x42, 1000), (0x42, 10 * 1024)):
            ble = ble_for(kind, mtu)
            await ble.send_message(code, payload(size))
            await ble.wait_for_acks()
            cases.append({"device": kind.value, "mtu": mtu, "code": code, "size": size,
                          "writes": [w.hex() for w in ble._client.writes]})
    return cases


async def uploads():
    text = 'local s = "quote\\" back\\\\slash\ttab\r\nnewline" -- café ☃ \U0001F600 \'single\'\n' * 12
    cases = []
    for mtu in (185, 247):
        ble = ble_for(BrilliantDeviceType.HALO, mtu)
        await ble.upload_file_from_string(text, "lib.lua")
        cases.append({"mtu": mtu, "path": "lib.lua", "content": text,
                      "writes": [w.decode() for w in ble._client.writes]})
    return cases


def tx():
    def entry(name, message):
        return {"name": name, "fields": vars(message), "bytes": message.pack().hex()}
    return [
        entry("TxPlainText", TxPlainText("Hello")),
        entry("TxPlainText", TxPlainText("café ☃", x=300, y=2, palette_offset=17, spacing=260)),
        entry("TxCode", TxCode()),
        entry("TxCode", TxCode(value=300)),
        entry("TxCaptureSettings", TxCaptureSettings()),
        entry("TxCaptureSettings", TxCaptureSettings(resolution=640, quality_index=2, pan=-140, raw=True)),
        entry("TxCaptureSettings", TxCaptureSettings(resolution=720, quality_index=0, pan=140)),
    ]


def wav():
    return [{"pcm": payload(n).hex(), "rate": rate, "bits": bits,
             "wav": RxAudio.to_wav_bytes(payload(n), rate, bits).hex()} for n, rate, bits in ((10, 8000, 8), (12, 16000, 16))]


async def main():
    out = {
        "sdk": "brilliant_sdk python packages, " + (sdk / ".git/HEAD").read_text().strip()[:40],
        "bleWriteSize": {str(n): ble_write_size(n) for n in (20, 182, 243, 244, 245, 300, 495, 496, 509, 512)},
        "messages": await messages(),
        "uploads": await uploads(),
        "tx": tx(),
        "wav": wav(),
    }
    target = Path(__file__).parents[2] / "Tests/BrilliantKitTests/Fixtures/sdk_golden.json"
    target.parent.mkdir(exist_ok=True)
    target.write_text(json.dumps(out, indent=1, ensure_ascii=False) + "\n")
    print(f"wrote {target}: {len(out['messages'])} messages, {len(out['uploads'])} uploads, {len(out['tx'])} Tx")


asyncio.run(main())
