#!/usr/bin/env python3
"""Independent packaged Direction stdio and Matrix receipt oracle.

Usage: python3 direction-send.py PACKAGE BASH ENV [INCUMBENT_0_8_2_PACKAGE]
Only the packaged communication pair and restricted MCP run; the Matrix,
Flow, renderer and secret-reader programs all belong to the fixture.
"""
from contextlib import contextmanager
import importlib.util
import json
from pathlib import Path
import re
import sys
import tempfile


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "scoped_inbox", Path(__file__).with_name("scoped-inbox.py")
)
scoped = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scoped)
intake = scoped.intake
DIRECTION, OTHER = scoped.DIRECTION, scoped.OTHER
TOOL = (
    "{ { direction_matrix «Post and answer Matrix messages as Direction.» "
    "«Inbox.<limit>, Reply.{ <reference> <subject> <text> }, VerifyReply.<receipt>, "
    "Send.Room.<text>, Send.Thread.{ <subject> <text> }, or VerifySend.<receipt>.» "
    f"}} {{ {DIRECTION} }} }}"
)
UNKNOWN_SEND = "CommunicateRefused.UnknownSendReceipt"
SEND_MISMATCH = "CommunicateRefused.SendMismatch"
SEND_NOT_READ = "CommunicateRefused.SendNotRead"
LEGACY = r"m[0-9a-f]{8}"
WRONG_ROOM = "!another:invalid"
WRONG_EVENT = "$unrelated:invalid"
UNRELATED_THREAD = {
    "rel_type": "m.thread", "event_id": WRONG_EVENT, "is_falling_back": True,
    "m.in_reply_to": {"event_id": WRONG_EVENT},
}


def matrix(verb):
    if verb != "event":
        scoped.matrix(verb)
        return

    intake.record("matrix-requests", verb)
    request = json.load(sys.stdin)
    assert request["room_id"] == intake.ROOM, request
    assert request["session"]["user_id"] == intake.BOT, request
    wanted = request["event_id"]
    ledger = (intake.ROOT / "matrix-events").read_text().splitlines()
    [answer] = [event for line in ledger if (event := json.loads(line))["event_id"] == wanted]
    intake.record("matrix-reads", wanted)
    override = intake.ROOT / "read-override"
    if override.exists():
        injected = json.loads(override.read_text())
        assert injected["read"] == wanted, (injected, request)
        if injected.get("missing"):
            print(json.dumps({"failed": {"refused": {
                "status": 404, "errcode": "M_NOT_FOUND",
            }}}))
            return
        answer.update(injected.get("event", {}))
        answer["content"].update(injected.get("content", {}))
    print(json.dumps({"answered": answer}))


class SendFixture(scoped.ScopeFixture):
    matrix_script = Path(__file__).resolve()
    tool_configuration = TOOL

    def assert_private(self, stdout, stderr):
        known = (intake.ROOM, intake.BOT, intake.LIVING, WRONG_ROOM, WRONG_EVENT,
                 "$matrix-direction", "$matrix-other")
        for token in (*known, *(event["event_id"] for event in self.log("matrix-events"))):
            assert token not in stdout and token not in stderr, (token, stdout, stderr)

    def exchange(self, request, expected):
        observed = self.tool(request)
        assert observed == (expected, False), (request, expected, observed)

    def send(self, request, handle, body, subject=""):
        sent_before = len(self.log("matrix-events"))
        read_before = self.log("matrix-reads")
        self.exchange(request, "CommunicatedReferenced." + handle)
        [event] = self.log("matrix-events")[sent_before:]
        assert event["room_id"] == intake.ROOM and event["sender"] == intake.BOT, event
        assert event["type"] == "m.room.message", event
        content = event["content"]
        assert content["body"] == (f"{subject}\n\n{body}" if subject else body), event
        assert content["msgtype"] == "m.text" and "m.relates_to" not in content, event
        assert content["m.mentions"] == {"user_ids": [intake.LIVING]}, event
        if subject:
            assert content["formatted_body"].startswith(f"<p><strong>{subject}</strong></p>\n"), event
        else:
            assert "<strong></strong>" not in content["formatted_body"], event
        assert self.log("matrix-reads") == read_before, "send already read its event"
        return event["event_id"]

    def verify(self, receipt, event_id, expected=None):
        before = len(self.log("matrix-reads"))
        posts_before = self.log("matrix-events")
        self.exchange(f"VerifySend.{receipt}", expected or f"SendVerified.{receipt}")
        assert self.log("matrix-reads")[before:] == [event_id], (receipt, event_id)
        assert self.log("matrix-events") == posts_before, "verification posted"

    def confirm_incoming(self, label, root, faculty, subject, words, handle):
        before = len(self.log("flow-calls"))
        event, batch = self.incoming(label, words, root)
        self.wait_cursor(batch)
        [call] = self.log("flow-calls")[before:]
        assert call == ["flow", str(self.main_socket), [
            f"Send.{{ {{ {faculty} }} Living.{{ «MatrixReply.{{ {handle} "
            f"Some.«{subject}» }}» «{words}» }} }}",
        ]], call
        return event

    def quiet(self):
        return [verb for verb in self.log("matrix-requests") if verb != "sync"]

    def stop_at_checkpoint(self):
        assert self.meta("HoldIntake").startswith("IntakeHeld.")
        self.wait_status(intake.drained, "settled persisted checkpoint")


@contextmanager
def temporary_value(path, value):
    path.write_text(value)
    try:
        yield
    finally:
        path.unlink()


def ordinary_send(fixture, faculty, subject, words):
    return fixture.query("communication",
                         f"CommunicateReferenced.{{ {{ {faculty} }} «{subject}» «{words}» }}")


def seed_incumbent(fixture, incumbent):
    subject, words = "A legacy root", "A receipt from the old owner."
    with fixture.serve(incumbent, "legacy"):
        fixture.settings()
        answer = ordinary_send(fixture, DIRECTION, subject, words)
        match = re.fullmatch(rf"CommunicatedReferenced\.({LEGACY})", answer)
        assert match, answer
        event = fixture.posted(f"{subject}\n\n{words}")["event_id"]
        fixture.wait_cursor("batch-seeded")
        fixture.stop_at_checkpoint()
    return match.group(1), event


def qualify(package, folder, incumbent):
    fixture = SendFixture(folder)
    legacy = seed_incumbent(fixture, incumbent) if incumbent else None
    subject = "A new Direction thread"
    room, thread = "Café stays in the room.\nThe next line stays too.", "The thread starts here."
    own_words, other_words = "A Direction inbound question.", "The other faculty asks a question."
    with fixture.serve(package, "candidate"):
        if legacy:
            assert intake.drained(fixture.meta("ReadIntake"))
            assert fixture.meta("ResumeIntake").startswith("IntakeResumed.")
            fixture.verify(*legacy)
        else:
            fixture.settings()

        room_event = fixture.send(f"Send.Room.«{room}»", "0", room)
        thread_event = fixture.send(f"Send.Thread.{{ «{subject}» «{thread}» }}", "1", thread, subject)
        assert room_event != thread_event
        # A bare digit must survive the entire MCP → Datom → Matrix read →
        # Datom → MCP path. Each receipt must ask Matrix for its own event.
        fixture.verify("0", room_event)
        fixture.verify("1", thread_event)
        assert ordinary_send(fixture, OTHER, "Other thread", "The other root.") == (
            "CommunicatedReferenced.2"
        )
        other_event = fixture.posted("Other thread\n\nThe other root.")["event_id"]
        fixture.wait_cursor("batch-seeded")
        own_incoming = fixture.confirm_incoming(
            "direction", thread_event, DIRECTION, subject, own_words, "3",
        )
        other_incoming = fixture.confirm_incoming(
            "other", other_event, OTHER, "Other thread", other_words, "4",
        )

        with fixture.parked_sync():
            quiet = fixture.quiet()
            fixture.exchange("Inbox.10", scoped.inbox("3", subject, own_words))
            for invalid in ("2", "3", "4", thread_event, "01", "m1", "FF"):
                fixture.exchange(f"VerifySend.«{invalid}»", UNKNOWN_SEND)
            assert fixture.query("communication", f"VerifySend.{{ {{ {OTHER} }} 1 }}") == UNKNOWN_SEND
            for invalid in ("4", "1", own_incoming, other_incoming, "03"):
                assert fixture.tool(f"Reply.{{ «{invalid}» «Bad» «Must not post.» }}") == scoped.NO_MESSAGE
            for request in (f"Send.Room.{{ {{ {OTHER} }} «Must not post.» }}",
                            f"VerifySend.{{ {{ {OTHER} }} 2 }}"):
                assert fixture.tool(request)[1], request
            assert fixture.quiet() == quiet, "out-of-scope operation reached Matrix"
            assert fixture.meta(f"Configure.Choosing.Listed.[ {{ {OTHER} }} ]").startswith("Configured.")
            denial, error = fixture.tool("Send.Room.«Blocked by faculty choice.»")
            assert error or denial.startswith("CommunicateRefused."), denial
            assert fixture.quiet() == quiet, "a disallowed faculty sent to Matrix"
            assert fixture.meta("Configure.Choosing.Everyone").startswith("Configured.")

            # Change what the independent server answers, never the receipt.
            for answer in (
                {"missing": True},
                {"content": {"m.relates_to": UNRELATED_THREAD}},
                {"event": {"sender": intake.LIVING}},
                {"event": {"event_id": WRONG_EVENT}},
                {"event": {"room_id": WRONG_ROOM}},
                {"event": {"type": "m.room.member"}},
            ):
                with temporary_value(folder / "read-override",
                                     json.dumps({"read": thread_event, **answer})):
                    fixture.verify("1", thread_event,
                                   SEND_NOT_READ if answer.get("missing") else SEND_MISMATCH)

            reply_words = "An answer kept separate from the new root receipts."
            fixture.exchange(f"Reply.{{ 3 «{subject}» «{reply_words}» }}", "Replied.5")
            reply_event = fixture.assert_reply(reply_words, thread_event, own_incoming)
            pending = scoped.inbox("3", subject, own_words, "ReplyPosted.5")
            fixture.exchange("Inbox.10", pending)
            quiet = fixture.quiet()
            fixture.exchange("VerifySend.5", UNKNOWN_SEND)
            fixture.exchange("VerifyReply.1", scoped.NO_RECEIPT[0])
            assert fixture.quiet() == quiet, "send and reply receipt kinds were confused"
            before = len(fixture.log("matrix-reads"))
            wrong_target = {**UNRELATED_THREAD, "event_id": thread_event}
            with temporary_value(folder / "read-override", json.dumps({
                "read": reply_event, "content": {"m.relates_to": wrong_target},
            })):
                fixture.exchange("VerifyReply.5", "CommunicateRefused.ReplyMismatch")
                fixture.exchange("Inbox.10", pending)
            fixture.exchange("VerifyReply.5", "ReplyVerified.{ 5 3 }")
            assert fixture.log("matrix-reads")[before:] == [reply_event, reply_event]
            fixture.exchange("Inbox.10", scoped.inbox("3", subject, own_words, "Answered.5"))
            if legacy:
                old_tool = dict(package=incumbent, configuration=scoped.TOOL)
                assert fixture.tool("Inbox.10", **old_tool) == (
                    scoped.inbox("3", subject, own_words, "Answered.5"), False,
                )
                before = len(fixture.log("matrix-reads"))
                assert fixture.tool("VerifyReply.5", **old_tool) == ("ReplyVerified.{ 5 3 }", False)
                assert fixture.log("matrix-reads")[before:] == [reply_event]

            # Independently exhaust all one-character handles and then walk
            # the second width past leading-zero forms and the numeric 10.
            width_examples = {}
            for reference in (*"6789abcdef", *(f"{i:02x}" for i in range(0x11))):
                words = f"Allocation probe {reference}."
                event_id = fixture.send(f"Send.Room.«{words}»", reference, words)
                if reference in ("00", "0a", "10"):
                    width_examples[reference] = event_id
            assert len(set(width_examples.values())) == len(width_examples)
            quiet = fixture.quiet()
            for invalid in ("0A", "000", "010", "m0"):
                fixture.exchange(f"VerifySend.{invalid}", UNKNOWN_SEND)
            assert fixture.quiet() == quiet, "non-exact handle reached Matrix"
            for handle, event_id in width_examples.items():
                fixture.verify(handle, event_id)

        fixture.stop_at_checkpoint()

    with fixture.serve(package, "restart"):
        assert intake.drained(fixture.meta("ReadIntake"))
        assert fixture.meta("ResumeIntake").startswith("IntakeResumed.")
        # Every read is new; the same Datoms must still name the same events.
        for handle, event_id in {"0": room_event, "1": thread_event, **width_examples}.items():
            fixture.verify(handle, event_id)
        if legacy:
            fixture.verify(*legacy)
        fixture.exchange("Inbox.10", scoped.inbox("3", subject, own_words, "Answered.5"))
        fixture.send("Send.Room.«First allocation after restart.»", "11",
                     "First allocation after restart.")
        empty_subject = fixture.send("Send.Thread.{ «» «An untitled root.» }", "12", "An untitled root.")
        fixture.verify("12", empty_subject)
        # The general Signal lane can record this reply under the other
        # inbox. Posting as Direction does not transfer inbox ownership.
        other_reply = "An ordinary-lane reply aimed at the other inbox."
        assert fixture.query("communication",
                             f"Reply.{{ 4 {{ {{ {DIRECTION} }} «Other thread» «{other_reply}» }} }}") == (
            "Replied.13"
        )
        fixture.assert_reply(other_reply, other_event, other_incoming)
        quiet = fixture.quiet()
        fixture.exchange("VerifyReply.13", scoped.NO_RECEIPT[0])
        assert fixture.quiet() == quiet, "cross-inbox reply verification reached Matrix"
        assert fixture.query("communication", f"Inbox.{{ {{ {OTHER} }} 10 }}") == scoped.inbox(
            "4", "Other thread", other_words, "ReplyPosted.13",
        )
        fixture.stop_at_checkpoint()
    legacy_note = ", incumbent m-handle and stdio compatible" if legacy else ""
    print("DIRECTION_SEND_OK actual scoped stdio, distinct exact readbacks, refusals, "
          "unchanged inbox/reply, shortest widths and exact restart persistence" + legacy_note)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "matrix":
        matrix(sys.argv[2])
    else:
        if len(sys.argv) not in (4, 5):
            raise SystemExit(__doc__)
        intake.BASH, intake.ENV = sys.argv[2:4]
        incumbent = Path(sys.argv[4]).resolve() if len(sys.argv) == 5 else None
        with tempfile.TemporaryDirectory(prefix="direction-send-") as folder:
            qualify(Path(sys.argv[1]).resolve(), Path(folder) / "p", incumbent)
