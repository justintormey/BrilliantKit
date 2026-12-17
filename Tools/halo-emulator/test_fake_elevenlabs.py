"""Proves fake_elevenlabs.py behaves like the parts of ElevenLabs' Agents API we use."""
import base64
import contextlib
import json
import socket
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest
from websockets.exceptions import ConnectionClosed, InvalidStatus
from websockets.sync.client import connect

KEY = "test-key-123"


def free_port():
    while True:
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        if port + 1000 < 65536:
            with socket.socket() as s:
                try:
                    s.bind(("127.0.0.1", port + 1000))
                    return port
                except OSError:
                    pass


@pytest.fixture(scope="module")
def fake():
    port = free_port()
    process = subprocess.Popen([sys.executable, str(Path(__file__).with_name("fake_elevenlabs.py")), str(port)],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    assert "fake ElevenLabs" in process.stdout.readline()
    control = socket.create_connection(("127.0.0.1", port + 1000))
    lines = control.makefile("r")

    class Fake:
        base = f"http://127.0.0.1:{port}"

        def tell(self, **command):
            control.sendall(json.dumps(command).encode() + b"\n")
            return json.loads(lines.readline())

        def api(self, method, path, body=None, key=KEY, headers=None, raw=None):
            data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
            request = urllib.request.Request(self.base + path, data=data, method=method, headers=headers or {})
            if key is not None:
                request.add_header("xi-api-key", key)
            if body is not None:
                request.add_header("Content-Type", "application/json")
            try:
                with urllib.request.urlopen(request, timeout=5) as response:
                    return response.status, json.loads(response.read())
            except urllib.error.HTTPError as error:
                return error.code, json.loads(error.read())

    fake = Fake()
    yield fake
    control.close()
    process.terminate()
    process.wait(5)


@pytest.fixture
def el(fake):
    fake.tell(reset=True)
    with contextlib.ExitStack() as stack:
        fake.stack = stack  # open sockets close when the test ends
        yield fake


def agent(el, name="Halo"):
    status, reply = el.api("POST", "/v1/convai/agents/create", {
        "name": name, "conversation_config": {"agent": {"first_message": "hi"}}, "platform_settings": {}})
    assert status == 200
    return reply["agent_id"]


def start(el, override=None):
    agent_id = agent(el)
    _, signed = el.api("GET", f"/v1/convai/conversation/get-signed-url?agent_id={agent_id}")
    ws = el.stack.enter_context(connect(signed["signed_url"], max_size=None))
    ws.send(json.dumps({"type": "conversation_initiation_client_data", "conversation_config_override": override or {}}))
    meta = json.loads(ws.recv(timeout=5))
    assert meta["type"] == "conversation_initiation_metadata"
    return ws, meta["conversation_initiation_metadata_event"]["conversation_id"]


def receive(ws, kind, timeout=5):
    """Messages up to and including the first of this type (pings skipped)."""
    seen = []
    while True:
        message = json.loads(ws.recv(timeout=timeout))
        if message["type"] != "ping":
            seen.append(message)
        if message["type"] == kind:
            return seen


def conversation(el):
    return el.tell(log=True)["conversations"][-1]


def test_agents_create_get_list_search(el):
    first, second = agent(el, "Halo Glasses"), agent(el, "Other")
    assert first != second and first.startswith("agent_")
    status, stored = el.api("GET", f"/v1/convai/agents/{first}")
    assert status == 200 and stored["name"] == "Halo Glasses" and stored["agent_id"] == first
    assert stored["conversation_config"]["agent"]["first_message"] == "hi"
    assert el.api("GET", "/v1/convai/agents/agent_999")[0] == 404
    _, listed = el.api("GET", "/v1/convai/agents?page_size=10")
    assert {a["agent_id"] for a in listed["agents"]} == {first, second} and listed["has_more"] is False
    _, found = el.api("GET", "/v1/convai/agents?search=halo&page_size=10")
    assert [a["name"] for a in found["agents"]] == ["Halo Glasses"]
    _, one = el.api("GET", "/v1/convai/agents?page_size=1")
    assert len(one["agents"]) == 1 and one["has_more"] is True


def test_tools_create_and_list(el):
    config = {"type": "client", "name": "look", "description": "Take a photo",
              "parameters": {"type": "object", "properties": {}}, "expects_response": True}
    status, tool = el.api("POST", "/v1/convai/tools", {"tool_config": config})
    assert status == 200 and tool["id"].startswith("tool_") and tool["tool_config"] == config
    _, listed = el.api("GET", "/v1/convai/tools")
    assert listed["tools"] == [tool]


def test_signed_url_and_bad_signature(el):
    agent_id = agent(el)
    status, signed = el.api("GET", f"/v1/convai/conversation/get-signed-url?agent_id={agent_id}")
    assert status == 200
    assert signed["signed_url"].startswith(f"ws://127.0.0.1:{el.base.rsplit(':', 1)[1]}/v1/convai/conversation?agent_id={agent_id}&conversation_signature=")
    assert el.api("GET", "/v1/convai/conversation/get-signed-url?agent_id=agent_999")[0] == 404
    url = signed["signed_url"].split("&")[0]
    for bad in (url, url + "&conversation_signature=nope"):
        with pytest.raises(InvalidStatus) as error:
            connect(bad)
        assert error.value.response.status_code == 403
    assert el.tell(log=True)["signed_urls"] == 1


def test_handshake_records_override(el):
    ws, conversation_id = start(el, {"agent": {"prompt": {"prompt": "be brief"}}})
    assert conversation_id.startswith("conv_")
    ws.close()
    record = conversation(el)
    assert record["conversation_id"] == conversation_id
    assert record["override"] == {"agent": {"prompt": {"prompt": "be brief"}}}


def test_audio_up_counts_bytes_and_energy(el):
    ws, _ = start(el)
    samples = [1000, -1000, 3] * 160
    chunk = struct.pack(f"<{len(samples)}h", *samples)
    for _ in range(3):
        ws.send(json.dumps({"user_audio_chunk": base64.b64encode(chunk).decode()}))
    ws.send(json.dumps({"type": "user_activity"}))
    time.sleep(0.2)
    record = conversation(el)
    assert record["audio_bytes"] == 3 * len(chunk)
    assert record["audio_energy"] == 3 * sum(x * x for x in samples)
    assert record["user_activity"] == 1
    ws.close()


def test_say_sends_response_and_paced_audio(el):
    ws, _ = start(el)
    began = time.monotonic()
    reply = el.tell(say="one two three")
    messages = [json.loads(ws.recv(timeout=5))]
    assert messages[0] == {"type": "agent_response", "agent_response_event": {
        "agent_response": "one two three", "event_id": reply["event_id"]}}
    audio = b""
    while len(audio) < 3 * (16000 // 3) * 2:
        message = json.loads(ws.recv(timeout=5))
        if message["type"] == "audio":
            assert message["audio_event"]["event_id"] == reply["event_id"]
            assert message["audio_event"]["is_final"] is False
            audio += base64.b64decode(message["audio_event"]["audio_base_64"])
    assert len(audio) == 3 * (16000 // 3) * 2  # a third of a second a word at 16 kHz
    assert time.monotonic() - began > 0.8  # paced, about one second of sound
    burst = el.tell(say="again", burst=True)
    assert burst["event_id"] > reply["event_id"]
    got = receive(ws, "agent_response")
    chunks = [json.loads(ws.recv(timeout=1)) for _ in range(4)]
    assert [c["type"] for c in chunks] == ["audio"] * 4  # 5333 samples: 3 x 1600 + 533
    assert sum(len(base64.b64decode(c["audio_event"]["audio_base_64"])) for c in chunks) == (16000 // 3) * 2
    assert got[-1]["agent_response_event"]["agent_response"] == "again"
    ws.close()


def test_heard_interrupt_and_correct(el):
    ws, _ = start(el)
    el.tell(heard="hello there")
    assert receive(ws, "user_transcript")[-1]["user_transcription_event"]["user_transcript"] == "hello there"
    said = el.tell(say=" ".join(["word"] * 30))  # ten seconds of paced audio
    receive(ws, "audio")
    el.tell(interrupt=True)
    got = receive(ws, "interruption")
    assert got[-1]["interruption_event"]["event_id"] > said["event_id"]  # the new turn's id
    time.sleep(0.4)
    with pytest.raises(TimeoutError):
        while True:  # nothing but pings after the interruption
            assert json.loads(ws.recv(timeout=0.3))["type"] == "ping"
    el.tell(correct="word word")
    correction = receive(ws, "agent_response_correction")[-1]["agent_response_correction_event"]
    assert correction["corrected_agent_response"] == "word word"
    assert correction["original_agent_response"].startswith("word word word")
    assert correction["event_id"] == said["event_id"]  # the corrected reply's id, as live
    ws.close()


def test_tool_call_and_result(el):
    ws, _ = start(el)
    reply = el.tell(tool="look", parameters={"why": "see"})
    call = receive(ws, "client_tool_call")[-1]["client_tool_call"]
    assert call["tool_name"] == "look" and call["parameters"] == {"why": "see"}
    assert call["tool_call_id"] == reply["tool_call_id"] and call["expects_response"] is True
    ws.send(json.dumps({"type": "client_tool_result", "tool_call_id": call["tool_call_id"],
                        "result": "a desk", "is_error": False}))
    ws.send(json.dumps({"type": "contextual_update", "text": "battery 40%"}))
    ws.send(json.dumps({"type": "user_message", "text": "what is that"}))
    time.sleep(0.2)
    record = conversation(el)
    assert record["tool_results"] == [{"tool_call_id": call["tool_call_id"], "result": "a desk", "is_error": False}]
    assert record["contextual_updates"] == ["battery 40%"]
    assert record["user_messages"] == ["what is that"]
    ws.close()


def test_file_upload_and_multimodal(el):
    ws, conversation_id = start(el)
    photo = b"\xff\xd8" + bytes(500) + b"\xff\xd9"
    boundary = "xyzBOUNDARY"
    body = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"p.jpg\"\r\n"
            f"Content-Type: image/jpeg\r\n\r\n").encode() + photo + f"\r\n--{boundary}--\r\n".encode()
    headers = {"Content-Type": f"multipart/form-data; boundary={boundary}"}
    assert el.api("POST", f"/v1/convai/conversations/{conversation_id}/files", key=None, raw=body,
                  headers=headers)[0] == 401
    status, reply = el.api("POST", f"/v1/convai/conversations/{conversation_id}/files", raw=body, headers=headers)
    assert status == 200 and reply["file_id"].startswith("file_")
    message = {"type": "multimodal_message", "text": {"type": "user_message", "text": "what is this"},
               "files": [{"type": "file_input", "file_id": reply["file_id"]}]}
    ws.send(json.dumps(message))
    time.sleep(0.2)
    record = conversation(el)
    assert record["files"] == [{"file_id": reply["file_id"], "size": len(photo), "content_type": "image/jpeg"}]
    assert record["multimodal_messages"] == [message]
    assert record["order"] == ["multimodal_message"]
    assert el.api("POST", "/v1/convai/conversations/conv_999/files", raw=body,
                  headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})[0] == 404
    ws.close()


def test_refused_upload_and_http_delay(el):
    ws, conversation_id = start(el)
    boundary = "b"
    body = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"p.jpg\"\r\n"
            f"Content-Type: image/jpeg\r\n\r\n").encode() + b"\xff\xd8\xff\xd9" + f"\r\n--{boundary}--\r\n".encode()
    headers = {"Content-Type": f"multipart/form-data; boundary={boundary}"}
    el.tell(refuse_upload=413)
    assert el.api("POST", f"/v1/convai/conversations/{conversation_id}/files", raw=body, headers=headers)[0] == 413
    el.tell(refuse_upload=0)
    assert el.api("POST", f"/v1/convai/conversations/{conversation_id}/files", raw=body, headers=headers)[0] == 200
    assert conversation(el)["files"][0]["size"] == 4
    el.tell(http_delay=0.5)
    began = time.monotonic()
    assert el.api("GET", "/v1/convai/tools")[0] == 200
    assert time.monotonic() - began >= 0.5
    el.tell(http_delay=0)
    ws.close()


def test_ping_pong(el):
    ws, _ = start(el)
    ping = json.loads(ws.recv(timeout=3))
    assert ping["type"] == "ping" and ping["ping_event"] == {"event_id": 1, "ping_ms": 50}
    ws.send(json.dumps({"type": "pong", "event_id": 1}))
    time.sleep(0.2)
    record = conversation(el)
    assert record["pings"] == 1 and record["pongs"] == 1
    ws.close()


def test_end_call_closes_1000(el):
    ws, _ = start(el)
    el.tell(end_call=True)
    seen = []
    with pytest.raises(ConnectionClosed) as error:
        while True:
            seen.append(json.loads(ws.recv(timeout=5)))
    assert error.value.rcvd.code == 1000
    tool = [m["agent_tool_response"] for m in seen if m["type"] == "agent_tool_response"]
    assert tool and tool[0]["tool_name"] == "end_call" and tool[0]["tool_type"] == "system"
    time.sleep(0.1)
    assert conversation(el)["closed_by_client"] is False


def test_close_code_and_error_event(el):
    ws, _ = start(el)
    el.tell(error="quota")
    event = receive(ws, "client_error")[-1]
    assert event["error_event"] == {"code": 1008, "error_name": "x", "message": "quota"}
    el.tell(close=4300)
    with pytest.raises(ConnectionClosed) as error:
        while True:
            ws.recv(timeout=5)
    assert error.value.rcvd.code == 4300


def test_drop_has_no_close_frame(el):
    ws, _ = start(el)
    el.tell(drop=True)
    with pytest.raises(ConnectionClosed) as error:
        while True:
            ws.recv(timeout=5)
    assert error.value.rcvd is None  # no close frame from the server
    assert conversation(el)["closed_by_client"] is False


def test_client_close_recorded(el):
    ws, _ = start(el)
    ws.close()
    time.sleep(0.2)
    assert conversation(el)["closed_by_client"] is True


def test_bad_and_refused_key(el):
    unauthorized = {"detail": {"status": "invalid_api_key", "message": "Invalid API key"}}
    assert el.api("GET", "/v1/convai/tools", key="bad") == (401, unauthorized)
    assert el.api("GET", "/v1/convai/tools", key=None) == (401, unauthorized)
    assert el.api("GET", "/v1/convai/tools")[0] == 200
    el.tell(refuse_key=True)
    assert el.api("GET", "/v1/convai/tools") == (401, unauthorized)
    el.tell(refuse_key=False)
    assert el.api("GET", "/v1/convai/tools")[0] == 200


def test_key_never_in_url_flag(el):
    ws, _ = start(el)
    ws.close()
    assert el.tell(log=True)["key_seen_in_url"] is False
    el.api("GET", f"/v1/convai/agents?search={KEY}")
    assert el.tell(log=True)["key_seen_in_url"] is True
    el.tell(reset=True)
    assert el.tell(log=True)["key_seen_in_url"] is False


def test_patch_merges_into_the_agent(el):
    agent_id = el.api("POST", "/v1/convai/agents/create", {"name": "Halo", "conversation_config": {
        "agent": {"first_message": "hi", "prompt": {"prompt": "be brief", "llm": "m"}}}})[1]["agent_id"]
    status, patched = el.api("PATCH", f"/v1/convai/agents/{agent_id}",
                             {"conversation_config": {"agent": {"prompt": {"tool_ids": ["tool_1"]}}}})
    assert status == 200
    prompt = el.api("GET", f"/v1/convai/agents/{agent_id}")[1]["conversation_config"]["agent"]["prompt"]
    assert prompt == {"prompt": "be brief", "llm": "m", "tool_ids": ["tool_1"]}
    assert el.api("PATCH", "/v1/convai/agents/agent_999", {})[0] == 404


def test_unattached_tool_ids_close_1008(el):
    ws, _ = start(el, {"agent": {"prompt": {"tool_ids": ["tool_9"]}}})
    with pytest.raises(ConnectionClosed) as closed:
        while True:
            ws.recv(timeout=5)
    assert closed.value.rcvd.code == 1008
    assert closed.value.rcvd.reason == "Tool IDs not attached to this agent: ['tool_9']"


def test_attached_tool_ids_are_allowed(el):
    agent_id = agent(el)
    el.api("PATCH", f"/v1/convai/agents/{agent_id}", {"conversation_config": {"agent": {"prompt": {"tool_ids": ["tool_9"]}}}})
    _, signed = el.api("GET", f"/v1/convai/conversation/get-signed-url?agent_id={agent_id}")
    ws = el.stack.enter_context(connect(signed["signed_url"], max_size=None))
    ws.send(json.dumps({"type": "conversation_initiation_client_data",
                        "conversation_config_override": {"agent": {"prompt": {"tool_ids": ["tool_9"]}}}}))
    assert json.loads(ws.recv(timeout=5))["type"] == "conversation_initiation_metadata"
    el.tell(say="ok")
    assert receive(ws, "agent_response")[-1]["type"] == "agent_response"


def test_close_with_a_reason(el):
    ws, _ = start(el)
    el.tell(close=1008, reason="nope")
    with pytest.raises(ConnectionClosed) as closed:
        while True:
            ws.recv(timeout=5)
    assert (closed.value.rcvd.code, closed.value.rcvd.reason) == (1008, "nope")


def test_delete_agents_and_detach_tools(el):
    agent_id = agent(el)
    el.api("PATCH", f"/v1/convai/agents/{agent_id}", {"conversation_config": {"agent": {"prompt": {"tool_ids": ["t"]}}}})
    el.tell(detach_tools=True)
    assert "tool_ids" not in el.api("GET", f"/v1/convai/agents/{agent_id}")[1]["conversation_config"]["agent"]["prompt"]
    el.tell(delete_agents=True)
    assert el.api("GET", f"/v1/convai/agents/{agent_id}")[0] == 404


def test_turn_ids_follow_elevenlabs(el):
    ws, _ = start(el)
    el.tell(heard="what is this")
    heard_id = receive(ws, "user_transcript")[-1]["user_transcription_event"]["event_id"]
    call = el.tell(tool="look")
    tool_id = receive(ws, "client_tool_call")[-1]["client_tool_call"]["event_id"]
    assert tool_id == heard_id
    ws.send(json.dumps({"type": "multimodal_message", "text": {"type": "user_message", "text": "photo"}, "files": []}))
    interrupt_id = receive(ws, "interruption")[-1]["interruption_event"]["event_id"]
    assert interrupt_id > tool_id
    reply = el.tell(say="a banana", burst=True)
    assert reply["event_id"] == interrupt_id  # the answer shares the interruption's id
    el.tell(say="more", burst=True)
    assert el.tell(say="again", burst=True)["event_id"] > interrupt_id
