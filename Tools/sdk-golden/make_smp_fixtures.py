"""Writes Tests/BrilliantKitTests/Fixtures/sdk_smp.json: CBOR items and SMP
request packets as brilliant_sdk's `_smp.py` makes them, the packets its
`ota_flash_firmware` sends for a small image, and responses it decodes.

    python make_smp_fixtures.py <path to a brilliant_sdk clone at the commit in sdk-lua/VENDORED.md>
"""
import asyncio
import hashlib
import json
import sys
from pathlib import Path

sdk = Path(sys.argv[1]).resolve()
sys.path[:0] = [str(sdk / "python/packages/brilliant_ble/src")]

from brilliant_ble import _smp  # noqa: E402

kit = Path(__file__).parents[2]


def hexed(value):
    """JSON for a CBOR value: bytes as {"bytes": hex}."""
    if isinstance(value, (bytes, bytearray)):
        return {"bytes": bytes(value).hex()}
    if isinstance(value, list):
        return [hexed(v) for v in value]
    if isinstance(value, dict):
        return {"map": [[hexed(k), hexed(v)] for k, v in value.items()]}
    return value


ITEMS = [0, 23, 24, 255, 256, 65535, 65536, 4_000_000, True, False, "", "image", "héllo", b"", bytes(range(30)),
         [], [1, "a", b"\x00"], {}, {"image": 0, "len": 300000, "off": 0}, {"hash": bytes(32), "confirm": True},
         {"nested": [{"a": 1}, []]}]


def requests():
    """Every packet one flash of a 1000-byte image sends, with chunks of 384."""
    sent = []
    image = bytes((i * 7) & 0xFF for i in range(1000))

    async def run():
        client = _smp.SmpClient(None)

        async def write(packet):
            sent.append(packet)
            seq, group, cmd = packet[6], int.from_bytes(packet[4:6], "big"), packet[7]
            body = {}
            if group == _smp.GROUP_IMAGE and cmd == _smp.ID_IMAGE_UPLOAD:
                req = _smp.cbor_decode(packet[8:])
                body = {"rc": 0, "off": req["off"] + len(req["data"])}
            elif group == _smp.GROUP_IMAGE and cmd == _smp.ID_IMAGE_STATE:
                body = {"images": [{"slot": 0, "active": True, "hash": bytes([1] * 32)},
                                   {"slot": 1, "active": False, "hash": bytes([2] * 32)}]}
            data = _smp.cbor_encode(body)
            op = _smp.OP_READ_RSP if packet[0] == _smp.OP_READ else _smp.OP_WRITE_RSP
            client.feed(bytes([op, 0]) + len(data).to_bytes(2, "big") + packet[4:6] + bytes([seq, cmd]) + data)

        client._write = write
        sha = hashlib.sha256(image).digest()
        await client.request(_smp.OP_READ, _smp.GROUP_IMAGE, _smp.ID_IMAGE_STATE, {})
        off = 0
        while off < len(image):
            chunk = image[off:off + 384]
            payload = ({"image": 0, "len": len(image), "sha": sha, "off": off, "data": chunk} if off == 0
                       else {"off": off, "data": chunk})
            rsp = await client.request(_smp.OP_WRITE, _smp.GROUP_IMAGE, _smp.ID_IMAGE_UPLOAD, payload)
            off = rsp["off"]
        await client.request(_smp.OP_READ, _smp.GROUP_IMAGE, _smp.ID_IMAGE_STATE, {})
        await client.request(_smp.OP_WRITE, _smp.GROUP_IMAGE, _smp.ID_IMAGE_STATE,
                             {"hash": bytes([2] * 32), "confirm": False})
        await client.request(_smp.OP_WRITE, _smp.GROUP_OS, _smp.ID_OS_RESET, {})

    asyncio.run(run())
    return {"image": image.hex(), "packets": [p.hex() for p in sent]}


# Responses with indefinite lengths and negative numbers, as Zephyr may send them.
RESPONSES = ["bf62726320ff", "a1627263380a", "bf66696d6167657381bf64736c6f7401666163746976"
             "65f46468617368425f5fffff", "5f42010241ffff", "7f61616162ff", "f6"]

out = {
    "sdk": (sdk / ".git/HEAD").read_text().strip()[:40],
    "cbor": [{"value": hexed(v), "encoded": _smp.cbor_encode(v).hex()} for v in ITEMS],
    "decoded": [{"encoded": r, "value": hexed(_smp.cbor_decode(bytes.fromhex(r)))} for r in RESPONSES],
    "flash": requests(),
}
target = kit / "Tests/BrilliantKitTests/Fixtures/sdk_smp.json"
target.write_text(json.dumps(out, indent=1) + "\n")
print("wrote", target)
