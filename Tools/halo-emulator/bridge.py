"""A virtual Halo on a TCP port, for EmulatorTransport.

    python bridge.py [port]          the glasses
    port + 1000                      controls, one JSON object per line:
      {"button": "single"}           press ("single", "double", "long")
      {"tap": "double"}
      {"imu_raw": {"compass": [x, y, z], "accel": [x, y, z]}}
                                     the IMU's raw readings, as the dies give them
      {"mic": "<base64 bytes>"}      sound for the microphone: PCM, or LC3 frames
                                     when the program asked for LC3 (bytes go in as given)
      {"picture": "<base64 image>"}  what the camera sees
      {"camera_error": true}         the next photo fails
      {"display_wake_fail": n}       the next n tries to wake the lens fail
      {"aad": 95}                    a sound of 95 dB for the activity detector (wakes standby
                                     when it is armed and the sound is loud enough)
      {"wake": "button"}             a press ("button") or a tap ("tap"), as from standby
      {"battery": 40}                the battery level the firmware reports
      {"charging": true}             on or off the charger
      {"drop": true}                 cut the link
      {"lens": true}                 reply: what is lit ("lit" pixels, "rows" bands, "box"), the
                                     framebuffer's "sha256" (RGB bytes) and a PNG
      {"state": true}                reply: microphone, camera and speaker on or off,
                                     the microphone's encoder, aec, voice and gain, and
                                     "standby", "wakeup_source", "standby_entries" and
                                     the display "pan" [x, y]
      {"speaker": true}              reply: the speaker stream: "streaming", its "config",
                                     every frame played ("received", base64), the size of
                                     every write ("writes") and the firmware "stats"
      {"speaker_reset": true}        forget the played frames and write sizes
      {"events": true}               reply: microphone and speaker starts and stops,
                                     in order ("mic_start", "speaker_stop", ...)

It copies the firmware's command line: one write is one line, split again on
any newline inside it, and 0x03 interrupts. Messages of kind 1 are writes to the
speaker's audio characteristic. It does not copy radio timing, pairing or
memory limits.
"""
import base64
import hashlib
import io
import json
import logging
import socket
import socketserver
import struct
import sys
import tempfile
import threading
import time

from halo_ext import ExtHaloEmulator as HaloEmulator
from PIL import Image, ImageDraw

logging.basicConfig(level=logging.INFO, format="%(message)s")
log = logging.getLogger("bridge")


class Glasses:
    def __init__(self):
        self.client = None
        self.lock = threading.Lock()
        self.emu = HaloEmulator(tempfile.mkdtemp(prefix="halo_"), print_handler=self.printed)
        self.emu._bluetooth.add_send_listener(lambda data: self.notify(b"\x01" + data))
        self.emu.set_bluetooth_connected(False)
        self.emu.connect()

    def printed(self, text):
        # The emulator's Lua strings are latin-1 (one char a byte): send the bytes back as they are.
        try:
            raw = text.encode("latin-1")
        except UnicodeEncodeError:
            raw = text.encode()
        self.notify(raw + b"\n")

    def notify(self, data):
        with self.lock:
            if self.client:
                try:
                    self.client.sendall(struct.pack(">IB", len(data) + 1, 0) + data)
                except OSError:
                    pass

    def write(self, data):
        if not data:
            return
        if data[0] == 1:
            self.emu.inject_bluetooth_data(data[1:])
        elif data[0] in (3, 4, 5):
            self.emu.stop()
            self.emu.connect()
        else:
            # Bytes as they are: the emulator's Lua runs strings as latin-1, so UTF-8 passes through.
            for line in data.decode("latin-1").split("\n"):
                if line:
                    self.run(line)

    def run(self, line):
        if line.lstrip().startswith("require("):  # runs until it is interrupted
            (self.emu._sandbox_dir / "boot.lua").write_text(line)
            self.emu.start("boot.lua")
            return
        try:
            self.emu.execute_lua(line)
        except Exception as error:
            self.printed(str(error))

    def attach(self, sock):
        with self.lock:
            if self.client:  # one connection at a time, like Halo
                return False
            self.client = sock
        self.emu.set_bluetooth_connected(True)
        return True

    def detach(self):
        with self.lock:
            self.client = None
        self.emu.set_bluetooth_connected(False)

    def control(self, command):
        if "button" in command:
            getattr(self.emu, f"inject_button_{command['button']}")()
        if "tap" in command:
            self.emu.inject_imu_tap(command["tap"])
        if "imu_raw" in command:
            raw = command["imu_raw"]
            self.emu.set_imu_raw(compass=tuple(raw["compass"]), accel=tuple(raw["accel"]))
        if "mic" in command:
            self.emu.inject_microphone_data(base64.b64decode(command["mic"]))
        if "picture" in command:
            self.emu.set_camera_image(base64.b64decode(command["picture"]))
        if "camera_error" in command:
            self.emu.inject_camera_capture_error()
        if "display_wake_fail" in command:
            self.emu.fail_display_wake(int(command["display_wake_fail"]))
        if "aad" in command:
            self.emu.inject_aad(int(command["aad"]))
        if "wake" in command:
            if command["wake"] == "tap":
                self.emu.inject_imu_tap("single")
            else:
                self.emu.inject_button_single()
        if "battery" in command:
            self.emu.set_battery_level(int(command["battery"]))
        if "charging" in command:
            self.emu.set_battery_charging(bool(command["charging"]))
        if "drop" in command and self.client:
            self.client.shutdown(socket.SHUT_RDWR)
        if "events" in command:
            return {"events": list(self.emu.events)}
        if "ancs_available" in command:
            self.emu.set_ancs_available(bool(command["ancs_available"]))
        if "ancs_app_name" in command:
            self.emu.set_ancs_app_name(*command["ancs_app_name"])
        if "ancs" in command:
            return {"uid": self.emu.inject_ancs_notification(**command["ancs"])}
        if "ancs_actions" in command:
            return {"actions": [list(a) for a in self.emu.get_ancs_actions()]}
        if "sounds" in command:
            return {"played": [list(p) for p in self.emu._sound.played]}
        if "clock" in command:
            clock = self.emu._time
            return {"utc": clock._utc_base + time.monotonic(), "zone": clock._format_zone()}
        if "speaker_reset" in command:
            self.emu._speaker.reset_capture()
        if "speaker" in command:
            speaker = self.emu._speaker
            return {"streaming": speaker._streaming, "config": speaker.config,
                    "received": base64.b64encode(bytes(speaker.received)).decode(),
                    "writes": list(speaker.writes), "stats": speaker.counters()}
        if "state" in command:
            return {"mic": self.emu._microphone._streaming, "camera": self.emu._camera._active,
                    "speaker": self.emu._speaker._streaming,
                    "standby": self.emu.in_standby, "wakeup_source": self.emu._system.wakeup_source(),
                    "standby_entries": self.emu.standby_entries,
                    "pan": list(self.emu._display.get_pan()),
                    "running": self.emu.is_running(), **self.emu._microphone.state()}
        if "lens" in command:
            picture = self.emu.get_framebuffer().convert("RGB")
            circle = Image.new("L", (256, 256), 0)
            ImageDraw.Draw(circle).ellipse((0, 0, 255, 255), fill=255)
            gray = picture.convert("L")
            outside = Image.composite(Image.new("L", (256, 256), 0), gray, circle)
            seen = Image.composite(picture, Image.new("RGB", (256, 256), (45, 45, 45)), circle)
            png = io.BytesIO()
            seen.save(png, "PNG")
            return {"lit": sum(v > 0 for v in gray.getdata()), "outside": sum(v > 0 for v in outside.getdata()),
                    "rows": self.rows(gray), "box": list(gray.getbbox() or []),
                    "sha256": hashlib.sha256(picture.tobytes()).hexdigest(), "png": base64.b64encode(png.getvalue()).decode()}
        return {"ok": True}

    @staticmethod
    def rows(gray):
        """Top edges of the 24-pixel text bands that have something in them."""
        return [top for top in (32, 60, 84, 108, 132, 156, 180)
                if gray.crop((0, top, 256, top + 16)).getbbox()]


def read(sock, count):
    data = b""
    while len(data) < count:
        more = sock.recv(count - len(data))
        if not more:
            raise ConnectionError
        data += more
    return data


def serve(port):
    glasses = Glasses()

    class Phone(socketserver.BaseRequestHandler):
        def handle(self):
            self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            if not glasses.attach(self.request):
                return
            log.info("phone connected")
            try:
                while True:
                    length = struct.unpack(">I", read(self.request, 4))[0]
                    body = read(self.request, length)
                    if body[0] == 0:
                        glasses.write(body[1:])
                    elif body[0] == 1:
                        glasses.emu.speaker_ble(body[1:])
            except (ConnectionError, OSError):
                log.info("phone gone")
            finally:
                glasses.detach()

    class Controls(socketserver.StreamRequestHandler):
        def handle(self):
            try:
                for line in self.rfile:
                    try:
                        reply = glasses.control(json.loads(line))
                    except Exception as error:
                        reply = {"error": repr(error)}
                    self.wfile.write(json.dumps(reply).encode() + b"\n")
            except ConnectionError:
                pass

    socketserver.ThreadingTCPServer.allow_reuse_address = True
    socketserver.ThreadingTCPServer.daemon_threads = True
    threading.Thread(
        target=socketserver.ThreadingTCPServer(("127.0.0.1", port + 1000), Controls).serve_forever, daemon=True
    ).start()
    log.info("virtual Halo on %d, controls on %d", port, port + 1000)
    socketserver.ThreadingTCPServer(("127.0.0.1", port), Phone).serve_forever()


if __name__ == "__main__":
    serve(int(sys.argv[1]) if len(sys.argv) > 1 else 18765)
