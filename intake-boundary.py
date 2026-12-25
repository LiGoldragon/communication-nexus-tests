#!/usr/bin/env python3
"""Exercise packaged intake and Flow format handoffs against recording processes."""
import contextlib
import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time

ROOM = "!fixture:invalid"
BOT = "@machine:invalid"
LIVING = "@living:invalid"
ROOT = Path(os.environ["INTAKE_FIXTURE_ROOT"]) if "INTAKE_FIXTURE_ROOT" in os.environ else None


def await_value(predicate, name, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.025)
    raise AssertionError("did not observe " + name)


def record(filename, datum):
    with (ROOT / filename).open("a") as stream:
        stream.write(json.dumps(datum) + "\n")


def member(user):
    return {"type": "m.room.member", "state_key": user, "content": {"membership": "join"}}


def sync_log(owner):
    return owner.name + "-syncs"


def incoming_after(owner, since):
    try:
        payload = json.loads((owner / "incoming").read_text())
    except FileNotFoundError:
        return None
    return payload if payload["batch"] != since else None


def matrix(verb):
    request = json.load(sys.stdin)
    if verb == "whoami":
        answer = {"user_id": BOT, "device_id": "fixture"}
    elif verb == "create-room":
        answer = {"room_id": ROOM}
    elif verb == "state":
        answer = [
            member(BOT), member(LIVING),
            {"type": "m.room.join_rules", "state_key": "", "content": {"join_rule": "invite"}},
            {"type": "m.room.history_visibility", "state_key": "",
             "content": {"history_visibility": "joined"}},
        ]
    elif verb == "send":
        body = request["content"]["body"]
        if "held-call" in body:
            (ROOT / "post-entered").touch()
            await_value(lambda: (ROOT / "release-post").exists(), "post release")
        record("matrix-posts", body)
        if "m.relates_to" in request["content"]:
            record("matrix-relations", request["content"]["m.relates_to"])
        if "unknown-call" in body:
            print(json.dumps({"failed": {"unreached": "fixture lost the response"}}))
            return
        answer = {"event_id": "$fixture-" + str(len((ROOT / "matrix-posts").read_text().splitlines()))}
    elif verb == "sync":
        since = request.get("since")
        owner = Path(os.environ["INTAKE_FIXTURE_MATRIX_OWNER"])
        record(sync_log(owner), {"since": since, "timeout": request.get("timeout_ms")})
        blocked = (ROOT / "block-sync").exists()
        if blocked:
            (ROOT / "sync-entered").touch()
            await_value(lambda: (ROOT / "release-sync").exists(), "sync release")
        time.sleep(0.04)
        payload = incoming_after(owner, since)
        if payload:
            event = {
                "type": "m.room.message", "sender": LIVING, "event_id": payload["event_id"],
                "content": {"msgtype": "m.text", "body": payload["words"]},
            }
            if payload["root"]:
                event["content"]["m.relates_to"] = {
                    "rel_type": "m.thread", "event_id": payload["root"],
                }
            timeline = {"limited": payload["limited"], "events": [event]}
            answer = {"next_batch": payload["batch"],
                      "rooms": {"join": {ROOM: {"timeline": timeline}}}}
        else:
            answer = {"next_batch": since or "batch-seeded"}
        if blocked:
            (ROOT / "sync-completed").touch()
    else:
        raise AssertionError("unexpected Matrix verb " + verb)
    print(json.dumps({"answered": answer}))


class Fixture:
    def __init__(self, root):
        self.root = root
        self.run = root / "r" / "nexus" / "p"
        self.state = root / "state"
        self.conf = root / "config" / "nexus"
        for directory in (self.run, self.state, self.conf, root / "home"):
            directory.mkdir(parents=True)
        (self.conf / "communication.datom").write_text("{ p }\n")
        self.routes = root / "routes"
        self.main_socket = root / "main.sock"
        self.env = {
            "HOME": str(root / "home"),
            "XDG_RUNTIME_DIR": str(root / "r"),
            "XDG_CONFIG_HOME": str(self.conf.parent),
            "PATH": os.environ["PATH"],
            "COMMUNICATION_INGRESS_ROUTES_FILE": str(self.routes),
            "INTAKE_FIXTURE_ROOT": str(root),
        }
        script = Path(__file__).resolve()
        for name, mode in (("matrix", "matrix"), ("flow", "flow"), ("side-flow", "flow"),
                           ("secret", "secret"), ("renderer", "renderer")):
            child = root / name
            child.write_text(
                "#!" + BASH + "\nexec " + shlex.quote(sys.executable) + " "
                + shlex.quote(str(script)) + " " + shlex.quote(mode)
                + (f" {name}" if mode == "flow" else "") + ' "$@"\n'
            )
            child.chmod(0o700)

    def query(self, name, request):
        result = subprocess.run(
            [self.package / "bin" / name, request], env=self.env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=8,
        )
        return " ".join(result.stdout.split())

    def meta(self, request):
        return self.query("communication-meta", request)

    def public(self, words, faculty="Code Communication", subject="fixture"):
        return self.query("communication", f"Communicate.{{ {{ {faculty} }} «{subject}» «{words}» }}")

    def incoming(self, label, words, root=None, limited=False):
        event_id, batch = "$matrix-" + label, "batch-" + label
        staged = self.matrix_owner / "incoming-staged"
        staged.write_text(json.dumps({
            "event_id": event_id, "words": words, "root": root,
            "limited": limited, "batch": batch,
        }))
        staged.replace(self.matrix_owner / "incoming")
        return event_id, batch

    def syncs(self):
        return self.log(sync_log(self.matrix_owner))

    def wait_cursor(self, batch):
        await_value(lambda: any(sync["since"] == batch for sync in self.syncs()),
                    "committed Matrix cursor " + batch)

    def settings(self, shared_limit=False):
        settings = (
            "Credential.AccessToken.fixture", f"SecretReader.{self.root / 'secret'}",
            "Living." + LIVING, "Device.fixture", f"FlowProgram.{self.root / 'flow'}",
            "Listening.1", "CallTimeout.10", "Pause.1", "Choosing.Everyone",
            "Unthreaded.Some.{ Direction System }", f"MatrixClient.{self.root / 'matrix'}",
            f"Renderer.{{ {self.root / 'renderer'} [ ] }}",
        )
        if not shared_limit:
            settings += ("OutputLimit.1048576",)
        for setting in settings:
            answer = self.meta("Configure." + setting)
            assert answer.startswith("Configured."), (setting, answer)

    def log(self, name):
        file = self.root / name
        return [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []

    def wait_status(self, predicate, name):
        def check():
            status = self.meta("ReadIntake")
            return status if predicate(status) else None
        return await_value(check, name)

    @contextlib.contextmanager
    def serve(self, package, label, held=False, ingress="ShortReference"):
        self.package = package
        env = self.env.copy()
        destination = (f"{{ {{ Direction System }} {self.root / 'side-flow'} "
                       f"{self.root / 'side.sock'} }}" if ingress is None else ingress)
        self.routes.write_text(f"{{ {ENV} FLOW_SOCKET {self.main_socket} {destination} }}\n")
        if held:
            env["COMMUNICATION_INITIAL_INTAKE"] = "Held"
        # The call runner puts Matrix children in their own process groups.
        # Ending this lease keeps any old child out of its successor's fixture.
        with tempfile.TemporaryDirectory(prefix=f"matrix-{label}-", dir=self.root) as matrix_owner, \
                (self.root / (label + ".log")).open("w+") as log:
            self.matrix_owner = Path(matrix_owner)
            env["INTAKE_FIXTURE_MATRIX_OWNER"] = matrix_owner
            process = subprocess.Popen(
                [package / "bin" / "communication-pair",
                 f"{{ p {self.run} {self.state} }}"],
                env=env, stdout=log, stderr=log, start_new_session=True,
            )
            try:
                def ready():
                    assert process.poll() is None, "pair exited"
                    return self.meta("Show").startswith("Shown.")
                await_value(ready, "matched meta greeting")
                yield
            except BaseException:
                log.seek(0)
                print(log.read()[-4000:], file=sys.stderr)
                raise
            finally:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()


def drained(status):
    return bool(re.search(r"Held \[\s*\] \[\s*\] CheckpointKept", status))


def one_dispatch(fixture, offset, faculty, words, subject=None):
    calls = fixture.log("flow-calls")
    assert len(calls) == offset + 1, calls[offset:]
    program, socket, args = calls[offset]
    assert (program, socket) == ("flow", str(fixture.main_socket)), calls[offset]
    assert len(args) == 1, args
    request = args[0]
    prefix = f"Send.{{ {{ {faculty} }} Living.{{ "
    suffix = f" «{words}» }} }}"
    if subject is not None:
        # The pre-wrapper Flow request carried the subject itself, not
        # MatrixThread, MatrixMessage, a reference, or alternate destination.
        assert request == prefix + f"«{subject}»" + suffix, request
        return None
    match = re.fullmatch(re.escape(prefix) + r"(m[0-9a-f]{8})" + re.escape(suffix), request)
    assert match, request
    return match.group(1)


def dispatch(fixture, label, faculty, words, root=None, subject=None):
    offset = len(fixture.log("flow-calls"))
    event_id, batch = fixture.incoming(label, words, root)
    # A subsequent sync reads the committed cursor only after delivery
    # returns. This counts all calls, including any fallback or double send.
    fixture.wait_cursor(batch)
    reference = one_dispatch(fixture, offset, faculty, words, subject)
    if reference:
        relations = len(fixture.log("matrix-relations"))
        result = fixture.query(
            "communication", f"Reply.{{ {reference} {{ {{ {faculty} }} "
            "«Round trip» «Recorded only by the fixture.» } }",
        )
        assert re.fullmatch(r"Replied\.m[0-9a-f]{8}", result), result
        expected = {"rel_type": "m.thread", "event_id": root or event_id,
                    "is_falling_back": True, "m.in_reply_to": {"event_id": event_id}}
        assert fixture.log("matrix-relations")[relations:] == [expected]
    return len(fixture.log("flow-calls"))


def qualify_flow_formats(candidate, folder):
    fixture = Fixture(folder)
    targets = (("Direction System", "A direction subject"),
               ("Code Communication", "A communication subject"))
    with fixture.serve(candidate, "before-rollback"):
        fixture.settings()
        roots = []
        for faculty, subject in targets:
            receipt = fixture.public("Keep this synthetic thread.", faculty, subject)
            assert re.fullmatch(r"Communicated\.«?\$fixture-[0-9]+»?", receipt), receipt
            roots.append(receipt.removeprefix("Communicated.").strip("«»"))
        fixture.wait_cursor("batch-seeded")
        dispatched = dispatch(fixture, "first-reference", targets[0][0],
                              "The first words stay mine.", roots[0])
        assert fixture.meta("HoldIntake").startswith("IntakeHeld.")
        fixture.wait_status(drained, "held before subject-only rollback")

    for stage, ingress in (("rollback", "SubjectOnly"), ("final", "ShortReference")):
        with fixture.serve(candidate, stage, ingress=ingress):
            assert drained(fixture.meta("ReadIntake"))
            assert len(fixture.log("flow-calls")) == dispatched
            assert fixture.meta("ResumeIntake").startswith("IntakeResumed.")
            keep_subject = ingress == "SubjectOnly"
            for i, ((faculty, subject), root) in enumerate(zip(targets, roots)):
                words = "Café is open.  Keep both spaces.\nA second line stays."
                dispatched = dispatch(fixture, f"{stage}-thread-{i}", faculty, words, root,
                                      subject if keep_subject else None)
            dispatched = dispatch(fixture, stage + "-no-thread", targets[0][0],
                                  "Words with no thread.", subject="" if keep_subject else None)
            assert fixture.meta("HoldIntake").startswith("IntakeHeld.")
            fixture.wait_status(drained, "held after " + stage)
            assert len(fixture.log("flow-calls")) == dispatched
    assert dispatched == 7, fixture.log("flow-calls")
    print("FLOW_FORMATS_OK rollback-subject-only, final-reference-only, both-faculties, one-call-per-event")


def drain_and_uncertainty(candidate, folder):
    fixture = Fixture(folder)
    with fixture.serve(candidate, "initial"):
        fixture.settings()
        assert fixture.public("seed").startswith("Communicated.")
        fixture.wait_status(lambda s: "CheckpointKept" in s, "initial checkpoint")
        (folder / "block-sync").touch()
        await_value(lambda: (folder / "sync-entered").exists(), "admitted Matrix sync")
        with subprocess.Popen(
            [candidate / "bin" / "communication",
             "Communicate.{ { Code Communication } fixture held-call }"],
            env=fixture.env, stdout=subprocess.PIPE, text=True,
        ) as post:
            try:
                await_value(lambda: (folder / "post-entered").exists(), "admitted Matrix send")
                assert fixture.meta("HoldIntake").startswith("IntakeHeld.")
                status = fixture.wait_status(lambda s: "PublicRequest" in s, "public work visible")
                assert re.search(r"Held \[ [^]]*PublicRequest", status), status
                assert "MatrixBatch" in status, status
                assert fixture.public("after-hold") == "Unobserved.Rejected.Unadmitted"
                assert fixture.meta("ResumeIntake").startswith("IntakeRefused.")
            finally:
                (folder / "release-post").touch()
                (folder / "release-sync").touch()
            stdout, _ = post.communicate(timeout=8)
            assert stdout.startswith("Communicated."), stdout
        fixture.wait_status(drained, "settled held owner")
        assert len(fixture.log("matrix-posts")) == 2
    with fixture.serve(candidate, "held-reopen"):
        assert drained(fixture.meta("ReadIntake"))
        assert fixture.public("after-restart") == "Unobserved.Rejected.Unadmitted"
        assert fixture.syncs() == []
        assert fixture.meta("ResumeIntake").startswith("IntakeResumed.")
        assert "Unposted" in fixture.public("unknown-call")
        fixture.wait_status(lambda s: bool(re.search(r"Open \[[^]]*\] \[ [^]]*PublicRequest", s)),
                            "durable unsettled call")
        assert len(fixture.log("matrix-posts")) == 3
    with fixture.serve(candidate, "unsettled-reopen"):
        status = fixture.meta("ReadIntake")
        assert re.search(r"Held \[\s*\] \[ [^]]*PublicRequest", status), status
        assert fixture.meta("ResumeIntake").startswith("IntakeRefused.")
        assert len(fixture.log("matrix-posts")) == 3
    print("INTAKE_DRAIN_OK admitted-before, refused-after, restart-held, uncertainty-not-replayed")


def predecessor_cut(candidate, predecessor, folder, gap):
    fixture = Fixture(folder)
    with fixture.serve(predecessor, "preceding", ingress=None):
        fixture.settings()
        assert fixture.public("seed").startswith("Communicated.")
        fixture.wait_cursor("batch-seeded")
        (folder / "block-sync").touch()
        await_value(lambda: (folder / "sync-entered").exists(), "predecessor's blocked Matrix call")
    with fixture.serve(candidate, "candidate"):
        status = fixture.meta("ReadIntake")
        assert "Held" in status and "AwaitingCheckpoint" in status, status
        assert fixture.meta("ResumeIntake").startswith("IntakeRefused.")
        assert fixture.syncs() == []
        prior_id, _ = fixture.incoming("unseen-gap" if gap else "before-cut",
                                       "A message before the cut.", limited=gap)
        # Force the old child to answer after the candidate's fixture has an event.
        # Its answer must not change what the new owner reads at the kept cursor.
        (folder / "block-sync").unlink()
        (folder / "release-sync").touch()
        await_value(lambda: (folder / "sync-completed").exists(), "old Matrix call answered")
        assert fixture.meta("QuarantinePriorIntake").startswith("PriorIntakeQuarantining.")
        if gap:
            status = fixture.wait_status(lambda s: "Held" in s and "TimelineLimited" in s,
                                         "limited timeline held")
            assert fixture.meta("ResumeIntake").startswith("IntakeRefused."), status
        else:
            status = fixture.wait_status(
                lambda s: drained(s) and re.search(r"CheckpointKept \[ m[0-9a-f]+", s),
                "short quarantine receipt and settled checkpoint",
            )
            assert prior_id not in status
        sync = fixture.syncs()
        assert sync == [{"since": "batch-seeded", "timeout": 0}], sync
        assert fixture.log("flow-calls") == []
        if not gap:
            assert fixture.meta("ResumeIntake").startswith("IntakeResumed.")
            assert dispatch(fixture, "after-cut", "Direction System",
                            "A message after the cut.") == 1
    print("INTAKE_" + ("LIMITED_OK cursor-not-adopted" if gap else "QUARANTINE_OK predecessor-not-replayed"))


if __name__ == "__main__":
    if sys.argv[1] == "matrix":
        matrix(sys.argv[2])
    elif sys.argv[1] == "secret":
        print("https://fixture.invalid" if sys.argv[-1] == "homeserver" else "fixture-token")
    elif sys.argv[1] == "flow":
        record("flow-calls", [sys.argv[2], os.environ.get("FLOW_SOCKET"), sys.argv[3:]])
        print("SendAccepted.{ fixture 1 Queued }")
    elif sys.argv[1] == "renderer":
        raise AssertionError("the text-only fixture should not render")
    else:
        candidate, predecessor = (Path(p).resolve() for p in sys.argv[1:3])
        BASH, ENV = sys.argv[3:5]
        with tempfile.TemporaryDirectory(prefix="ci-") as work:
            drain_and_uncertainty(candidate, Path(work) / "d")
            predecessor_cut(candidate, predecessor, Path(work) / "q", False)
            predecessor_cut(candidate, predecessor, Path(work) / "g", True)
            qualify_flow_formats(candidate, Path(work) / "f")
