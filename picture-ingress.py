#!/usr/bin/env python3
"""Drive the packaged pair and real Matrix client against a loopback homeserver."""
import base64
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
from pathlib import Path
import shlex
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, unquote, urlsplit
import zlib

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "intake_boundary", Path(__file__).with_name("intake-boundary.py")
)
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

TOKEN = "synthetic-picture-token"
DIRECTION = "Direction System"
INBOX = f"Inbox.{{ {{ {DIRECTION} }} 20 }}"
OTHER_INBOX = "Inbox.{ { Code Communication } 20 }"
INITIAL, NEXT = "before-pictures", "after-pictures"


def png():
    def chunk(tag, content):
        return (struct.pack(">I", len(content)) + tag + content
                + struct.pack(">I", zlib.crc32(tag + content)))
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\0\x34\x78\xba")) + chunk(b"IEND", b""))


def visible_attachment(data, openssl):
    key, iv = bytes(range(32)), bytes(range(16))
    cipher = subprocess.run([openssl, "enc", "-aes-256-ctr", "-K", key.hex(), "-iv", iv.hex()],
                            input=data, capture_output=True, check=True).stdout
    b64 = lambda value: base64.b64encode(value).decode().rstrip("=")
    descriptor = {
        "v": "v2", "url": "mxc://fixture.invalid/encrypted",
        "key": {"kty": "oct", "alg": "A256CTR", "key_ops": ["encrypt", "decrypt"], "ext": True,
                "k": base64.urlsafe_b64encode(key).decode().rstrip("=")},
        "iv": b64(iv), "hashes": {"sha256": b64(hashlib.sha256(cipher).digest())},
    }
    return descriptor, cipher


def message(event, content, sender=base.LIVING, room=base.ROOM):
    return {"type": "m.room.message", "event_id": "$" + event, "room_id": room,
            "sender": sender, "content": content, "origin_server_ts": 1}


def image(name, media):
    return {"msgtype": "m.image", "body": name, "url": "mxc://fixture.invalid/" + media}


class Matrix:
    def __init__(self, picture, openssl):
        attachment, ciphertext = visible_attachment(picture, openssl)
        bad = dict(attachment, url="mxc://fixture.invalid/corrupt")
        sealed = {"msgtype": "m.image", "body": "sealed.png", "file": attachment}
        self.media = {
            "good": picture, "encrypted": ciphertext, "corrupt": ciphertext[:-1] + bytes([ciphertext[-1] ^ 1]),
            "big": picture + b"over the cap",
        }
        self.events = [
            message("plain", dict(image("A caption", "good"), filename="../original.png")),
            message("big_image", image("large.png", "big")),
            message("missing", image("missing.png", "missing")),
            message("different_sender", image("wrong-sender.png", "unused")),
            message("different_event", image("wrong-event.png", "unused")),
            message("different_room", image("wrong-room.png", "unused")),
            message("sealed", sealed),
            message("corrupt", {"msgtype": "m.image", "body": "corrupt.png", "file": bad}),
            message("edit", dict(image("* clear.png", "unused"), **{
                "m.relates_to": {"rel_type": "m.replace", "event_id": "$plain"},
                "m.new_content": image("clear.png", "good"),
            })),
            message("outsider", image("outsider.png", "unused"), sender="@outsider:invalid"),
            message("last", {"msgtype": "m.text", "body": "Text after all picture outcomes."}),
        ]
        self.readback = {item["event_id"]: item for item in self.events}
        self.readback["$different_sender"] = dict(
            self.readback["$different_sender"], sender="@outsider:invalid")
        self.readback["$different_event"] = dict(self.readback["$different_event"], event_id="$other")
        self.readback["$different_room"] = dict(self.readback["$different_room"], room_id="!other:invalid")
        self.checkpoints, self.reads, self.downloads, self.errors = [], [], [], []
        self.deliver = threading.Event()

    @contextmanager
    def serve(self):
        model = self

        class Endpoint(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def reply(self, body, status=200):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def dispatch(self):
                self.close_connection = True
                parsed = urlsplit(self.path)
                path = unquote(parsed.path).removeprefix("/_matrix/client/")
                try:
                    assert self.headers.get("Authorization") == "Bearer " + TOKEN
                    if self.command == "POST":
                        self.rfile.read(int(self.headers.get("Content-Length", "0")))
                    if path == "v3/account/whoami":
                        self.reply({"user_id": base.BOT, "device_id": "fixture"})
                    elif path == "v3/createRoom":
                        self.reply({"room_id": base.ROOM})
                    elif path == f"v3/rooms/{base.ROOM}/state":
                        self.reply([base.member(base.BOT), base.member(base.LIVING),
                                    {"type": "m.room.join_rules", "state_key": "",
                                     "content": {"join_rule": "invite"}},
                                    {"type": "m.room.history_visibility", "state_key": "",
                                     "content": {"history_visibility": "joined"}}])
                    elif path.startswith(f"v3/rooms/{base.ROOM}/send/m.room.message/"):
                        self.reply({"event_id": "$post"})
                    elif path == "v3/sync":
                        since = parse_qs(parsed.query).get("since", [None])[0]
                        model.checkpoints.append(since)
                        events = model.events if since == INITIAL and model.deliver.is_set() else []
                        time.sleep(.04)
                        self.reply({"next_batch": NEXT if events else since or INITIAL,
                                    "rooms": {"join": {base.ROOM: {"timeline": {"events": events}}}}})
                    elif path.startswith(f"v3/rooms/{base.ROOM}/event/"):
                        event = path.split("/")[-1]
                        model.reads.append(event)
                        self.reply(model.readback[event])
                    elif path.startswith("v1/media/download/fixture.invalid/"):
                        media = path.split("/")[-1]
                        model.downloads.append(media)
                        if media == "missing":
                            self.reply({"errcode": "M_NOT_FOUND"}, 404)
                        else:
                            data = model.media[media]
                            self.send_response(200)
                            self.send_header("Content-Type", "application/octet-stream")
                            if media == "big":
                                # The receiver cannot rely on Content-Length.
                                self.send_header("Transfer-Encoding", "chunked")
                                self.end_headers()
                                self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n0\r\n\r\n")
                            else:
                                self.send_header("Content-Length", str(len(data)))
                                self.end_headers()
                                self.wfile.write(data)
                    else:
                        raise AssertionError(f"unexpected request: {path}")
                except (BrokenPipeError, ConnectionResetError):
                    pass  # The bounded reader may close without draining.
                except Exception as error:
                    model.errors.append(repr(error))
                    self.reply({"errcode": "M_UNKNOWN"}, 500)

            do_GET = do_POST = do_PUT = dispatch

        with ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
            server.daemon_threads = True
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                yield f"http://127.0.0.1:{server.server_port}"
            finally:
                server.shutdown()
                worker.join()


def write_secret(root, server):
    (root / "secret").write_text(
        f"#!{base.BASH}\nif [[ ${{!#}} == homeserver ]]; then "
        f"printf '%s\\n' {shlex.quote(server)}; else printf '%s\\n' {TOKEN}; fi\n")


def proof(candidate, root, picture, openssl, predecessor=None):
    fixture = base.Fixture(root)
    matrix = Matrix(picture, openssl)
    directory = root / "media files"
    setting = f"{{ «{directory}» {len(picture)} }}"
    with matrix.serve() as server:
        write_secret(root, server)

        with fixture.serve(predecessor or candidate, "seed"):
            fixture.settings(shared_limit=predecessor is None)
            assert fixture.meta(f"Configure.MatrixClient.{candidate / 'bin' / 'communication-matrix'}").startswith("Configured.")
            posted = fixture.query(
                "communication", f"CommunicateReferenced.{{ {{ {DIRECTION} }} fixture «private synthetic room» }}")
            assert posted.startswith("CommunicatedReferenced."), (posted, matrix.errors)
            base.await_value(lambda: INITIAL in matrix.checkpoints, "old checkpoint")
            assert fixture.meta("HoldIntake").startswith("IntakeHeld.")
            fixture.wait_status(base.drained, "seed settled")
            before = fixture.query("communication", INBOX)

        predecessor_seal = (fixture.state / "communication.matrix").read_bytes()
        with fixture.serve(candidate, "images", held=True):
            assert fixture.query("communication", INBOX) == before
            assert fixture.meta("ReadMedia") == "MediaRead.Unset"
            assert fixture.meta("ConfigureMedia.{ relative 900 }").startswith("MediaRefused.")
            assert fixture.meta(f"ConfigureMedia.{{ «{directory}» 0 }}").startswith("MediaRefused.")
            assert fixture.meta("ConfigureMedia." + setting) == "MediaConfigured." + setting
            assert fixture.meta("ReadMedia") == "MediaRead.MediaStorage." + setting
            assert not directory.exists()
            matrix.deliver.set()
            assert fixture.meta("ResumeIntake").startswith("IntakeResumed.")
            base.await_value(lambda: NEXT in matrix.checkpoints, "pictures and following text", timeout=25)
            assert fixture.meta("HoldIntake").startswith("IntakeHeld.")
            fixture.wait_status(base.drained, "picture batch settled")
            assert matrix.errors == [], matrix.errors

            def saved(event):
                path = directory / (hashlib.sha256(event.encode()).hexdigest() + ".png")
                assert path.read_bytes() == picture
                assert stat.S_IMODE(path.stat().st_mode) == 0o600
                return path

            expected_flow = [
                f"A caption\n../original.png\nPicture: {saved('$plain')}",
                "large.png\nPicture unavailable: the attachment exceeds the configured size limit",
                "missing.png\nPicture unavailable: the attachment could not be downloaded",
                *[name + "\nPicture unavailable: the exact Matrix image event could not be read"
                  for name in ("wrong-sender.png", "wrong-event.png", "wrong-room.png")],
                f"sealed.png\nPicture: {saved('$sealed')}",
                "corrupt.png\nPicture unavailable: the attachment could not be decrypted or verified",
                f"clear.png\nPicture: {saved('$edit')}",
                "Text after all picture outcomes.",
            ]
            calls = fixture.log("flow-calls")
            assert len(calls) == len(expected_flow), calls
            for call, body in zip(calls, expected_flow, strict=True):
                assert call[2][0].startswith(f"Send.{{ {{ {DIRECTION} }} Living.{{ ")
                assert call[2][0].endswith(f" «{body}» }} }}"), call
            inbox = fixture.query("communication", INBOX)
            # An edit replaces its Inbox row; the earlier path was sent to Flow
            # and the exact replacement path is now in the Inbox.
            for body in expected_flow[1:]:
                assert " ".join(body.split()) in inbox, (body, inbox)
            assert "outsider.png" not in inbox and "A caption" not in inbox
            assert fixture.query("communication", OTHER_INBOX) == "InboxListed.[]"
            assert matrix.reads == ["$plain", "$plain", "$big_image", "$missing", "$different_sender",
                                    "$different_event", "$different_room", "$sealed", "$corrupt", "$edit"]
            assert matrix.downloads == ["good", "big", "missing", "encrypted", "corrupt", "good"]
            assert stat.S_IMODE(directory.stat().st_mode) == 0o700
            assert sorted(directory.iterdir()) == sorted(saved(event) for event in ("$plain", "$sealed", "$edit"))
            assert TOKEN not in "\n".join((root / name).read_text() for name in ("seed.log", "images.log"))

        if predecessor is not None:
            # Configuration v4 is an upgrade, not a backward reader. The
            # predecessor's closed image is the only pre-effect fallback.
            old_seal = base.Fixture(root / "old-seal")
            (old_seal.state / "communication.matrix").write_bytes(predecessor_seal)
            with old_seal.serve(predecessor, "seal", held=True):
                assert old_seal.query("communication", INBOX) == before
                assert base.drained(old_seal.meta("ReadIntake"))
        with fixture.serve(candidate, "readback", held=True):
            assert fixture.meta("ReadMedia") == "MediaRead.MediaStorage." + setting
            assert fixture.query("communication", INBOX) == inbox
            assert fixture.log("flow-calls") == calls
    print("PICTURE_INGRESS_OK exact event and sender; authenticated bytes; bounded failures; edit; Inbox and Flow; persisted setting")


if __name__ == "__main__":
    candidate, predecessor = (Path(part).resolve() for part in sys.argv[1:3])
    base.BASH, base.ENV, openssl = sys.argv[3:6]
    picture = Path(sys.argv[6]).read_bytes() if len(sys.argv) > 6 else png()
    with tempfile.TemporaryDirectory(prefix="pic-") as temporary:
        proof(candidate, Path(temporary), picture, openssl, predecessor)
