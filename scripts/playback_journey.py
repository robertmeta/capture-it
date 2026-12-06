"""Compare the actual terminal preview with the source interval, before hardware output."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import uuid
import wave

from speaker_review_journey import terminal_command


def format_of(path):
    output = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "a:0",
                                     "-show_entries", "stream=channels,sample_rate,duration,channel_layout",
                                     "-of", "json", path])
    return json.loads(output)["streams"][0]


def samples(path, channels):
    # ALAC and CAF can store the same speakers in different physical orders.
    # Decode by speaker label to compare what is actually routed to each output.
    layout = {1: "mono|FC=FC", 2: "stereo|FL=FL|FR=FR", 3: "3.0|FL=FL|FR=FR|FC=FC"}[channels]
    return subprocess.check_output(["ffmpeg", "-v", "error", "-i", path, "-af", "pan=" + layout, "-f", "f32le", "-"])


def open_previews():
    """Inspect only files opened by this journey's CLI and its helper."""
    def children(parent):
        return subprocess.run(["pgrep", "-P", str(parent)], capture_output=True, text=True).stdout.split()

    processes = children(os.getpid())
    processes += [pid for child in processes for pid in children(child)]
    if processes:
        opened = subprocess.run(["lsof", "-nP", "-p", ",".join(processes), "-Fn"], capture_output=True, text=True)
        for name in opened.stdout.splitlines():
            if name.startswith("n/"):
                path = Path(name[1:])
                if path.name.startswith("capture-it-") and path.suffix in (".caf", ".wav"):
                    yield path


def journey(cli, root, installed):
    binary = cli
    if not installed:
        binary = root / "capture-it"
        shutil.copy2(cli, binary)
        (root / "capture-it-fluid").symlink_to(Path("hooks/fluid-audio/.build/release/capture-it-fluid").resolve())
    env = dict(os.environ, CAPTURE_IT_HOME=str(root / "home"),
               CAPTURE_IT_VOICES=str(root / "voices"))
    for rate, channels in [(48000, 3), (44100, 2), (16000, 1)]:
        session = root / f"session-{rate}"
        analysis = session / "hooks" / str(uuid.uuid4()) / "001"
        analysis.mkdir(parents=True)
        wav = session / "source.wav"
        first, last = rate // 2, 2 * rate
        with wave.open(str(wav), "wb") as out:
            out.setparams((channels, 2, rate, 0, "NONE", "not compressed"))
            # Independent channel signals, including content above the model's 8 kHz cutoff.
            tones = [1000, 9900, 2700]
            audio = bytearray()
            for frame in range(3 * rate):
                for frequency in tones[:channels]:
                    value = 1500 * math.sin(2 * math.pi * frequency * frame / rate + frame / (3 * rate))
                    audio.extend(struct.pack("<h", int(value)))
            out.writeframes(audio)
        source = session / "recording.m4a"
        subprocess.run(["afconvert", "-f", "m4af", "-d", "alac", wav, source], check=True)
        original = hashlib.sha256(source.read_bytes()).digest()
        (session / "session.json").write_text(json.dumps({"chunks": [{"file": source.name, "frames": rate * 3}]}))
        (analysis / "diarization.json").write_text(json.dumps({"version": 1, "speakers": ["S1"],
            "turns": [{"start": first / rate, "end": last / rate, "speaker": "S1"}]}))
        reference = samples(source, channels)[first * channels * 4:last * channels * 4]
        for mode in (["listen", "review"] if channels == 3 else ["listen"]):
            played = []
            def inspect_preview():
                for clip in open_previews():
                    if not clip.is_file() or clip.stat().st_size < 1000:
                        continue
                    try:
                        info = format_of(clip)
                    except (subprocess.CalledProcessError, IndexError):
                        continue
                    if float(info.get("duration", 0)) < 1.48:
                        continue
                    assert (int(info["sample_rate"]), info["channels"]) == (rate, channels), (mode, info)
                    assert samples(clip, channels) == reference, "Played channel signals or frame timing differ from source"
                    played.append(clip)
                    return True
                return False
            args = [binary, "speakers", session]
            replies = [(inspect_preview, b"")]
            if mode == "listen":
                args.extend(["--listen", "S1"])
            else:
                for _ in range(2):
                    replies.extend([(b"Who is S1?", b":replay\n"), (inspect_preview, b"")])
                replies.append((b"Who is S1?", b"Casey Example\n"))
            terminal_command(args, replies, root / f"{rate}-{mode}.log", env)
            assert len(played) == (3 if mode == "review" else 1)
            assert all(not clip.exists() for clip in played), "Preview not cleaned up"
            if mode == "review":
                identities = json.loads((analysis / "speaker-identities.json").read_text())
                assert identities == {"S1": {"name": "Casey Example", "source": "assigned"}}
        assert hashlib.sha256(source.read_bytes()).digest() == original
    print("passed: terminal listen and interactive review preserve source frames, channel layout, sample rate and timing for ALAC fixtures")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--installed", action="store_true", help="use the helper installed beside the supplied CLI")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="capture-it-playback-") as temp:
        journey(args.cli.resolve(), Path(temp), args.installed)
