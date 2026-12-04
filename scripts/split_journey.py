#!/usr/bin/env python3
"""Check that the dedicated split hook runs before per-meeting speaker work."""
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


def observe(stage, session=None):
    with Path(os.environ["STAGE_LOG"]).open("a") as log:
        print(json.dumps([Path(session or os.environ["CAPTURE_IT_SESSION"]).name, stage]), file=log)


def provider():
    schema = json.loads(Path(sys.argv[sys.argv.index("--output-schema") + 1]).read_text())
    data = json.loads(sys.stdin.read().split("Quoted data:\n", 1)[1])
    if set(schema["properties"]) == {"meetingBoundaries"}:
        observe("split")
        rows = data["phrases"]
        assert all(row["speakers"] == [] for row in rows)
        closing = next((row for row in rows if row["text"] == CLOSING), None)
        opening = next((row for row in rows if row["text"] == OPENING), None)
        marked = [row for row in rows if "quietGapBeforeSeconds" in row]
        if "EXPECT_GAP" in os.environ:
            assert len(marked) == int(os.environ["EXPECT_GAP"]), rows
        if marked and marked[0]["text"] == "We have three candidates to interview.":
            opening = marked[0]
            closing = rows[opening["index"] - 1]
        cuts = []
        if opening and closing:
            quote = "fabricated" if os.environ.get("SPLIT_BAD_QUOTE") else opening["text"]
            cuts.append({"confidence": "high", "closing": {"phraseIndex": closing["index"], "quote": closing["text"]},
                         "opening": {"phraseIndex": opening["index"], "quote": quote}})
        reply = {"meetingBoundaries": cuts}
    else:
        observe("notes")
        assert "meetingBoundaries" not in schema["properties"]
        if os.environ.get("CAPTURE_IT_SPEAKER_RUN"):
            assert data["knownNames"]["S1"] == {"source": "voice-match", "name": "Example"}
        reply = {"title": "Fixture", "summary": "Planning discussion.", "suggestions": [], "decisions": [],
                 "actionItems": [], "openQuestions": []}
    Path(sys.argv[sys.argv.index("--output-last-message") + 1]).write_text(json.dumps(reply))


def fake_speaker():
    if sys.argv[1] == "--review":
        session, run = Path(sys.argv[2]), sys.argv[3]
        assert (session / "hooks" / run / "diarization.json").is_file()
        observe("review", session)
        return
    observe("speaker")
    out = Path(os.environ["CAPTURE_IT_HOOK_OUTPUT"])
    (out / "diarization.json").write_text(json.dumps({"speakers": ["S1"], "speakerReviewVersion": 1,
                                                      "meetingReviewVersion": 1, "m4aAudioVersion": 1}))
    (out / "speaker-identities.json").write_text(json.dumps({"S1": {"source": "voice-match", "name": "Example"}}))


def recording(session, texts, complete=True, m4a=False, gap=0, noisy=False):
    session.mkdir()
    rate = 16000
    channels = 2 if gap else 1
    with wave.open(str(session / "recording.wav"), "wb") as audio:
        audio.setparams((channels, 2, rate, 0, "NONE", "not compressed"))
        for i in range(len(texts)):
            if i == 1 and gap:
                frame = struct.pack("<hh", 0, 1000 if noisy else 0)
                for _ in range(gap):
                    audio.writeframes(frame * rate)
            audio.writeframes(struct.pack("<h", (i + 1) * 1000) * channels * rate)
    filename = "recording.wav"
    if m4a:
        filename = "recording.m4a"
        subprocess.run(["afconvert", "-f", "m4af", "-d", "alac", session / "recording.wav", session / filename], check=True)
        (session / "recording.wav").unlink()
    chunk = {"file": filename, "source": "recording", "start": 0, "sampleRate": rate, "channels": channels,
             "frames": rate * (len(texts) + gap), "closed": True}
    manifest = {"version": 2, "app": "split.fixture", "microphone": "fixture", "locale": "en-US",
                "startedAt": "2026-11-26T12:00:00Z", "recording": "complete",
                "transcription": "complete" if complete else "incomplete", "issues": [], "chunks": [chunk]}
    (session / "session.json").write_text(json.dumps(manifest))
    (session / "transcript.txt").write_text("\n".join(texts) + "\n")
    (session / "transcript.jsonl").write_text("".join(json.dumps(dict(source="recording", start=i + (gap if i else 0), duration=0.75, text=t))
                                                     + "\n" for i, t in enumerate(texts)))
    (session / "transcript.json").write_text(json.dumps(dict(complete=complete, segmentCount=len(texts))))


def digests(files):
    return {f: hashlib.sha256(f.read_bytes()).digest() for f in files if f.is_file()}


def journey(cli, root):
    binary = root / "capture-it"
    shutil.copy2(cli, binary)
    for source, name in [("hooks/ai-enrich.py", "capture-it-ai"), ("hooks/meeting-split.py", "capture-it-split"),
                         (__file__, "capture-it-fluid"), (__file__, "fixture-provider"), (__file__, "fixture-last")]:
        helper = root / name
        shutil.copy2(source, helper)
        helper.chmod(0o700)
    shutil.copy2("hooks/capture_it_providers.py", root)
    log = root / "stages.jsonl"
    env = dict(os.environ, CAPTURE_IT_AGENT_BIN=str(root / "fixture-provider"), CAPTURE_IT_AI="codex",
               CAPTURE_IT_HOME=str(root / "home"), STAGE_LOG=str(log))

    def run(session, *options, command="hooks", expected=0, **extra):
        log.write_text("")
        result = subprocess.run([binary, command, session, "--no-review", "--hook", root / "fixture-last", *options],
                                env=dict(env, **extra), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=25)
        stages = [tuple(json.loads(line)) for line in log.read_text().splitlines()]
        assert result.returncode == expected, (result.stderr, stages)
        return stages

    texts = ["Today's planning meeting starts now.", CLOSING, OPENING, "The panel interviews begin tomorrow."]
    session = root / "combined"
    recording(session, texts, m4a=True)
    originals = digests(session.iterdir())
    child_stages = [(part, stage) for part in ["01", "02"] for stage in ["speaker", "notes", "last"]]
    assert run(session) == [("combined", "split"), *child_stages]
    assert not list(session.glob("hooks/*/*/diarization.json"))
    assert not list(session.glob("hooks/*/*/enrichment.json"))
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
    artifacts = [p for p in (session / "meetings").rglob("*") if "hooks" not in p.relative_to(session).parts]
    accepted = digests(artifacts)
    assert run(session, command="enrich") == [(part, stage) for part in ["01", "02"] for stage in ["notes", "last"]]
    assert run(session) == child_stages
    assert digests(artifacts) == accepted and digests(originals) == originals

    assert run(session, "--no-ai") == [(part, stage) for part in ["01", "02"] for stage in ["speaker", "last"]]
    from speaker_review_journey import terminal_command
    log.write_text("")
    terminal_command([binary, "hooks", session, "--no-ai"], [], root / "review.log", env)
    assert [json.loads(row) for row in log.read_text().splitlines()] == [
        ["01", "speaker"], ["02", "speaker"], ["01", "review"], ["02", "review"]]

    archived = root / "archived"
    recording(archived, texts)
    stages = run(archived, command="enrich")
    assert stages == [("archived", "split"), ("01", "notes"), ("01", "last"), ("02", "notes"), ("02", "last")]
    assert len(list(archived.glob("meetings/*/hooks/*/*/notes.md"))) == 2

    for name, lines, complete, bad in [
        ("one-meeting", ["Project update.", "Next agenda item: hiring."], True, False),
        ("partial", texts, False, False), ("invalid", texts, True, True)
    ]:
        session = root / name
        recording(session, lines, complete=complete)
        stages = run(session, expected=2 if bad else 0, SPLIT_BAD_QUOTE="1" if bad else "")
        assert stages == [(name, stage) for stage in ((["split"] if complete else []) + ["speaker", "notes", "last"])]
        assert len(list(session.glob("hooks/*/*/notes.md"))) == 1
        reports = list(session.glob("hooks/*/*/meeting-boundaries.json"))
        assert not reports if bad else all(json.loads(p.read_text())["boundaries"] == [] for p in reports)
        assert not (session / "meetings").exists()
    for name, gap, noisy, resumption, local, marked, split in [
        ("new-after-silence", 300, False, "We have three candidates to interview.", False, True, True),
        ("coffee-break", 360, False, "Back from coffee. Same spreadsheet, next row.", False, True, False),
        ("short-gap", 299, False, "We have three candidates to interview.", True, False, False),
        ("audible-gap", 360, True, "We have three candidates to interview.", False, False, False),
        ("offline-silence", 300, False, "We have three candidates to interview.", True, True, True),
    ]:
        timed = root / name
        recording(timed, ["The spreadsheet balances.", resumption], gap=gap, noisy=noisy)
        options = ["--no-ai", "--split-on-silence"] if local else []
        stages = run(timed, *options, EXPECT_GAP=str(int(marked)))
        assert (timed / "meetings").exists() == split, (name, stages)
        event, = timed.glob("hooks/*/input.json")
        markers = json.loads(event.read_text())["quietGapsBeforePhrase"]
        assert markers == ({"1": gap + 0.25} if marked else {}), (name, markers)
        if local:
            assert all(stage not in ("split", "notes") for _, stage in stages)
        if split:
            recovered = timed / "meetings" / "02" / "transcript.jsonl"
            phrase, = [json.loads(line) for line in recovered.read_text().splitlines()]
            assert phrase["start"] == 0 and phrase["text"] == resumption
    bypass = root / "bypass"
    recording(bypass, texts)
    assert run(bypass, "--no-split") == [("bypass", stage) for stage in ["speaker", "notes", "last"]]
    assert not (bypass / "meetings").exists()
    print("passed: independent splitter precedes per-meeting speaker, enrichment and custom hooks; verified quiet vs noisy gaps, offline splits, review order, exact audio, retry, bypass and detector failure recovery")


if __name__ == "__main__":
    if Path(sys.argv[0]).name == "capture-it-fluid":
        fake_speaker()
    elif Path(sys.argv[0]).name == "fixture-last":
        observe("last")
    elif sys.argv[1] == "exec":
        provider()
    else:
        with tempfile.TemporaryDirectory(prefix="capture-it-split-journey-") as temporary:
            journey(Path(sys.argv[1]).resolve(), Path(temporary))
