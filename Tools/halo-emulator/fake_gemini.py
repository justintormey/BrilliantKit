"""A stand-in for the Gemini Live API, for tests without a key or the internet.

It follows the documented message shapes. It understands nothing: what it does
next is set through the control port (port + 1000), one JSON object per line.

  {"say": "words"}        transcript and a matching length of quiet tone
  {"heard": "words"}      a transcript of the user
  {"tool": "look"}        ask for a tool
  {"send": {...}}         any raw message
  {"close": true}         drop the connection
  {"refuse": "reason"}    refuse the next connection ("" to stop)
  {"log": true}           reply: what the app has sent so far (audio_energy is the
                          sum of the squares of every audio sample)
"""
import asyncio
import base64
import json
import math
import struct
import sys

import websockets


class Server:
    def __init__(self):
        self.socket = None
        self.refuse = ""
        self.reset()

    def reset(self):
        self.seen = {"setups": [], "audio_bytes": 0, "audio_energy": 0, "photos": [], "stream_photos": [], "texts": [], "tool_results": [], "unknown": []}

    async def app(self, socket):
        if self.refuse:
            await socket.close(1007, self.refuse)
            return
        async for raw in socket:
            message = json.loads(raw)
            if "setup" in message:
                self.seen["setups"].append(message["setup"])
                self.socket = socket
                await self.send({"setupComplete": {}})
                await self.send({"sessionResumptionUpdate": {"newHandle": "handle-1", "resumable": True}})
            elif "realtimeInput" in message:
                part = message["realtimeInput"]
                if "audio" in part:
                    assert part["audio"]["mimeType"] == "audio/pcm;rate=16000"
                    sound = base64.b64decode(part["audio"]["data"])
                    self.seen["audio_bytes"] += len(sound)
                    samples = struct.unpack(f"<{len(sound) // 2}h", sound[:len(sound) // 2 * 2])
                    self.seen["audio_energy"] += sum(x * x for x in samples)
                elif "video" in part:
                    assert part["video"]["mimeType"] == "image/jpeg"
                    self.seen["stream_photos"].append(len(base64.b64decode(part["video"]["data"])))
                elif "text" in part:
                    self.seen["texts"].append(part["text"])
                else:
                    self.seen["unknown"].append(part)
            elif "toolResponse" in message:
                for result in message["toolResponse"]["functionResponses"]:
                    self.photos(result.pop("parts", []))
                    self.seen["tool_results"].append(result)
            elif "clientContent" in message:
                for turn in message["clientContent"]["turns"]:
                    self.photos(turn["parts"])
                    self.seen["texts"] += [part["text"] for part in turn["parts"] if "text" in part]
            else:
                self.seen["unknown"].append(list(message))

    def photos(self, parts):
        for part in parts:
            if "inlineData" in part:
                assert part["inlineData"]["mimeType"] == "image/jpeg"
                self.seen["photos"].append(len(base64.b64decode(part["inlineData"]["data"])))

    async def send(self, message):
        # The real API sends binary frames.
        await self.socket.send(json.dumps(message).encode())

    async def say(self, text):
        words = text.split(" ")
        for i, word in enumerate(words):
            end = "" if i == len(words) - 1 else " "
            samples = [int(800 * math.sin(i * 0.1)) for i in range(24000 // 3)]
            await self.send({"serverContent": {"outputTranscription": {"text": word + end}}})
            await self.send({"serverContent": {"modelTurn": {"parts": [{"inlineData": {
                "mimeType": "audio/pcm;rate=24000",
                "data": base64.b64encode(struct.pack(f"<{len(samples)}h", *samples)).decode()}}]}}})
        await self.send({"serverContent": {"turnComplete": True}})

    async def control(self, reader, writer):
        while line := await reader.readline():
            command, reply = json.loads(line), {"ok": True}
            try:
                if "say" in command:
                    await self.say(command["say"])
                if "heard" in command:
                    await self.send({"serverContent": {"inputTranscription": {"text": command["heard"]}}})
                if "tool" in command:
                    await self.send({"toolCall": {"functionCalls": [{"id": "t1", "name": command["tool"], "args": {}}]}})
                if "send" in command:
                    await self.send(command["send"])
                if "close" in command:
                    await self.socket.close(1011, "test")
                if "refuse" in command:
                    self.refuse = command["refuse"]
                if "reset" in command:
                    self.reset()
                if "log" in command:
                    reply = self.seen
            except Exception as error:
                reply = {"error": repr(error)}
            writer.write(json.dumps(reply).encode() + b"\n")
            await writer.drain()


async def main(port):
    server = Server()
    await asyncio.start_server(server.control, "127.0.0.1", port + 1000, limit=1 << 20)
    async with websockets.serve(server.app, "127.0.0.1", port, max_size=None):
        print(f"fake Gemini on {port}, controls on {port + 1000}", flush=True)
        await asyncio.Future()


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]) if len(sys.argv) > 1 else 18770))
