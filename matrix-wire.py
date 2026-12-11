"""Exercise the one-call Go process on a loopback homeserver; no real credentials."""
import base64
import json
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from queue import Queue
from threading import Thread
from urllib.parse import parse_qs, unquote, urlsplit


class Homeserver(BaseHTTPRequestHandler):
    def respond(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.received.put((self.command, urlsplit(self.path), self.headers, body))
        status, content, length = self.server.reply
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(length))
        self.end_headers()
        self.wfile.write(content)

    do_GET = do_POST = do_PUT = respond

    def log_message(self, *_):
        pass


program = str(Path(sys.argv[1]).resolve())
server = HTTPServer(("127.0.0.1", 0), Homeserver)
server.received = Queue()
Thread(target=server.serve_forever, daemon=True).start()
homeserver = f"http://127.0.0.1:{server.server_port}"
user, device, token = "@wire:localhost", "WIRE", "test-access-token"
password = "test-login-password"
session = dict(homeserver=homeserver, user_id=user, device_id=device, access_token=token)
room, event = "!wire:localhost", "$event/with-slash"
client_path = "/_matrix/client/v3/"


def process(args, data):
    return subprocess.run([program, *args], input=data, capture_output=True, timeout=15, check=False, env={})


def call(verb, request, response, *, status=200, short_by=0):
    data = response if isinstance(response, bytes) else json.dumps(response).encode()
    server.reply = (status, data, len(data) + short_by)
    result = process([verb], json.dumps(request).encode())
    assert result.returncode == 0, f"{verb}: no wire answer"
    assert all(s.encode() not in result.stderr for s in (token, password)), f"{verb}: secret in stderr"
    assert password.encode() not in result.stdout, f"{verb}: password in answer"
    if verb != "login" or status != 200:
        assert token.encode() not in result.stdout, f"{verb}: token in answer"
    answer = json.loads(result.stdout)
    method, path, headers, body = server.received.get_nowait()
    auth = None if verb == "login" else "Bearer " + token
    assert headers.get("Authorization") == auth, f"{verb}: wrong Matrix account"
    assert token not in path.geturl() and password not in path.geturl()
    return answer, method, path, headers, body


def answered(verb, request, response, expected, method, path):
    answer, got_method, url, headers, body = call(verb, request, response)
    assert answer == {"answered": expected}, f"{verb}: wrong answer"
    assert got_method == method and unquote(url.path) == path, f"{verb}: wrong endpoint"
    return url, headers, body


credentials = dict(user_id=user, device_id=device, access_token=token)
login = dict(homeserver=homeserver, user=user, password=password, device_id=device,
             initial_device_display_name="Wire test")
_, _, body = answered("login", login, {**credentials, "refresh_token": "not returned"},
                      credentials, "POST", client_path + "login")
assert json.loads(body) == {"type": "m.login.password", "identifier": {"type": "m.id.user", "user": user},
                            "password": password, "device_id": device, "initial_device_display_name": "Wire test"}
for identity in ({"user_id": user}, {"user_id": user, "device_id": device}):
    answered("whoami", {"session": {"homeserver": homeserver, "access_token": token}},
             identity, identity, "GET", client_path + "account/whoami")

create = {"preset": "trusted_private_chat", "is_direct": True, "invite": ["@person:localhost"],
          "creation_content": {"example.extension": True}}
_, _, body = answered("create-room", dict(session=session, request=create), {"room_id": room},
                      {"room_id": room}, "POST", client_path + "createRoom")
assert json.loads(body) == create

room_call = dict(session=session, room_id=room)
room_path = client_path + "rooms/" + room
raw_event = {"type": "example.unparsed", "state_key": "", "content": {"large": 9007199254740993},
             "unsigned": {"unknown": {"nested": ["unchanged", None]}}}
# Keep duplicate state keys as distinct array elements for the Rust survey.
states = [raw_event, {**raw_event, "event_id": event}]
answered("state", room_call, states, states, "GET", room_path + "/state")

content = {"msgtype": "m.text", "body": "wire", "m.mentions": {},
           "m.relates_to": {"rel_type": "m.thread", "event_id": "$root", "is_falling_back": True,
                            "m.in_reply_to": {"event_id": "$prior"}}}
transactions = []
for _ in range(2):
    answer, method, url, _, body = call("send", {**room_call, "event_type": "m.room.message",
                                                  "content": content}, {"event_id": event})
    prefix, txn = unquote(url.path).rsplit("/", 1)
    assert method == "PUT" and prefix == room_path + "/send/m.room.message" and txn
    assert json.loads(body) == content and answer == {"answered": {"event_id": event}}
    transactions.append(txn)
assert transactions[0] != transactions[1], "two processes reused a transaction"

png = b"\x89PNG\r\n\x1a\n\x00\xff\x16"
mxc = {"content_uri": "mxc://localhost/picture"}
_, headers, body = answered("upload", dict(session=session, media_type="image/png",
                                          bytes=base64.b64encode(png).decode()),
                            mxc, mxc, "POST", "/_matrix/media/v3/upload")
assert headers.get_content_type() == "image/png" and body == png

filters = {"room": {"rooms": [room], "timeline": {"types": ["m.room.message"]}}}
sync = {"next_batch": "next", "rooms": {"join": {room: {"timeline": {"events": [raw_event]}}}}}
for since in ({}, {"since": "batch+previous"}):
    url, _, _ = answered("sync", dict(session=session, filter=filters, timeout_ms=4567, **since),
                         sync, sync, "GET", client_path + "sync")
    query = parse_qs(url.query)
    assert json.loads(query.pop("filter")[0]) == filters
    assert query == {"timeout": ["4567"], **{k: [v] for k, v in since.items()}}
url, _, _ = answered("event", {**room_call, "event_id": event}, raw_event, raw_event,
                     "GET", room_path + "/event/" + event)
assert "%2f" in url.path.lower(), "an event ID became multiple path segments"

for status, response, code in [(403, {"errcode": "M_FORBIDDEN", "error": token + password}, "M_FORBIDDEN"),
                               (503, b"not json", "")]:
    answer, *_ = call("whoami", {"session": session}, response, status=status)
    assert answer == {"failed": {"refused": {"status": status, "errcode": code}}}
for verb, req, response in [("whoami", {"session": session}, b"broken"),
                            ("whoami", {"session": session}, {}),
                            ("state", room_call, {"not": "an array"})]:
    answer, *_ = call(verb, req, response)
    assert answer["failed"]["unintelligible"], f"{verb}: expected unintelligible"
answer, *_ = call("whoami", {"session": session}, b"{", short_by=10)
assert answer["failed"]["unreached"], "could not read the whole HTTP response"
for args, data in [(["unknown"], b"{}"), (["whoami", "extra"], b"{}"),
                   (["whoami"], b"{} {}"), (["whoami"], b"[]")]:
    result = process(args, data)
    assert result.returncode != 0 and not result.stdout and result.stderr
assert server.received.empty(), "an invalid invocation reached the homeserver"
server.shutdown()
server.server_close()
print("MATRIX_WIRE_OK eight verbs, raw JSON and PNG, fresh transaction IDs, and all three failure kinds")
