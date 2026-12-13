#!/usr/bin/env python3
"""Verify the packaged Direction MCP against a private Matrix event ledger."""
from contextlib import contextmanager
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "intake_boundary", Path(__file__).with_name("intake-boundary.py")
)
intake = importlib.util.module_from_spec(spec)
spec.loader.exec_module(intake)

DIRECTION = "Direction System"
OTHER = "Code Communication"
TOOL_NAME = "direction_matrix"
SHORT = r"m[0-9a-f]{8}"
TOOL = (
    f"{{ {{ {TOOL_NAME} «Read and reply to the Direction inbox.» "
    "«Inbox.<limit>, Reply.{ <reference> <subject> <text> }, or VerifyReply.<receipt>.» "
    f"}} {{ {DIRECTION} }} }}"
)
NO_MESSAGE = ("Unknown message reference.", True)
NO_RECEIPT = ("CommunicateRefused.UnknownReplyReceipt", False)


def matrix(verb):
    intake.record("matrix-requests", verb)
    if verb not in ("send", "event"):
        intake.matrix(verb)
        return
    request = json.load(sys.stdin)
    assert request["room_id"] == intake.ROOM
    assert request["session"]["user_id"] == intake.BOT
    if verb == "send":
        assert request["event_type"] == "m.room.message"
        ledger = intake.ROOT / "matrix-events"
        sequence = len(ledger.read_text().splitlines()) + 1 if ledger.exists() else 1
        event_id = f"$scoped-post-{sequence}"
        intake.record("matrix-events", {
            "event_id": event_id, "room_id": intake.ROOM, "sender": intake.BOT,
            "type": "m.room.message", "content": request["content"],
        })
        answer = {"event_id": event_id}
    else:
        event_id = request["event_id"]
        intake.record("matrix-reads", event_id)
        events = (intake.ROOT / "matrix-events").read_text().splitlines()
        [answer] = [event for line in events if (event := json.loads(line))["event_id"] == event_id]
        mismatch = intake.ROOT / "mismatched-event"
        if mismatch.exists() and mismatch.read_text() == event_id:
            answer["content"]["m.relates_to"]["m.in_reply_to"]["event_id"] = "$fixture-wrong-target"
    print(json.dumps({"answered": answer}))


class ScopeFixture(intake.Fixture):
    matrix_script = Path(__file__).resolve()
    tool_configuration = TOOL

    def __init__(self, root):
        super().__init__(root)
        command = shlex.join((sys.executable, str(self.matrix_script), "matrix"))
        (root / "matrix").write_text(f"#!{intake.BASH}\nexec {command} \"$@\"\n")

    def tool(self, request, *, package=None, configuration=None):
        def call(method, identifier=None, params=None):
            message = {"jsonrpc": "2.0", "method": method}
            if identifier is not None:
                message["id"] = identifier
            if params is not None:
                message["params"] = params
            return json.dumps(message)

        calls = "\n".join((
            call("initialize", 1, {"protocolVersion": "2025-06-18", "capabilities": {},
                                   "clientInfo": {"name": "scoped-inbox", "version": "1"}}),
            call("notifications/initialized"),
            call("tools/list", 2),
            call("tools/call", 3, {"name": TOOL_NAME, "arguments": {"request": request}}),
        )) + "\n"
        result = subprocess.run(
            [(package or self.package) / "bin" / "communication-reference-mcp",
             configuration or self.tool_configuration],
            input=calls, text=True, capture_output=True, env=self.env, timeout=8,
        )
        assert result.returncode == 0, result.stderr
        self.assert_private(result.stdout, result.stderr)
        responses = [json.loads(line) for line in result.stdout.splitlines()]
        assert [response["id"] for response in responses] == [1, 2, 3], responses
        assert responses[0]["result"]["protocolVersion"] == "2025-06-18", responses[0]
        [tool] = responses[1]["result"]["tools"]
        assert tool["name"] == TOOL_NAME, tool
        schema = tool["inputSchema"]
        assert set(schema["properties"]) == {"request"} and schema["required"] == ["request"], schema
        assert schema["properties"]["request"]["type"] == "string", schema
        assert schema["additionalProperties"] is False, schema
        reply = responses[2]["result"]
        [content] = reply["content"]
        assert content["type"] == "text", reply
        assert type(reply["isError"]) is bool, reply
        return content["text"], reply["isError"]

    def assert_private(self, stdout, stderr):
        pass

    @contextmanager
    def parked_sync(self):
        (self.root / "block-sync").touch()
        try:
            intake.await_value(lambda: (self.root / "sync-entered").exists(), "background Matrix sync")
            yield
        finally:
            (self.root / "release-sync").touch()

    def admit_message(self, label, faculty, words, root):
        offset = len(self.log("flow-calls"))
        event, cursor = self.incoming(label, words, root)
        self.wait_cursor(cursor)
        return intake.one_dispatch(self, offset, faculty, words), event

    def posted(self, body):
        [event] = [event for event in self.log("matrix-events") if event["content"]["body"] == body]
        return event

    def assert_reply(self, words, root, target):
        event = self.posted(words)
        assert event["sender"] == intake.BOT and event["room_id"] == intake.ROOM, event
        assert event["type"] == "m.room.message", event
        assert event["content"]["m.relates_to"] == {
            "rel_type": "m.thread", "event_id": root, "is_falling_back": True,
            "m.in_reply_to": {"event_id": target},
        }, event
        return event["event_id"]


def reference(prefix, text):
    match = re.fullmatch(rf"{re.escape(prefix)}\.({SHORT})", text)
    assert match, text
    return match.group(1)


def inbox(ref, subject, words, status="Unanswered"):
    return f"InboxListed.[ {{ {ref} «{subject}» «{words}» {status} }} ]"


def qualify(package, folder):
    fixture = ScopeFixture(folder)
    own_subject, own_words = "Direction fixture subject", "A Direction question."
    other_subject, other_words = "Other fixture subject", "A question for another inbox."
    own_root_words, other_root_words = "Direction root body.", "Other root body."
    with fixture.serve(package, "scoped"):
        fixture.settings()
        own_outbound = reference("CommunicatedReferenced", fixture.query(
            "communication",
            f"CommunicateReferenced.{{ {{ {DIRECTION} }} «{own_subject}» «{own_root_words}» }}",
        ))
        assert fixture.public(other_root_words, OTHER, other_subject).startswith("Communicated.")
        own_root = fixture.posted(f"{own_subject}\n\n{own_root_words}")["event_id"]
        other_root = fixture.posted(f"{other_subject}\n\n{other_root_words}")["event_id"]
        fixture.wait_cursor("batch-seeded")
        own_ref, own_event = fixture.admit_message("direction", DIRECTION, own_words, own_root)
        other_ref, other_event = fixture.admit_message("other", OTHER, other_words, other_root)
        assert len({own_ref, other_ref, own_outbound}) == 3

        # The ordinary CLI establishes a real, unverified reply to the other
        # inbox. The posting faculty is Direction; the replied-to inbox is not.
        other_reply_words = "A recorded answer to the other inbox."
        other_receipt = reference("Replied", fixture.query(
            "communication",
            f"Reply.{{ {other_ref} {{ {{ {DIRECTION} }} «{other_subject}» «{other_reply_words}» }} }}",
        ))
        other_post = fixture.assert_reply(other_reply_words, other_root, other_event)
        other_inbox = f"Inbox.{{ {{ {OTHER} }} 10 }}"

        with fixture.parked_sync():
            calls = fixture.log("matrix-requests")
            assert fixture.tool("Inbox.10") == (inbox(own_ref, own_subject, own_words), False)
            assert fixture.query("communication", other_inbox) == inbox(
                other_ref, other_subject, other_words, f"ReplyPosted.{other_receipt}"
            )
            for invalid in (other_ref, own_outbound, other_receipt, own_event, own_ref[:-1]):
                assert fixture.tool(f"Reply.{{ «{invalid}» «Unposted subject» «Must not post.» }}") == NO_MESSAGE
                assert fixture.log("matrix-requests") == calls, invalid
            for invalid in (other_receipt, other_post, own_ref):
                assert fixture.tool(f"VerifyReply.«{invalid}»") == NO_RECEIPT
                assert fixture.log("matrix-requests") == calls, invalid
            assert fixture.query("communication", other_inbox) == inbox(
                other_ref, other_subject, other_words, f"ReplyPosted.{other_receipt}"
            )
            assert fixture.tool("Inbox.10") == (inbox(own_ref, own_subject, own_words), False)
            assert fixture.log("matrix-requests") == calls

            own_reply_words = "Direction's independently recorded answer."
            posted, error = fixture.tool(f"Reply.{{ {own_ref} «{own_subject}» «{own_reply_words}» }}")
            assert not error, posted
            own_receipt = reference("Replied", posted)
            own_post = fixture.assert_reply(own_reply_words, own_root, own_event)
            assert fixture.log("matrix-requests")[len(calls):] == ["state", "send"]
            pending = inbox(own_ref, own_subject, own_words, f"ReplyPosted.{own_receipt}")
            assert fixture.tool("Inbox.10") == (pending, False)

            calls = fixture.log("matrix-requests")
            for invalid in (own_post, own_receipt[:-1]):
                assert fixture.tool(f"VerifyReply.«{invalid}»") == NO_RECEIPT
                assert fixture.log("matrix-requests") == calls, invalid
            mismatch = fixture.root / "mismatched-event"
            mismatch.write_text(own_post)
            assert fixture.tool(f"VerifyReply.{own_receipt}") == ("CommunicateRefused.ReplyMismatch", False)
            assert fixture.tool("Inbox.10") == (pending, False)
            mismatch.unlink()
            assert fixture.tool(f"VerifyReply.{own_receipt}") == (
                f"ReplyVerified.{{ {own_receipt} {own_ref} }}", False
            )
            assert fixture.log("matrix-requests")[len(calls):] == ["event", "event"]
            assert fixture.log("matrix-reads") == [own_post, own_post]
            assert fixture.tool("Inbox.10") == (
                inbox(own_ref, own_subject, own_words, f"Answered.{own_receipt}"), False
            )
    print("SCOPED_INBOX_OK exact Direction view, no Matrix effects outside scope, readback-gated proof")


if __name__ == "__main__":
    if sys.argv[1] == "matrix":
        matrix(sys.argv[2])
    else:
        package = Path(sys.argv[1]).resolve()
        intake.BASH, intake.ENV = sys.argv[2:4]
        with tempfile.TemporaryDirectory(prefix="scoped-") as work:
            qualify(package, Path(work) / "p")
