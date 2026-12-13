#!/usr/bin/env python3
"""End-to-end MatrixReply wire oracle for the packaged intake pair.

Usage: python3 ne42-matrix-reply.py /nix/store/...-communication-nexus

Runs only the package's synthetic Matrix/Flow fixture processes; it contacts no
live services. The intake-boundary fixture supplies isolated rooms and records
every Flow argv, so equality below rejects fallback, duplicate delivery, raw
Matrix identifiers, and repeated/lost words.
"""
import importlib.util
from pathlib import Path
import re
import shutil
import sys
import tempfile


sys.dont_write_bytecode = True
TESTS = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location(
    "intake_boundary", TESTS / "intake-boundary.py"
)
intake = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(intake)
intake.BASH = shutil.which("bash") or "/bin/bash"
intake.ENV = shutil.which("env") or "/usr/bin/env"


def dispatch(fixture, label, words, root, expected_faculty, subject):
    calls = fixture.log("flow-calls")
    offset = len(calls)
    _, batch = fixture.incoming(label, words, root)
    fixture.wait_cursor(batch)

    calls = fixture.log("flow-calls")
    assert len(calls) == offset + 1, calls[offset:]
    program, socket, argv = calls[offset]
    assert (program, socket) == ("flow", str(fixture.main_socket)), calls[offset]
    assert len(argv) == 1, argv
    request = argv[0]
    match = re.fullmatch(
        r"Send\.\{ \{ " + re.escape(expected_faculty)
        + r" \} Living\.\{ «MatrixReply\.\{ (m[0-9a-f]{8}|[0-9a-f]+) "
        + re.escape(subject)
        + r" \}» «(.+)» \} \}",
        request,
        re.DOTALL,
    )
    assert match, request
    assert match.group(2) == words, (match.group(2), words)
    return len(calls)


def main(package):
    exact_words = "Café  stays verbatim.\nKeep this second line."
    with tempfile.TemporaryDirectory(prefix="ne42-", dir="/tmp") as temporary:
        folder = Path(temporary)
        fixture = intake.Fixture(folder)
        with fixture.serve(Path(package).resolve(), "matrix-reply"):
            fixture.settings()
            seeded = fixture.public(
                "Synthetic root body.", "Code Communication", "The reset rule"
            )
            assert seeded.startswith("Communicated."), seeded
            root = seeded.removeprefix("Communicated.").strip("«»")
            fixture.wait_cursor("batch-seeded")

            dispatched = dispatch(
                fixture, "genuine-reply", exact_words, root,
                "Code Communication", "Some.«The reset rule»",
            )
            dispatched = dispatch(
                fixture, "no-subject", exact_words, None,
                "Direction System", "None",
            )
            assert dispatched == 2, fixture.log("flow-calls")
            assert len(fixture.log("flow-calls")) == 2
    print("NE42_MATRIX_REPLY_OK genuine-subject, no-subject, one-main-flow-argv, verbatim")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: ne42-matrix-reply.py PACKAGE")
    main(sys.argv[1])
