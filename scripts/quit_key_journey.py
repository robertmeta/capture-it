"""Real foreground PTY recording: q drains, Escape does nothing, Ctrl-C escalates."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import time
import threading
import wave
from fixtures import start_player

binary = str(Path(sys.argv[1]).resolve())
status = json.loads(subprocess.check_output([binary, "doctor", "--json"], text=True))
assert status["ready"], "Install local speech assets before this journey"
fixture = os.environ.get("CAPTURE_IT_SPEECH_FIXTURE")
if not fixture:
    whisper = shutil.which("whisper-cli")
    assert whisper, "Set CAPTURE_IT_SPEECH_FIXTURE to a local speech WAV"
    fixture = str(Path(whisper).resolve().parents[1] / "share/whisper.cpp/jfk.wav")
assert Path(fixture).is_file(), fixture
root = Path(".build/quit-key-journey").resolve() / str(time.time_ns())
root.mkdir(parents=True)


def wait_for(predicate, child, errors, timeout=45):
    deadline = time.monotonic() + timeout
    while not predicate():
        assert child.poll() is None and time.monotonic() < deadline, errors.read_text()
        time.sleep(0.01)


def controlling_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    os.tcsetpgrp(0, os.getpgrp())


@contextmanager
def recording(name, terminal=True, query_env=None):
    work = root / name
    work.mkdir()
    session = work / "session"
    release = work / "release"
    hook = work / "wait-for-release.py"
    hook.write_text('''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
event = json.loads(Path(sys.argv[1]).read_text())
assert event['recordingStatus'] == 'complete' and event['transcriptComplete']
output = Path(os.environ['CAPTURE_IT_HOOK_OUTPUT'])
(output / 'started').touch()
while not Path(''' + repr(str(release)) + ''').exists():
    (output / 'pulse').touch()
    time.sleep(0.02)
(output / 'finished').touch()
''')
    hook.chmod(0o700)
    if terminal:
        writer, reader = pty.openpty()
        original = termios.tcgetattr(reader)
    else:
        reader, writer = os.pipe()
        original = None
    errors = work / "stderr.txt"
    environment = dict(os.environ, **(query_env or {}))
    if query_env:
        environment.pop("CAPTURE_IT_AI", None)
        environment.pop("CAPTURE_IT_AI_MODEL", None)
    with errors.open("w") as stderr, (work / "stdout.txt").open("w") as stdout:
        # Read the PTY as a terminal emulator would. On macOS an exiting session
        # leader waits for outstanding terminal output, including canonical echo.
        finished = threading.Event()
        terminal_output = None
        if query_env:
            fcntl.ioctl(reader, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 120, 0, 0))
            environment["TERM"] = "xterm-256color"
            def read_terminal():
                while not finished.is_set():
                    if select.select([writer], [], [], .05)[0]:
                        data = os.read(writer, 8192)
                        if not data:
                            return
                        os.write(stderr.fileno(), data)
            terminal_output = threading.Thread(target=read_terminal)
            terminal_output.start()
        child = subprocess.Popen([binary, "record", "--format", "wav", "--app", "com.robertmeta.capture-it.fixture.quitkeys",
                                  "--out", str(session), "--hook", str(hook)],
                                 env=environment,
                                 stdin=reader, stdout=stdout, stderr=reader if query_env else stderr,
                                 preexec_fn=controlling_terminal if terminal else None)
        try:
            if query_env:
                wait_for(lambda: "Choose a provider" in errors.read_text(), child, errors)
                os.write(writer, b"codex\n")
                config = Path(environment["CAPTURE_IT_HOME"]) / "config.json"
                wait_for(config.exists, child, errors)
                assert json.loads(config.read_text())["provider"] == "codex"
            wait_for(lambda: (session / "transcript.txt").exists() and (session / "transcript.txt").stat().st_size > 0,
                     child, errors)
            wait_for(lambda: bool(manifest(session)["chunks"]) and manifest(session)["chunks"][0]["frames"] > 0,
                     child, errors)
            if terminal:
                current = termios.tcgetattr(reader)
                assert not current[3] & (termios.ICANON | termios.ECHO)
                assert current[3] & termios.ISIG == original[3] & termios.ISIG
            yield child, writer, reader, session, release, errors
        finally:
            release.touch()
            if child.poll() is None:
                child.send_signal(signal.SIGINT)
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.send_signal(signal.SIGINT)
                    child.wait(timeout=5)
            try:
                if terminal:
                    # On macOS the slave rejects ioctls after its session leader
                    # exits; the master retains the terminal attributes.
                    assert termios.tcgetattr(writer) == original, "Terminal settings were not restored"
            finally:
                finished.set()
                if terminal_output: terminal_output.join()
                os.close(reader); os.close(writer)


def manifest(session):
    return json.loads((session / "session.json").read_text())


def wait_for_hook(child, session, errors):
    wait_for(lambda: bool(list(session.glob("hooks/*/*/started"))), child, errors)
    return next(session.glob("hooks/*/*/started")).parent


def assert_saved(child, session, expected):
    assert child.returncode == expected
    saved = manifest(session)
    assert saved["recording"] == "complete" and saved["transcription"] == "complete", saved
    assert saved["chunks"][0]["closed"]
    assert (session / "transcript.txt").stat().st_size > 0
    assert json.loads((session / "transcript.json").read_text())["complete"]
    with wave.open(str(session / "recording.wav")) as audio:
        assert audio.getnchannels() == 3 and audio.getnframes() == saved["chunks"][0]["frames"] > 0
        assert len(audio.readframes(audio.getnframes())) == audio.getnframes() * 6
    rows = json.loads(next(session.glob("hooks/*/result.json")).read_text())["results"]
    assert rows[-1]["status"] == ("complete" if expected == 0 else "interrupted"), rows
    assert all(row["status"] == "complete" for row in rows[:-1]), rows
    if status.get("fluidHook"):
        assert len(rows) == 2
        assert (Path(rows[0]["outputDirectory"]) / "speaker-transcript.txt").is_file()


player = start_player(root, "QuitKeys", fixture, binary)
try:
    # Exercise the shipped question hook with a deterministic provider boundary.
    agent = root / "query-codex"
    calls = root / "question.jsonl"
    gate = root / "answer-now"
    agent.write_text('''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
if sys.argv[1] == "exec":
    sys.stdin.read()
    schema = json.loads(Path(sys.argv[sys.argv.index("--output-schema") + 1]).read_text())
    doc = ({"meetingBoundaries": []} if "meetingBoundaries" in schema["properties"] else
           dict(suggestions=[], title="Fixture", summary="Fixture notes.", decisions=[], actionItems=[], openQuestions=[]))
    Path(sys.argv[sys.argv.index("--output-last-message") + 1]).write_text(json.dumps(doc))
    sys.exit(0)
def send(**event): print(json.dumps(event), flush=True)
for line in sys.stdin:
    req = json.loads(line)
    if req["method"] == "initialize":
        send(id=1, result={})
    elif req["method"] == "thread/start":
        assert req["params"]["model"] == "gpt-6.2-sol"
        send(id=2, result={"thread": {"id": "fixture"}})
    elif req["method"] == "turn/start":
        assert req["params"]["serviceTier"] == "ultrafast"
        prompt = req["params"]["input"][0]["text"]
        data = json.loads(prompt.split("Quoted data:\\n", 1)[1])
        with Path(os.environ["QUERY_CALLS"]).open("a") as log:
            print(json.dumps(dict(data, pid=os.getpid())), file=log)
        if data["question"] == "Which country quote?":
            send(method="item/agentMessage/delta", params={"delta": "country\\nThe speaker"})
        while not Path(os.environ["QUERY_GATE"]).exists():
            time.sleep(.02)
        text = " mentions the country." if data["question"] == "Which country quote?" else "fabricated xyz\\nInvented."
        send(method="item/agentMessage/delta", params={"delta": text})
        send(method="turn/completed", params={"turn": {"status": "completed"}})
''')
    agent.chmod(0o700)
    env = dict(CAPTURE_IT_HOME=str(root / "query-home"), CAPTURE_IT_AGENT_BIN=str(agent), QUERY_GATE=str(gate), QUERY_CALLS=str(calls))
    with recording("query", query_env=env) as (child, writer, _, session, release, errors):
        wait_for(lambda: "country" in (session / "transcript.txt").read_text().lower(), child, errors)
        os.write(writer, b"?question never sent\x1b")
        os.write(writer, b"?Which\x1b[D country quoX\x7fte?\r")
        wait_for(calls.exists, child, errors)
        first, = [json.loads(line) for line in calls.read_text().splitlines()]
        assert first["question"] == "Which country quote?" and (session / "transcript.txt").read_text().startswith(first["transcript"])
        before = manifest(session)["chunks"][0]["frames"]
        wait_for(lambda: manifest(session)["chunks"][0]["frames"] > before, child, errors)
        wait_for(lambda: "Answer: The speaker" in errors.read_text(), child, errors)
        assert "[?] Ask" in errors.read_text() and "\x1b[1;" in errors.read_text()
        assert "mentions the country." not in errors.read_text()
        gate.touch()
        wait_for(lambda: "Answer: The speaker mentions the country." in errors.read_text(), child, errors)
        wait_for(lambda: "Question complete." in errors.read_text(), child, errors)
        os.write(writer, b"?unknown?\r")
        wait_for(lambda: "quote that could not be verified" in errors.read_text(), child, errors)
        gate.unlink()
        os.write(writer, b"?pending question\r")
        wait_for(lambda: len(calls.read_text().splitlines()) == 3, child, errors)
        pid = json.loads(calls.read_text().splitlines()[-1])["pid"]
        release.touch()
        os.write(writer, b"n")
        wait_for(lambda: "New meeting →" in errors.read_text(), child, errors)
        def query_stopped():
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
            return False
        wait_for(query_stopped, child, errors)
        os.write(writer, b"?fresh meeting?\r")
        wait_for(lambda: "No finalized speech yet" in errors.read_text(), child, errors)
        assert len(calls.read_text().splitlines()) == 3
        os.write(writer, b"q")
        child.wait(timeout=20)
        assert_saved(child, session, 0)
        assert manifest(session)["stopReason"] == "new-meeting"
        assert "Which country quote?" not in (session / "transcript.txt").read_text()
        assert "Answer:" not in (session.parent / "stdout.txt").read_text()
    print("passed: live question editor, Codex snapshot, cited answer, capture progress, quote validation, rotation cancellation and fresh meeting", flush=True)

    with recording("q-graceful") as (child, writer, _, session, release, errors):
        baseline = manifest(session)["chunks"][0]["frames"]
        os.write(writer, b"\x1b")
        wait_for(lambda: manifest(session)["chunks"][0]["frames"] > baseline, child, errors)
        assert manifest(session)["recording"] == "recording", "Escape stopped recording"
        os.write(writer, b"qqq")  # No newline: immediate graceful stop.
        output = wait_for_hook(child, session, errors)
        wait_for(lambda: (output / "pulse").exists(), child, errors)
        pulse = (output / "pulse").stat().st_mtime_ns
        os.write(writer, b"qq\x1bqq")
        wait_for(lambda: (output / "pulse").stat().st_mtime_ns > pulse + 150_000_000, child, errors)
        assert child.poll() is None and not (output / "finished").exists()
        release.touch(); child.wait(timeout=10)
        assert_saved(child, session, 0)
    print("passed: q without Enter saves WAV/live transcript and completes hooks; repeated q never cancels; Escape ignored; terminal restored", flush=True)

    for name, first in [("two-control-c", b"\x03"), ("q-then-control-c", b"q")]:
        with recording(name) as (child, writer, _, session, _, errors):
            os.write(writer, first)
            wait_for_hook(child, session, errors)
            os.write(writer, b"\x03")
            child.wait(timeout=5)
            assert_saved(child, session, 2)
        print(f"passed: {name} cancels a running hook, preserves WAV/text and restores terminal", flush=True)

    with recording("non-tty", terminal=False) as (child, writer, reader, session, release, errors):
        baseline = manifest(session)["chunks"][0]["frames"]
        os.write(writer, b"q")
        wait_for(lambda: manifest(session)["chunks"][0]["frames"] > baseline, child, errors)
        assert manifest(session)["recording"] == "recording"
        assert select.select([reader], [], [], 0)[0], "CLI consumed piped stdin"
        assert os.read(reader, 1) == b"q"
        release.touch(); child.send_signal(signal.SIGINT); child.wait(timeout=15)
        assert_saved(child, session, 0)
    print("passed: piped stdin stays unread; signal-based graceful stop still works", flush=True)
finally:
    try:
        os.kill(player, signal.SIGTERM)
    except ProcessLookupError:
        pass
