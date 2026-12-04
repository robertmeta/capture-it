"""Saved provider selections and a loopback Chat Completions server with a gated SSE reply."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import select
import stat
import subprocess
import threading
import time

from speaker_review_journey import terminal_command


def verify_providers(root, binary, session, call, env):
    home = root / "provider-home"
    config = home / "config.json"
    env = dict(env, CAPTURE_IT_HOME=str(home), CAPTURE_IT_API_KEY="fixture-only", no_proxy="127.0.0.1",
               NO_PROXY="127.0.0.1")
    env.pop("CAPTURE_IT_BASE_URL", None)

    def run(*args, expected=0):
        return call(*args, expected=expected, environment=env)

    def saved():
        return json.loads(run("provider").stdout)

    assert saved() == {"provider": "codex", "model": "gpt-6.2-sol"} and not config.exists()
    terminal_command([str(binary), "enrich", str(session), "--no-review"],
                     [(b"Choose a provider", b"claude\n")], root / "first-use.log", env)
    assert saved() == {"provider": "claude", "model": "haiku"}
    assert stat.S_IMODE(config.stat().st_mode) == 0o600

    def enrich(*args):
        existing = set(session.glob("hooks/*/*/enrichment.json"))
        run("enrich", session, "--no-review", *args)
        new_files = set(session.glob("hooks/*/*/enrichment.json")) - existing
        report, = new_files
        return json.loads(report.read_text())["agent"], (report.parent / "notes.md").read_text()

    selected, notes = enrich()
    assert selected["kind"] == "claude" and selected["configuredModel"] == "haiku" and "Fixture planning" in notes
    run("provider", "agy")
    selected, notes = enrich()
    assert selected["kind"] == "agy" and selected["configuredModel"] == "gemini-4-hydrogen-low" and "Fixture planning" in notes

    release = threading.Event()
    seen = []

    class Endpoint(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            if self.headers.get("Authorization") != "Bearer fixture-only":
                self.send_error(401)
                return
            if self.path != "/v1/chat/completions":
                self.send_error(404)
                return
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            seen.append(body)
            if not body["stream"]:
                notes = {"title": "Endpoint fixture", "summary": "The team reviewed their test plan.", "decisions": [],
                         "actionItems": [], "openQuestions": [], "suggestions": []}
                response = json.dumps({"choices": [{"message": {"content": json.dumps(notes)}}]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(response)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()

            def emit(chunk):
                data = json.dumps({"choices": [{"delta": {"content": chunk}}]})
                self.wfile.write(("data: " + data + "\n\n").encode())
                self.wfile.flush()

            emit("The owner is Priya.\nPriya")
            if release.wait(8):
                emit(" owns the release.")
                self.wfile.write(b"data: [DONE]\n\n")

    with ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
        base = f"http://127.0.0.1:{server.server_port}/v1"
        service = threading.Thread(target=server.serve_forever, daemon=True)
        service.start()
        try:
            run("provider", "openai", "--ai-model", "fixture-fast", "--base-url", base)
            selection = {"provider": "openai", "model": "fixture-fast", "baseURL": base}
            assert saved() == selection and json.loads(config.read_text()) == selection
            assert stat.S_IMODE(config.stat().st_mode) == 0o600
            run("provider", "openai", "--ai-model", "fixture-fast", "--base-url", "file:///private/tmp", expected=1)
            run("provider", "openai", "--ai-model", "fixture-fast", "--base-url", base + "?key=secret", expected=1)
            assert saved() == selection and "fixture-only" not in config.read_text()
            selected, notes = enrich()
            assert selected["kind"] == "openai" and selected["configuredModel"] == "fixture-fast"
            assert "Endpoint fixture" in notes and seen[-1]["model"] == "fixture-fast"
            assert "Joe Smith here" in seen[-1]["messages"][0]["content"]
            selected, _ = enrich("--ai", "codex", "--ai-model", "temporary-model")
            assert selected["kind"] == "codex" and selected["configuredModel"] == "temporary-model" and saved() == selection

            # The executable's public meeting-question protocol lets this fixture hold the
            # second chunk until the first one is visible without using a real microphone.
            event = root / "question-input.json"
            event.write_text(json.dumps({"version": 1, "event": "meeting-question", "question": "Who owns the release?",
                                         "transcript": "[00:01] The owner is Priya."}))
            hook = [str(binary.parent / "capture-it-ai"), str(event)]
            hook_env = dict(env, CAPTURE_IT_AI=selection["provider"], CAPTURE_IT_AI_MODEL=selection["model"],
                            CAPTURE_IT_BASE_URL=selection["baseURL"])
            with subprocess.Popen(hook, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=hook_env) as proc:
                prefix = bytearray()
                deadline = time.monotonic() + 5
                try:
                    while b"Answer: Priya" not in prefix:
                        assert select.select([proc.stdout], [], [], max(0, deadline - time.monotonic()))[0], prefix
                        chunk = os.read(proc.stdout.fileno(), 4096)
                        assert chunk, proc.stderr.read()
                        prefix.extend(chunk)
                    assert b"[00:01] The owner is Priya." in prefix and proc.poll() is None
                finally:
                    release.set()
                remaining, errors = proc.communicate(timeout=5)
                assert proc.returncode == 0 and b"Priya owns the release." in prefix + remaining, errors
            assert seen[-1]["stream"] and seen[-1]["model"] == "fixture-fast"
            denied = subprocess.run(hook, env=dict(hook_env, CAPTURE_IT_API_KEY="rejected"), capture_output=True,
                                    text=True, timeout=5)
            assert denied.returncode != 0 and "401" in denied.stderr and not denied.stdout
        finally:
            release.set()
            server.shutdown()
            service.join()
    run("provider", "off")
    assert saved()["provider"] == "off"
    run("enrich", session, "--no-review", expected=1)
