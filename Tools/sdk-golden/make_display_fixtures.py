"""Writes Tests/BrilliantKitTests/Fixtures/sdk_display.json and copies the SDK's
sample pictures to Fixtures/sdk-images: what brilliant_sdk's Python display
messages pack for those pictures, and what Brilliant's Halo emulator shows
when the SDK's own example programs get them.

    python make_display_fixtures.py <path to a brilliant_sdk clone at the commit in sdk-lua/VENDORED.md>

Needs numpy, pillow, lz4 and halo-emulator==3.0.0 (the version Tools/halo-emulator pins).
"""
import hashlib
import io
import json
import shutil
import sys
import tempfile
import time
from pathlib import Path

sdk = Path(sys.argv[1]).resolve()
msg_root = sdk / "python/packages/brilliant_msg"
sys.path[:0] = [str(sdk / "python/packages/brilliant_ble/src"), str(msg_root / "src")]

import lz4.frame  # noqa: E402
from halo_emulator import HaloEmulator  # noqa: E402
from PIL import Image  # noqa: E402

from brilliant_msg import (  # noqa: E402
    CircularTextLayout, TxImageSpriteBlock, TxSprite, TxSpriteCoords, TxTextSpriteBlock)

kit = Path(__file__).parents[2]
fixtures = kit / "Tests/BrilliantKitTests/Fixtures"
images = fixtures / "sdk-images"
lua = kit / "Sources/BrilliantKit/Resources/sdk-lua"
apps = msg_root / "examples/lua"
NAMES = ["logo_1bit", "street_2bit", "hotdog_4bit", "rings_1bit"]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def frames(code, payload, size=240):
    """The SDK's framing, without the 0x01 the emulator's link takes off."""
    out = [bytes([code, len(payload) >> 8, len(payload) & 0xFF]) + payload[:size - 3]]
    for at in range(size - 3, len(payload), size - 1):
        out.append(bytes([code]) + payload[at:at + size - 1])
    return out


class Lens:
    """One emulated Halo running an SDK example program."""

    def __init__(self, app, libs):
        self.dir = Path(tempfile.mkdtemp(prefix="sdkdisplay_"))
        for lib in libs:
            shutil.copy(lua / f"{lib}.min.lua", self.dir)
        shutil.copy(apps / app, self.dir)
        (self.dir / "boot.lua").write_text(f"require('{Path(app).stem}')")
        self.printed = []
        self.emu = HaloEmulator(self.dir, print_handler=self.printed.append)
        self.emu.connect()
        self.emu.set_bluetooth_connected(True)
        # The Swift tests start from a lens another program used: both sides clear it first.
        self.emu.execute_lua("frame.display.clear() frame.display.set_font(0, 8, 1)")
        self.emu.start("boot.lua")
        deadline = time.time() + 10
        while "Frame app is running" not in self.printed:
            assert time.time() < deadline, self.printed
            time.sleep(0.05)

    def send(self, code, payload):
        for packet in frames(code, payload):
            self.emu.inject_bluetooth_data(packet)
            time.sleep(0.002)

    def picture(self):
        time.sleep(1.5)
        return sha(self.emu.get_framebuffer().convert("RGB").tobytes())

    def close(self):
        self.emu.stop()


def sprites():
    out = []
    for name in NAMES:
        data = (images / f"{name}.png").read_bytes()
        sprite = TxSprite.from_indexed_png_bytes(data)
        packed = sprite.pack()
        out.append({"name": name, "width": sprite.width, "height": sprite.height, "numColors": sprite.num_colors,
                    "palette": sprite.palette_data.hex(), "packSha256": sha(packed), "packLength": len(packed),
                    "packHead": packed[:64].hex()})
    return out


def compressed():
    out = []
    for name in NAMES[:3]:
        sprite = TxSprite.from_indexed_png_bytes((images / f"{name}.png").read_bytes(), compress=True)
        block = TxImageSpriteBlock(sprite)
        first = block.sprite_lines[0]
        packed = first.pack()
        header = 7 + len(first.palette_data)
        plain = TxSprite(first.width, first.height, first.num_colors, first.palette_data, first.pixel_data).pack()
        out.append({"name": name, "blockPack": block.pack().hex(), "lineHeight": block.sprite_line_height,
                    "lines": len(block.sprite_lines), "firstLinePack": packed.hex(),
                    "firstLinePixels": plain[header:].hex(),
                    "lz4Frame": lz4.frame.compress(b"hello hello hello hello hello", compression_level=9).hex()})
    return out


def blocks():
    sprite = TxSprite.from_indexed_png_bytes((images / "hotdog_4bit.png").read_bytes())
    out = []
    for height, progressive, updatable in ((16, True, True), (20, False, True), (128, True, False)):
        block = TxImageSpriteBlock(sprite, height, progressive, updatable)
        out.append({"lineHeight": height, "progressive": progressive, "updatable": updatable,
                    "pack": block.pack().hex(), "lines": [sha(line.pack()) for line in block.sprite_lines]})
    return out


def small():
    coords = [TxSpriteCoords(0x20, 1, 1), TxSpriteCoords(0x21, 640, 400, 15), TxSpriteCoords(300, 258, 3, 17)]
    text_blocks = [TxTextSpriteBlock(), TxTextSpriteBlock(width=640, line_height=40, font_size=30, max_display_lines=10)]
    return {
        "coords": [{"code": c.code, "x": c.x, "y": c.y, "offset": c.offset, "pack": c.pack().hex()} for c in coords],
        "textBlocks": [{"width": b.width, "lineHeight": b.line_height, "maxLines": b.max_display_lines,
                        "pack": b.pack().hex()} for b in text_blocks],
        "pixelPacks": [{"bpp": bpp, "pixels": bytes(px).hex(),
                        "packed": TxSprite(len(px), 1, 2 ** bpp, b"", bytes(px)).pack()[7:].hex()}
                       for bpp, px in ((1, [1, 0, 1, 1, 0, 0, 0, 1, 1]), (2, [3, 2, 1, 0, 1, 2, 3]),
                                       (4, [15, 0, 7, 8, 1]))],
    }


def circle():
    out = []
    for size, margin, font in ((256, 15.0, 24), (256, 0.0, 16), (200, 20.0, 30)):
        layout = CircularTextLayout(size, size, font, circle_margin=margin)
        for y in range(-10, size + 10, 7):
            for height in (16.0, 28.5):
                got = layout.get_line_layout(float(y), height)
                out.append({"size": size, "margin": margin, "font": font, "y": y, "height": height,
                            "layout": list(got) if got else None})
    return out


def depth1():
    """A palette PNG stored at 1 bit a pixel, to see how the SDK sizes its palette."""
    img = Image.open(images / "rings_1bit.png")
    buffer = io.BytesIO()
    img.save(buffer, "PNG", bits=1)
    (images / "rings_depth1.png").write_bytes(buffer.getvalue())
    sprite = TxSprite.from_indexed_png_bytes(buffer.getvalue())
    return {"numColors": sprite.num_colors, "palette": sprite.palette_data.hex(), "packSha256": sha(sprite.pack())}


def renders():
    out = {"sprite_frame_app": [], "compressed_prog_sprite_frame_app": []}
    lens = Lens("sprite_frame_app.lua", ["data", "sprite"])
    for name in NAMES:
        lens.send(0x20, TxSprite.from_indexed_png_bytes((images / f"{name}.png").read_bytes()).pack())
        out["sprite_frame_app"].append({"name": name, "framebufferSha256": lens.picture()})
    lens.close()
    lens = Lens("compressed_prog_sprite_frame_app.lua", ["data", "image_sprite_block"])
    for name in NAMES[:3]:
        block = TxImageSpriteBlock(TxSprite.from_indexed_png_bytes((images / f"{name}.png").read_bytes(), compress=True))
        lens.send(0x20, block.pack())
        for line in block.sprite_lines:
            lens.send(0x20, line.pack())
        out["compressed_prog_sprite_frame_app"].append({"name": name, "framebufferSha256": lens.picture()})
    lens.close()
    return out


def main():
    images.mkdir(parents=True, exist_ok=True)
    for name in NAMES:
        shutil.copy(msg_root / f"examples/images/{name}.png", images)
    shutil.copy(apps / "sprite_frame_app.lua", fixtures)
    shutil.copy(apps / "compressed_prog_sprite_frame_app.lua", fixtures)
    out = {
        "sdk": (sdk / ".git/HEAD").read_text().strip()[:40],
        "sprites": sprites(),
        "depth1": depth1(),
        "compressed": compressed(),
        "blocks": blocks(),
        "circle": circle(),
        "renders": renders(),
        **small(),
    }
    (fixtures / "sdk_display.json").write_text(json.dumps(out, indent=1) + "\n")
    print("wrote", fixtures / "sdk_display.json")


main()
