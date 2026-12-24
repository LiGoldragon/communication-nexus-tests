#!/usr/bin/env python3
"""Independent settlement, orderly restart and backward-open rehearsal."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
import importlib.util

spec = importlib.util.spec_from_file_location(
    "intake_boundary", Path(__file__).with_name("intake-boundary.py")
)
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

DIRECTION = "Direction System"
INBOX = f"Inbox.{{ {{ {DIRECTION} }} 1000 }}"
OTHER_INBOX = "Inbox.{ { Code Communication } 1000 }"


def matrix(verb):
    if verb != "sync":
        base.matrix(verb)
        return
    # Remote Matrix is never involved here, even for a copy of the live
    # Matrix store. Only a retained token can receive the staged suffix.
    request = json.load(sys.stdin)
    stage = Path(os.environ["PROOF_STAGE"])
    base.record("sync-" + stage.name, request.get("since"))
    if (stage / "block").exists():
        (stage / "entered").touch()
        base.await_value(lambda: (stage / "release").exists(), "fixture response release")
    if (stage / "data").exists():
        cursor, successor, room, author, event, body = json.loads((stage / "data").read_text())
        assert request.get("since") in (cursor, successor), "unexpected checkpoint"
        events = [] if request["since"] == successor else [{
            "type": "m.room.message", "sender": author, "event_id": event,
            "content": {"msgtype": "m.text", "body": body},
        }]
        answer = {"next_batch": successor, "rooms": {"join": {
            room: {"timeline": {"limited": False, "events": events}},
        }}}
    else:
        answer = {"next_batch": request.get("since") or "batch-seeded"}
    time.sleep(.07)
    print(json.dumps({"answered": answer}))


class Pair(base.Fixture):
    def __init__(self, root):
        super().__init__(root)
        command = shlex.join((sys.executable, str(Path(__file__).resolve()), "matrix"))
        (root / "matrix").write_text(f"#!{base.BASH}\nexec {command} \"$@\"\n")

    @contextmanager
    def pair(self, package, label, mode, data=None, block=False):
        self.package = package
        stage = self.root / label
        stage.mkdir()
        if data is not None:
            (stage / "data").write_text(json.dumps(data))
        if block:
            (stage / "block").touch()
        self.routes.write_text(
            f"{{ «{base.ENV}» FLOW_SOCKET «{self.main_socket}» ShortReference }}\n"
        )
        env = dict(self.env, PROOF_STAGE=str(stage), COMMUNICATION_INITIAL_INTAKE=mode)
        command = [package / "bin" / "communication-pair",
                   f"{{ p «{self.run}» «{self.state}» }}"]
        with (stage / "pair.log").open("w") as output:
            process = subprocess.Popen(command, env=env, start_new_session=True,
                                       stdout=output, stderr=output)
        try:
            base.await_value(lambda: self.meta("ReadIntake").startswith("IntakeRead."),
                             "matching meta pair")
            assert process.poll() is None, "pair exited"
            yield process, stage
        finally:
            # Ordered shutdown: SIGTERM to the launcher alone, as with
            # KillMode=mixed. Its translator stays available during drain.
            (stage / "release").touch()
            if process.poll() is None:
                process.terminate()
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                raise

    def wait_next(self, stage, cursor):
        base.await_value(lambda: cursor in self.log("sync-" + stage.name), "next sync")
        assert self.log("sync-" + stage.name)[0] != cursor, "did not read an incremental suffix"

    def arrivals(self, bodies):
        args = [item[2][0] for item in self.log("flow-calls")]
        assert len(args) == len(bodies), "missing or repeated Flow delivery"
        for arg, body in zip(args, bodies, strict=True):
            assert arg.startswith(f"Send.{{ {{ {DIRECTION} }} Living.{{ ")
            assert arg.endswith(f" «{body}» }} }}"), "wrong Flow delivery"

    def inbox(self):
        return self.query("communication", INBOX)

    def drain(self):
        assert self.meta("HoldIntake").startswith("IntakeHeld.")
        self.wait_status(lambda s: "Held []" in s, "admitted calls drained")

    def bind_fixture(self):
        # Only on the private copy and before Resume. Do not change Living
        # or any other setting that could clear or replace the kept chat.
        for setting in (
            "Credential.AccessToken.fixture", f"SecretReader.«{self.root / 'secret'}»",
            f"MatrixClient.«{self.root / 'matrix'}»", f"FlowProgram.«{self.root / 'flow'}»",
            f"Unthreaded.Some.{{ {DIRECTION} }}", "Listening.1", "CallTimeout.5", "Pause.1",
        ):
            assert self.meta("Configure." + setting).startswith("Configured.")


def disposition(pair, identifier, refusal=None):
    answer = pair.meta(f"SettlePublicUnknown.{identifier}")
    if refusal:
        assert answer == f"PublicUnknownRefused.{{ {identifier} {refusal} }}", answer
    else:
        assert answer == f"PublicUnknownRecorded.{identifier}", answer


def rehearse(candidate, predecessor, pair, scope, ids):
    cursor, room, author = scope
    first, second, back = ("proof-first", "$Zf01fixture", "Test message born during graceful drain."), (
        "proof-second", "$Zf02fixture", "Test message after automatic restart."), (
        "proof-back", "$Zf03fixture", "Test message after backward open.")
    initial_posts = pair.log("matrix-posts")
    bodies = []
    image = pair.state / "communication.matrix"
    seal = pair.root / "before-proof.matrix"
    shutil.copyfile(image, seal)
    pair.env["PYTHONDONTWRITEBYTECODE"] = "1"

    with pair.pair(candidate, "first", "Held", (cursor, first[0], room, author, *first[1:]),
                   block=True) as (process, stage):
        before = pair.meta("ReadIntake")
        assert "Held []" in before and "CheckpointKept" in before
        for identifier in ids:
            assert f"{{ {identifier} PublicRequest }}" in before
        baseline = pair.inbox()
        assert baseline.startswith("InboxListed."), "did not read persisted inbox"
        baseline_rows = baseline.removeprefix("InboxListed.[").removesuffix("]").strip()
        other = pair.query("communication", OTHER_INBOX)
        assert pair.meta("ResumeIntake").startswith("IntakeRefused.")
        disposition(pair, 0, "NotUnsettledPublicRequest")
        pair.bind_fixture()
        for idx, identifier in enumerate(ids):
            disposition(pair, identifier)
            after = pair.meta("ReadIntake")
            assert f"{{ {identifier} PublicRequest }}" not in after
            assert all(f"{{ {item} PublicRequest }}" in after for item in ids[idx + 1:])
            disposition(pair, identifier)
        observed = pair.meta("ReadIntake")
        assert observed == "IntakeRead.{ Held [] [] CheckpointKept [] }", observed
        assert pair.inbox() == baseline and not pair.log("sync-" + stage.name)
        assert pair.meta("ResumeIntake").startswith("IntakeResumed.")
        base.await_value(lambda: (stage / "entered").exists(), "first retained sync")
        assert pair.log("sync-" + stage.name) == [cursor], "first start did not use the retained cursor"
        disposition(pair, ids[0], "NotHeld")
        # The fixture returns this event only after shutdown is requested.
        process.terminate()
        time.sleep(.12)
        assert process.poll() is None, "launcher exited before its admitted Matrix batch drained"
        (stage / "release").touch()
        process.wait(timeout=15)
        bodies.append(first[2])
        pair.arrivals(bodies)

    with pair.pair(candidate, "automatic", "Open",
                   (first[0], second[0], room, author, *second[1:])) as (_, stage):
        pair.wait_next(stage, second[0])
        assert pair.log("sync-" + stage.name)[0] == first[0], "automatic restart did not keep the cursor"
        assert "Open" in pair.meta("ReadIntake")
        bodies.append(second[2])
        pair.arrivals(bodies)
        inbox = pair.inbox()
        assert all(inbox.count(body) == 1 for body in bodies)
        assert baseline_rows in inbox, "previous inbox rows changed or went missing"
        assert pair.query("communication", OTHER_INBOX) == other

    moved = pair.root / "after-automatic.matrix"
    shutil.copyfile(image, moved)
    # On the original seal the old owner remains safely Held, with the
    # original ambiguity, and still has the original inbox.
    shutil.copyfile(seal, image)
    with pair.pair(predecessor, "original-seal", "Held"):
        assert pair.inbox() == baseline
        assert pair.query("communication", OTHER_INBOX) == other
        assert all(f"{{ {identifier} PublicRequest }}" in pair.meta("ReadIntake")
                   for identifier in ids)
        assert pair.meta("ResumeIntake").startswith("IntakeRefused.")
    # After an effect, use current bytes instead: never roll back the cursor.
    shutil.copyfile(moved, image)
    with pair.pair(predecessor, "backward-open", "Held",
                   (second[0], back[0], room, author, *back[1:])) as (_, stage):
        assert pair.inbox() == inbox
        assert pair.meta("ReadIntake") == "IntakeRead.{ Held [] [] CheckpointKept [] }"
        assert pair.meta("ResumeIntake").startswith("IntakeResumed.")
        pair.wait_next(stage, back[0])
        assert pair.log("sync-" + stage.name)[0] == second[0], "backward open regressed the cursor"
        bodies.append(back[2])
        pair.arrivals(bodies)
        assert all(pair.inbox().count(body) == 1 for body in bodies)
        pair.drain()
    with pair.pair(candidate, "unknown-readback", "Held"):
        for identifier in ids:
            disposition(pair, identifier)
        assert all(pair.inbox().count(body) == 1 for body in bodies)
        assert baseline_rows in pair.inbox(), "backward open lost or changed previous inbox rows"
        assert pair.query("communication", OTHER_INBOX) == other
        assert pair.log("matrix-posts") == initial_posts, "an ambiguous request was posted again"
    print("PUBLIC_UNKNOWN_OK exact-id durable-unknown no-replay retained-cursors automatic-open backward-open")


def fixture(candidate, predecessor, pair):
    with pair.pair(predecessor, "seed", "Open") as (_, stage):
        pair.settings()
        command = "CommunicateReferenced.{ { Direction System } fixture «unknown-call» }"
        for _ in range(2):
            assert pair.query("communication", command).startswith("CommunicateRefused.Unposted."), "request was not ambiguous"
        base.await_value(lambda: "batch-seeded" in pair.log("sync-" + stage.name), "seed checkpoint")
        pair.drain()
        ids = [int(i) for i in re.findall(r"\{ (\d+) PublicRequest \}", pair.meta("ReadIntake"))]
        assert len(ids) == 2
    rehearse(candidate, predecessor, pair, ("batch-seeded", base.ROOM, base.LIVING), ids)


if __name__ == "__main__":
    if sys.argv[1] == "matrix":
        matrix(sys.argv[2])
    else:
        candidate, predecessor = (Path(part).resolve() for part in sys.argv[1:3])
        base.BASH, base.ENV = sys.argv[3:5]
        with tempfile.TemporaryDirectory(prefix="communication-unknown-") as root:
            pair = Pair(Path(root))
            if len(sys.argv) == 5:
                fixture(candidate, predecessor, pair)
            else:
                snapshot, scope, identifier = sys.argv[5:]
                shutil.copyfile(snapshot, pair.state / "communication.matrix")
                cursor, room, author = Path(scope).read_text().splitlines()
                rehearse(candidate, predecessor, pair, (cursor, room, author), [int(identifier)])
