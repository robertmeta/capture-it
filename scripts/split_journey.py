#!/usr/bin/env python3
"""Recover two meetings from one saved recording through the public enrichment command."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import wave


CLOSING = "That closes the planning meeting. Goodbye everyone."
OPENING = "Welcome to our separate hiring panel. Let's begin introductions."


def provider():
    prompt = sys.stdin.read()
    rows = json.loads(prompt.split("Quoted data:\n", 1)[1])["phrases"]
    closing = next((row for row in rows if row["text"] == CLOSING), None)
    opening = next((row for row in rows if row["text"] == OPENING), None)
    cuts = []
    if opening and closing:
        cuts.append({"confidence": "high", "closing": {"phraseIndex": closing["index"], "quote": CLOSING},
                     "opening": {"phraseIndex": opening["index"], "quote": OPENING}})
        if os.environ.get("SPLIT_BAD_QUOTE"):
            cuts[0]["opening"]["quote"] = "fabricated"
    reply = {"title": "Fixture", "summary": "Planning discussion.", "suggestions": [], "decisions": [],
             "actionItems": [], "openQuestions": [], "meetingBoundaries": cuts}
    Path(sys.argv[sys.argv.index("--output-last-message") + 1]).write_text(json.dumps(reply))


def recording(session, texts, complete=True, m4a=False):
    session.mkdir()
    rate = 16000
    with wave.open(str(session / "recording.wav"), "wb") as audio:
        audio.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        for i in range(len(texts)):
            audio.writeframes(struct.pack("<h", (i + 1) * 1000) * rate)
    filename = "recording.wav"
    if m4a:
        filename = "recording.m4a"
        subprocess.run(["afconvert", "-f", "m4af", "-d", "alac", session / "recording.wav", session / filename], check=True)
        (session / "recording.wav").unlink()
    chunk = {"file": filename, "source": "recording", "start": 0, "sampleRate": rate, "channels": 1,
             "frames": rate * len(texts), "closed": True}
    manifest = {"version": 2, "app": "split.fixture", "microphone": "fixture", "locale": "en-US",
                "startedAt": "2026-11-26T12:00:00Z", "recording": "complete",
                "transcription": "complete" if complete else "incomplete", "issues": [], "chunks": [chunk]}
    (session / "session.json").write_text(json.dumps(manifest))
    (session / "transcript.txt").write_text("\n".join(texts) + "\n")
    (session / "transcript.jsonl").write_text("".join(json.dumps(dict(source="recording", start=i, duration=0.75, text=t))
                                                     + "\n" for i, t in enumerate(texts)))
    (session / "transcript.json").write_text(json.dumps(dict(complete=complete, segmentCount=len(texts))))


def digests(files):
    return {f: hashlib.sha256(f.read_bytes()).digest() for f in files if f.is_file()}


def journey(cli, root):
    binary = root / "capture-it"
    shutil.copy2(cli, binary)
    helper = root / "capture-it-ai"
    shutil.copy2("hooks/ai-enrich.py", helper)
    helper.chmod(0o700)
    shutil.copy2("hooks/capture_it_providers.py", root)
    agent = root / "fixture-provider"
    shutil.copy2(__file__, agent)
    agent.chmod(0o700)
    env = dict(os.environ, CAPTURE_IT_AGENT_BIN=str(agent), CAPTURE_IT_AI="codex", CAPTURE_IT_HOME=str(root / "home"))

    def enrich(session, expected=0, **extra):
        result = subprocess.run([binary, "enrich", session, "--no-review"], env=dict(env, **extra),
                                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=25)
        assert result.returncode == expected, result.stderr

    texts = ["Today's planning meeting starts now.", CLOSING, OPENING, "The panel interviews begin tomorrow."]
    session = root / "combined"
    recording(session, texts, m4a=True)
    originals = digests(session.iterdir())
    enrich(session)
    proposals, = session.glob("hooks/*/*/meeting-boundaries.json")
    assert json.loads(proposals.read_text()) == {"version": 1, "boundaries": [{"start": 2, "quote": OPENING}]}
    manifests = sorted(session.glob("meetings/*/session.json"))
    assert len(manifests) == 2
    for i, manifest in enumerate(manifests):
        part = manifest.parent
        info = json.loads(manifest.read_text())
        chunk, = info["chunks"]
        assert chunk["closed"] and info["recording"] == "complete"
        decoded = root / f"decoded-{i}.wav"
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16", part / chunk["file"], decoded], check=True)
        data = decoded.read_bytes()
        offset = data.index(b"data", 36)
        size, = struct.unpack_from("<I", data, offset + 4)
        samples = data[offset + 8:offset + 8 + size]
        assert samples == b"".join(struct.pack("<h", n * 1000) * 16000 for n in range(2 * i + 1, 2 * i + 3))
        rows = [json.loads(line) for line in (part / "transcript.jsonl").read_text().splitlines()]
        assert [row["start"] for row in rows] == [0, 1] and [row["text"] for row in rows] == texts[i*2:i*2+2]
        assert all(row["text"] in (part / "transcript.txt").read_text() for row in rows)
        assert (part / "split-source.json").is_file()
    accepted = digests((session / "meetings").rglob("*"))
    enrich(session)
    assert digests((session / "meetings").rglob("*")) == accepted
    assert digests(originals) == originals

    for name, lines, complete, bad in [
        ("one-meeting", ["Project update.", "Next agenda item: hiring."], True, False),
        ("partial", texts, False, False), ("invalid", texts, True, True)
    ]:
        session = root / name
        recording(session, lines, complete=complete)
        enrich(session, expected=2 if bad else 0, SPLIT_BAD_QUOTE="1" if bad else "")
        reports = list(session.glob("hooks/*/*/meeting-boundaries.json"))
        assert (not reports if bad else json.loads(reports[0].read_text())["boundaries"] == [])
        assert not (session / "meetings").exists()
    print("passed: missed meeting split into playable audio with rebased transcripts, exact samples, safe retries, partial and single meetings")


if __name__ == "__main__":
    if sys.argv[1] == "exec":
        provider()
    else:
        with tempfile.TemporaryDirectory(prefix="capture-it-split-journey-") as temporary:
            journey(Path(sys.argv[1]).resolve(), Path(temporary))
