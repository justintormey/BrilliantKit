"""A stand-in for ElevenLabs' Agents API (ElevenAgents), for tests without a key or the internet.

  python fake_elevenlabs.py PORT

serves the HTTP API and the conversation WebSocket on 127.0.0.1:PORT (API base
http://127.0.0.1:PORT) and the controls on PORT + 1000. It follows the documented
message shapes. It understands nothing: what it does next is set through the
control port, one JSON object per line, one JSON line back.

  {"say": "words"}              agent_response, then a matching length of quiet
                                16 kHz tone as audio events in ~100 ms chunks, paced
                                in real time (add "burst": true to send at once)
  {"heard": "words"}            a user_transcript
  {"interrupt": true}           an interruption; the current reply's audio stops

Event ids follow ElevenLabs (live check 2026-12-17): a user turn (heard,
interrupt, a multimodal_message) takes a new id, and the reply to it, with any
tool call, carries that same id. An interruption's id is the new turn's, so a
client drops only events with a lower id. A multimodal_message interrupts, as
it does at ElevenLabs.
  {"correct": "shorter text"}   agent_response_correction for the last response
  {"tool": "name", "parameters": {...}}   a client_tool_call
  {"send": {...}}               any raw message
  {"end_call": true}            agent_tool_response for end_call, then close with 1000,
                                as the end_call system tool does
  {"drop": true}                abort the TCP connection, no close frame
  {"close": 4300}               close with that code
  {"error": "msg"}              a client_error event
  {"refuse_key": true}          every request that needs a key gets 401 (false stops)
  {"refuse_upload": 413}        every file upload gets that status (0 stops)
  {"http_delay": 1.5}           every HTTP reply waits that many seconds (0 stops)
  {"log": true}                 reply: agents, tools, conversations (override,
                                audio_bytes, audio_energy = sum of the squares of
                                every audio sample, pings, pongs, tool results,
                                contextual updates, user messages, multimodal
                                messages, files, closed_by_client), signed_urls and
                                key_seen_in_url
  {"reset": true}               forget everything

HTTP: agents (list/search, create, get), tools (list, create),
conversation/get-signed-url, conversations/{id}/files (multipart, key required as for an auth agent).
The xi-api-key header must be non-empty and not "bad"; the key is never logged.

Not modelled: real speech recognition, VAD, turn taking, the LLM, voices,
latency, rate limits, billing, and signed URL expiry.
"""
import asyncio
import base64
import email.parser
import email.policy
import json
import math
import secrets
import struct
import sys
from urllib.parse import parse_qs, unquote, urlsplit

from websockets.exceptions import InvalidState
from websockets.frames import Opcode
from websockets.server import ServerProtocol

PING_SECONDS = 2.0
REASONS = {200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Content Too Large"}


class Socket:
    """One WebSocket connection over websockets' sans-I/O protocol."""

    def __init__(self, protocol, reader, writer):
        self.protocol, self.reader, self.writer = protocol, reader, writer
        self.server_closed = False

    def flush(self):
        for data in self.protocol.data_to_send():
            if data:
                self.writer.write(data)
            elif self.writer.can_write_eof() and not self.writer.is_closing():
                self.writer.write_eof()

    async def send(self, message):
        self.protocol.send_text(json.dumps(message).encode())
        self.flush()
        await self.writer.drain()

    async def close(self, code, reason=""):
        self.server_closed = True
        self.protocol.send_close(code, reason)
        self.flush()
        await self.writer.drain()

    def drop(self):
        self.server_closed = True
        self.writer.transport.abort()


class Server:
    def __init__(self, port):
        self.port = port
        self.socket = None
        self.reset()

    def reset(self):
        self.refuse_key = False
        self.refuse_upload = 0
        self.http_delay = 0.0
        self.agents, self.tools, self.conversations = {}, [], {}
        self.signatures = {}
        self.signed_urls = 0
        self.keys, self.targets = set(), []
        self.counts = {"agent": 0, "tool": 0, "conv": 0, "file": 0, "call": 0}
        self.conversation = None
        self.event_id = 0
        self.turn_open = False
        self.last_reply_id = 0
        self.last_response = None
        self.speaking = None

    def next(self, kind):
        self.counts[kind] += 1
        return f"{kind}_{self.counts[kind]}"

    # HTTP

    async def connection(self, reader, writer):
        try:
            head = await reader.readuntil(b"\r\n\r\n")
        except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, ConnectionError):
            writer.close()
            return
        lines = head.decode("latin-1").split("\r\n")
        try:
            method, target, _ = lines[0].split(" ", 2)
        except ValueError:
            writer.close()
            return
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                name, value = line.split(":", 1)
                headers[name.strip().lower()] = value.strip()
        self.targets.append(unquote(target))
        if "websocket" in headers.get("upgrade", "").lower():
            await self.websocket(head, target, reader, writer)
            return
        body = b""
        if int(headers.get("content-length", "0") or 0):
            body = await reader.readexactly(int(headers["content-length"]))
        if self.http_delay:
            await asyncio.sleep(self.http_delay)
        try:
            status, reply = self.http(method, target, headers, body)
        except Exception as error:
            status, reply = 400, {"detail": {"status": "bad_request", "message": repr(error)}}
        data = json.dumps(reply).encode()
        writer.write(f"HTTP/1.1 {status} {REASONS.get(status, 'Error')}\r\nContent-Type: application/json\r\n"
                     f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)
        await writer.drain()
        writer.close()

    def http(self, method, target, headers, body):
        url = urlsplit(target)
        path, query = url.path.rstrip("/"), {k: v[0] for k, v in parse_qs(url.query).items()}
        parts = path.split("/")
        key = headers.get("xi-api-key", "")
        if key:
            self.keys.add(key)
        # The kit's agents have auth on, so ElevenLabs wants the key on uploads too
        # (live check 2026-12-16: 401 sign_in_required without it).
        if method == "POST" and len(parts) == 6 and parts[1:4] == ["v1", "convai", "conversations"] and parts[5] == "files":
            if not key:
                return 401, {"detail": {"status": "sign_in_required",
                                        "message": "Neither authorization header nor xi-api-key received"}}
            return self.upload(parts[4], headers, body)
        if not key or key == "bad" or self.refuse_key:
            return 401, {"detail": {"status": "invalid_api_key", "message": "Invalid API key"}}
        if path == "/v1/convai/agents" and method == "GET":
            search = query.get("search", "").lower()
            size = int(query.get("page_size", "30"))
            found = [{"agent_id": a["agent_id"], "name": a.get("name"), "tags": a.get("tags", [])}
                     for a in self.agents.values() if search in (a.get("name") or "").lower()]
            return 200, {"agents": found[:size], "has_more": len(found) > size}
        if path == "/v1/convai/agents/create" and method == "POST":
            agent = json.loads(body or b"{}")
            agent["agent_id"] = self.next("agent")
            self.agents[agent["agent_id"]] = agent
            return 200, {"agent_id": agent["agent_id"]}
        if len(parts) == 5 and parts[1:4] == ["v1", "convai", "agents"] and method == "GET":
            if parts[4] not in self.agents:
                return 404, not_found("agent")
            return 200, self.agents[parts[4]]
        if len(parts) == 5 and parts[1:4] == ["v1", "convai", "agents"] and method == "PATCH":
            # ElevenLabs merges a partial update into the agent (live check 2026-12-17).
            if parts[4] not in self.agents:
                return 404, not_found("agent")
            merge(self.agents[parts[4]], json.loads(body or b"{}"))
            self.counts["patch"] = self.counts.get("patch", 0) + 1
            return 200, self.agents[parts[4]]
        if path == "/v1/convai/tools" and method == "GET":
            return 200, {"tools": self.tools}
        if path == "/v1/convai/tools" and method == "POST":
            tool = {"id": self.next("tool"), "tool_config": json.loads(body or b"{}")["tool_config"]}
            self.tools.append(tool)
            return 200, tool
        if path == "/v1/convai/conversation/get-signed-url" and method == "GET":
            agent_id = query.get("agent_id", "")
            if agent_id not in self.agents:
                return 404, not_found("agent")
            signature = secrets.token_urlsafe(16)
            self.signatures[signature] = agent_id
            self.signed_urls += 1
            return 200, {"signed_url": f"ws://127.0.0.1:{self.port}/v1/convai/conversation"
                                       f"?agent_id={agent_id}&conversation_signature={signature}"}
        return 404, not_found("route")

    def upload(self, conversation_id, headers, body):
        if conversation_id not in self.conversations:
            return 404, not_found("conversation")
        if self.refuse_upload:
            return self.refuse_upload, {"detail": {"status": "upload_refused", "message": "file refused"}}
        message = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
            b"Content-Type: " + headers.get("content-type", "").encode() + b"\r\n\r\n" + body)
        for part in message.iter_parts():
            if part.get_param("name", header="content-disposition") == "file":
                data = part.get_payload(decode=True) or b""
                record = {"file_id": self.next("file"), "size": len(data), "content_type": part.get_content_type()}
                self.conversations[conversation_id]["files"].append(record)
                return 200, {"file_id": record["file_id"]}
        return 400, {"detail": {"status": "bad_request", "message": "missing field: file"}}

    # WebSocket

    async def websocket(self, head, target, reader, writer):
        url = urlsplit(target)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        signature = query.get("conversation_signature", "")
        if url.path != "/v1/convai/conversation" or self.signatures.get(signature) != query.get("agent_id"):
            data = b'{"detail":{"status":"invalid_signature","message":"Invalid conversation signature"}}'
            writer.write(f"HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: {len(data)}\r\n"
                         f"Connection: close\r\n\r\n".encode() + data)
            await writer.drain()
            writer.close()
            return
        protocol = ServerProtocol(max_size=None)
        protocol.receive_data(head)
        request = protocol.events_received()[0]
        protocol.send_response(protocol.accept(request))
        socket = Socket(protocol, reader, writer)
        socket.flush()
        conversation = {"conversation_id": self.next("conv"), "agent_id": query["agent_id"], "override": None,
                        "audio_bytes": 0, "audio_energy": 0, "pings": 0, "pongs": 0, "user_activity": 0,
                        "tool_results": [], "contextual_updates": [], "user_messages": [], "multimodal_messages": [], "order": [],
                        "files": [], "unknown": [], "closed_by_client": False}
        self.conversations[conversation["conversation_id"]] = conversation
        self.socket, self.conversation = socket, conversation
        pinger = asyncio.ensure_future(self.ping(socket, conversation))
        fragments = []
        try:
            while True:
                data = await reader.read(65536)
                if data:
                    protocol.receive_data(data)
                else:
                    protocol.receive_eof()
                for frame in protocol.events_received():
                    if frame.opcode == Opcode.CLOSE and not socket.server_closed:
                        conversation["closed_by_client"] = True
                    if frame.opcode in (Opcode.TEXT, Opcode.CONT):
                        fragments.append(frame.data)
                        if frame.fin:
                            await self.receive(socket, conversation, json.loads(b"".join(fragments)))
                            fragments = []
                socket.flush()
                if not data:
                    if not socket.server_closed:
                        conversation["closed_by_client"] = True
                    break
                if protocol.close_expected():
                    break
        except (ConnectionError, OSError, InvalidState):
            pass
        finally:
            pinger.cancel()
            if self.socket is socket and self.speaking:
                self.speaking.cancel()
            writer.close()

    async def receive(self, socket, conversation, message):
        kind = message.get("type")
        if kind in ("client_tool_result", "contextual_update", "user_message", "multimodal_message"):
            conversation["order"].append(kind)
        if "user_audio_chunk" in message:
            sound = base64.b64decode(message["user_audio_chunk"])
            conversation["audio_bytes"] += len(sound)
            samples = struct.unpack(f"<{len(sound) // 2}h", sound[:len(sound) // 2 * 2])
            conversation["audio_energy"] += sum(x * x for x in samples)
        elif kind == "conversation_initiation_client_data":
            conversation["override"] = message.get("conversation_config_override")
            await socket.send({"type": "conversation_initiation_metadata", "conversation_initiation_metadata_event": {
                "conversation_id": conversation["conversation_id"],
                "agent_output_audio_format": "pcm_16000", "user_input_audio_format": "pcm_16000"}})
            # A conversation may only name tools already attached to the agent: ElevenLabs
            # starts it, then closes with 1008 (live check 2026-12-17).
            asked = (((conversation["override"] or {}).get("agent") or {}).get("prompt") or {}).get("tool_ids") or []
            agent = self.agents.get(conversation["agent_id"], {})
            attached = ((agent.get("conversation_config") or {}).get("agent") or {}).get("prompt", {}).get("tool_ids") or []
            missing = [t for t in asked if t not in attached]
            if missing:
                await socket.close(1008, f"Tool IDs not attached to this agent: {missing}")
        elif kind == "pong":
            if 0 < message.get("event_id", 0) <= conversation["pings"]:
                conversation["pongs"] += 1
        elif kind == "client_tool_result":
            conversation["tool_results"].append({k: message.get(k) for k in ("tool_call_id", "result", "is_error")})
        elif kind == "contextual_update":
            conversation["contextual_updates"].append(message.get("text"))
        elif kind == "user_message":
            conversation["user_messages"].append(message.get("text"))
        elif kind == "user_activity":
            conversation["user_activity"] += 1
        elif kind == "multimodal_message":
            conversation["multimodal_messages"].append(message)
            if self.speaking:
                self.speaking.cancel()
                self.speaking = None
            await socket.send({"type": "interruption", "interruption_event": {"event_id": self.open_turn()}})
        else:
            conversation["unknown"].append(message)

    async def ping(self, socket, conversation):
        try:
            while True:
                await asyncio.sleep(PING_SECONDS)
                conversation["pings"] += 1
                await socket.send({"type": "ping", "ping_event": {"event_id": conversation["pings"], "ping_ms": 50}})
        except (ConnectionError, OSError, InvalidState):
            pass

    # Controls

    def open_turn(self):
        self.event_id += 1
        self.turn_open = True
        return self.event_id

    def reply_id(self):
        """The id for a reply: the open turn's, or a new one."""
        if self.turn_open:
            self.turn_open = False
        else:
            self.event_id += 1
        return self.event_id

    async def say(self, text, event_id, burst):
        chunk = 1600  # 100 ms at 16 kHz
        samples = [int(800 * math.sin(i * 0.1)) for i in range(16000 // 3 * len(text.split()))]
        socket = self.socket
        try:
            for start in range(0, len(samples), chunk):
                piece = samples[start:start + chunk]
                await socket.send({"type": "audio", "audio_event": {
                    "audio_base_64": base64.b64encode(struct.pack(f"<{len(piece)}h", *piece)).decode(),
                    "event_id": event_id, "is_final": False}})
                if not burst:
                    await asyncio.sleep(0.1)
        except (ConnectionError, OSError, InvalidState):
            pass

    async def control(self, reader, writer):
        while line := await reader.readline():
            command, reply = json.loads(line), {"ok": True}
            try:
                if "say" in command:
                    if self.speaking:
                        self.speaking.cancel()
                    self.last_reply_id = self.reply_id()
                    self.last_response = command["say"]
                    await self.socket.send({"type": "agent_response", "agent_response_event": {
                        "agent_response": command["say"], "event_id": self.event_id}})
                    if command.get("burst"):
                        await self.say(command["say"], self.event_id, True)
                    else:
                        self.speaking = asyncio.ensure_future(self.say(command["say"], self.event_id, False))
                    reply["event_id"] = self.event_id
                if "heard" in command:
                    self.open_turn()
                    await self.socket.send({"type": "user_transcript", "user_transcription_event": {
                        "user_transcript": command["heard"], "event_id": self.event_id}})
                if "interrupt" in command:
                    if self.speaking:
                        self.speaking.cancel()
                        self.speaking = None
                    await self.socket.send({"type": "interruption", "interruption_event": {"event_id": self.open_turn()}})
                if "correct" in command:
                    await self.socket.send({"type": "agent_response_correction", "agent_response_correction_event": {
                        "original_agent_response": self.last_response, "corrected_agent_response": command["correct"],
                        "event_id": self.last_reply_id}})
                    self.last_response = command["correct"]
                if "tool" in command:
                    if not self.turn_open:
                        self.open_turn()
                    call_id = self.next("call")
                    await self.socket.send({"type": "client_tool_call", "client_tool_call": {
                        "tool_name": command["tool"], "tool_call_id": call_id,
                        "parameters": command.get("parameters", {}), "event_id": self.event_id,
                        "expects_response": True}})
                    reply["tool_call_id"] = call_id
                if "send" in command:
                    await self.socket.send(command["send"])
                if "error" in command:
                    await self.socket.send({"type": "client_error", "error_event": {
                        "code": 1008, "error_name": "x", "message": command["error"]}})
                if "end_call" in command:
                    self.event_id += 1
                    await self.socket.send({"type": "agent_tool_response", "agent_tool_response": {
                        "tool_name": "end_call", "tool_call_id": self.next("call"), "tool_type": "system",
                        "is_error": False, "is_blocked": False, "is_called": True, "status": "success",
                        "event_id": self.event_id}})
                    await self.socket.close(1000, "end_call")
                if "close" in command:
                    await self.socket.close(int(command["close"]), command.get("reason", "test"))
                if "delete_agents" in command:  # as if deleted in the dashboard
                    self.agents.clear()
                if "detach_tools" in command:  # as if the tools were removed in the dashboard
                    for agent in self.agents.values():
                        agent.get("conversation_config", {}).get("agent", {}).get("prompt", {}).pop("tool_ids", None)
                if "drop" in command:
                    self.socket.drop()
                if "refuse_key" in command:
                    self.refuse_key = bool(command["refuse_key"])
                if "refuse_upload" in command:
                    self.refuse_upload = int(command["refuse_upload"])
                if "http_delay" in command:
                    self.http_delay = float(command["http_delay"])
                if "reset" in command:
                    self.reset()
                if "log" in command:
                    reply = self.log()
            except Exception as error:
                reply = {"error": repr(error)}
            writer.write(json.dumps(reply).encode() + b"\n")
            await writer.drain()

    def log(self):
        return {"agents": list(self.agents.values()), "tools": self.tools,
                "conversations": list(self.conversations.values()),
                "signed_urls": self.signed_urls,
                "key_seen_in_url": any(key in target for key in self.keys for target in self.targets)}


def merge(into, update):
    for key, value in update.items():
        if isinstance(value, dict) and isinstance(into.get(key), dict):
            merge(into[key], value)
        else:
            into[key] = value


def not_found(what):
    return {"detail": {"status": f"{what}_not_found", "message": f"{what} not found"}}


async def main(port):
    server = Server(port)
    await asyncio.start_server(server.control, "127.0.0.1", port + 1000, limit=1 << 20)
    await asyncio.start_server(server.connection, "127.0.0.1", port, limit=1 << 20)
    print(f"fake ElevenLabs on {port}, controls on {port + 1000}", flush=True)
    await asyncio.Future()


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]) if len(sys.argv) > 1 else 18780))
