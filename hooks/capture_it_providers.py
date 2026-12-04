"""Shared text-only provider and transcript handling for capture-it AI hooks."""
import json
import math
import unicodedata
import os
from pathlib import Path
import subprocess
import tempfile
from urllib import request
from urllib.parse import urlsplit


def agent_binary(kind):
    """Find an installed CLI without invoking permission-bypass wrappers."""
    explicit = os.environ.get("CAPTURE_IT_AGENT_BIN")
    candidates = [Path(explicit)] if explicit else [Path(p) / kind for p in os.get_exec_path()]
    for path in candidates:
        if not path.is_absolute() or not path.is_file() or not os.access(path, os.X_OK):
            continue
        with path.open("rb") as src:
            header = src.read(8192)
        if header.startswith(b"#!") and b"--dangerously-" in header:
            if explicit:
                raise ValueError("CAPTURE_IT_AGENT_BIN injects permission bypass flags. Select the actual installed AI CLI executable.")
            continue
        return str(path.resolve())
    return None


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise ValueError("Endpoint redirected. Configure its final base URL before sending transcript text.")


def endpoint(prompt, model, stream):
    base = os.environ.get("CAPTURE_IT_BASE_URL", "").rstrip("/")
    url = urlsplit(base)
    if url.scheme not in ("http", "https") or not url.hostname or url.username or url.password or url.query or url.fragment:
        raise ValueError("Supply a valid OpenAI-compatible base URL")
    headers = {"Content-Type": "application/json"}
    if key := os.environ.get("CAPTURE_IT_API_KEY"):
        headers["Authorization"] = "Bearer " + key
    payload = dict(model=model, stream=stream, messages=[dict(role="user", content=prompt)])
    req = request.Request(base + "/chat/completions", json.dumps(payload).encode(), headers)
    with request.build_opener(NoRedirect).open(req, timeout=30 if stream else 300) as response:
        if not stream:
            yield json.load(response)["choices"][0]["message"]["content"]
            return
        finished = False
        for line in response:
            if not line.startswith(b"data:"):
                continue
            data = line[5:].strip()
            if data == b"[DONE]":
                return
            doc = json.loads(data)
            if "error" in doc:
                raise ValueError("Endpoint reported a streaming error")
            for choice in doc.get("choices", []):
                if choice.get("finish_reason") in ("length", "content_filter"):
                    raise ValueError("Endpoint returned an incomplete answer")
                finished |= choice.get("finish_reason") == "stop"
                if chunk := choice.get("delta", {}).get("content"):
                    yield chunk
        if not finished:
            raise ValueError("Endpoint disconnected before completing its response")


def codex_chunks(binary, prompt, model, cwd):
    # A one-turn stdio child uses the installed sign-in and exposes actual text deltas.
    cmd = [binary, "app-server", "--stdio", "--disable", "shell_tool", "--disable", "apps",
           "-c", 'web_search="disabled"', "-c", "project_doc_max_bytes=0", "-c", "mcp_servers={}"]
    with subprocess.Popen(cmd, cwd=cwd, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as proc:
        def send(method, params=None, number=None):
            msg = {"method": method, "params": params or {}}
            if number is not None:
                msg["id"] = number
            proc.stdin.write(json.dumps(msg) + "\n")
            proc.stdin.flush()

        try:
            send("initialize", {"clientInfo": {"name": "capture_it", "title": "capture-it", "version": "1"}}, 1)
            for line in proc.stdout:
                msg = json.loads(line)
                if "error" in msg:
                    raise ValueError("Codex request failed: " + msg["error"]["message"])
                result = msg.get("result", {})
                if msg.get("id") == 1:
                    send("initialized")
                    send("thread/start", dict(model=model, cwd=str(cwd), approvalPolicy="never", sandbox="read-only",
                                              ephemeral=True, baseInstructions="Answer from the supplied meeting text. Never use tools."), 2)
                elif msg.get("id") == 2:
                    params = dict(threadId=result["thread"]["id"], input=[dict(type="text", text=prompt)],
                                  effort="low")
                    if model == "gpt-6.2-sol":
                        params["serviceTier"] = "ultrafast"
                    send("turn/start", params, 3)
                elif msg.get("method") == "item/agentMessage/delta":
                    yield msg["params"]["delta"]
                elif msg.get("method") == "turn/completed":
                    turn = msg["params"]["turn"]
                    if turn["status"] != "completed":
                        raise ValueError("Codex failed: " + str(turn.get("error") or turn["status"]))
                    return
            raise ValueError("Codex closed the stream before finishing")
        finally:
            proc.terminate()


def live_chunks(kind, binary, model, prompt, cwd):
    if kind == "openai":
        yield from endpoint(prompt, model, True)
        return
    if kind == "codex":
        yield from codex_chunks(binary, prompt, model, cwd)
        return
    cmd = [binary, "--model", model, "--disable-slash-commands", "--output-format", "stream-json"]
    if kind == "claude":
        cmd += ["--print", "--tools", "", "--strict-mcp-config", "--no-session-persistence", "--verbose",
                "--include-partial-messages", "--effort", "low"]
    elif kind == "agy":
        cmd += ["--input-format", "stream-json", "--sandbox"]
        prompt = json.dumps({"event": "user", "message": {"content": prompt}}) + "\n"
    else:
        raise ValueError("Unknown AI provider")
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", dir=cwd) as input_file:
        input_file.write(prompt)
        input_file.seek(0)
        proc = subprocess.Popen(cmd, cwd=cwd, stdin=input_file, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    with proc:
        complete = emitted = False
        for line in proc.stdout:
            event = json.loads(line)
            if kind == "claude":
                raw = event.get("event", {}) if event.get("type") == "stream_event" else {}
                delta = raw.get("delta", {})
                chunk = delta.get("text") if delta.get("type") == "text_delta" else None
                if event.get("type") == "result":
                    complete = not event.get("is_error") and event.get("subtype") == "success"
                    if complete and not emitted:
                        chunk = event.get("result")
            else:
                step = event.get("step_update", {})
                chunk = step.get("text_delta") if step.get("step_type") == "agent_response" else None
                if event.get("event") == "result":
                    result = event["result"]
                    complete = result["status"] == "SUCCESS"
                    if not complete:
                        raise ValueError("agy: " + str(result.get("error") or result["status"])[:500])
                    if complete and not emitted:
                        chunk = result.get("response")
            if chunk:
                emitted = True
                yield chunk
        if proc.wait() or not complete:
            raise ValueError(f"{kind} did not complete its answer. Check authentication and model access.")


def fail(message):
    raise ValueError(message)


def clean(value, maximum=4000):
    if not isinstance(value, str) or len(value) > maximum or any(unicodedata.category(c) == "Cc" and c not in "\n\t" for c in value):
        fail("AI response contains invalid text")
    return value.strip()


def object_schema(properties):
    return {"type": "object", "properties": properties, "required": list(properties), "additionalProperties": False}


STRING = {"type": "string"}
STRINGS = {"type": "array", "items": STRING}
EVIDENCE = object_schema({"phraseIndex": {"type": "integer"}, "quote": STRING})


def phrases_for(event, analysis=None):
    source = analysis / "speaker-transcript.jsonl" if analysis else None
    if source is None or not source.exists():
        source = Path(event["segments"]) if event.get("segments") else None
        analysis = None
    rows = []
    if source:
        with source.open() as stream:
            for index, line in enumerate(stream):
                raw = json.loads(line)
                p = raw["phrase"] if analysis else raw
                start, duration = p["start"], p["duration"]
                if not all(isinstance(v, (int, float)) and math.isfinite(v) and v >= 0 for v in [start, duration]):
                    fail("Transcript contains an invalid timestamp")
                rows.append({"index": index, "start": start, "end": start + duration, "text": p["text"],
                             "speakers": raw["speakers"] if analysis else [],
                             "attribution": raw["attribution"] if analysis else "unknown"})
    elif event.get("transcript"):
        # Notes remain possible for old text-only exports, without voice/name guesses.
        for index, text in enumerate(Path(event["transcript"]).read_text().splitlines()):
            rows.append({"index": index, "start": 0, "end": 0, "text": text, "speakers": [], "attribution": "unknown"})
    return rows, source


def batches(rows, limit=40000):
    """Bound each prompt and retain nearby context across boundaries; never truncate."""
    current = []
    size = 0
    for row in rows:
        length = len(json.dumps(row, ensure_ascii=False))
        if length > limit:
            fail("One transcript phrase exceeds the AI prompt limit; split the transcript before enrichment")
        if current and size + length > limit:
            yield current
            current = current[-2:]
            size = sum(len(json.dumps(r, ensure_ascii=False)) for r in current)
            if size + length > limit:
                current = []
                size = 0
        current.append(row)
        size += length
    if current:
        yield current


def cited_phrase(citation, by_index):
    index = citation["phraseIndex"]
    if type(index) is not int or index not in by_index:
        fail("AI cited a phrase outside the supplied transcript chunk")
    quote = clean(citation["quote"])
    row = by_index[index]
    if not quote or quote not in row["text"]:
        fail("AI evidence quote does not occur in its cited phrase")
    return row, quote


def selection():
    kind = os.environ.get("CAPTURE_IT_AI", "codex")
    defaults = {"codex": "gpt-6.2-sol", "claude": "haiku", "agy": "gemini-4-hydrogen-low", "openai": None}
    if kind not in defaults:
        fail("Select codex, claude, agy or openai for AI processing")
    model = os.environ.get("CAPTURE_IT_AI_MODEL") or defaults[kind]
    if not model:
        fail("Configure the model served by the OpenAI-compatible endpoint")
    binary = None if kind == "openai" else agent_binary(kind)
    return kind, binary, model

def structured_response(provider, prompt, schema, workspace):
    """Return a saved-meeting response using only supplied text in a private workspace."""
    kind, binary, model = provider
    if kind == "openai":
        return "".join(endpoint(prompt, model, False))
    if not binary:
        fail(f"AI executable missing. Install/authenticate {kind} or set CAPTURE_IT_AGENT_BIN.")
    if kind == "agy":
        return "".join(live_chunks(kind, binary, model, prompt, workspace))
    if kind == "codex":
        schema_path = workspace / "schema.json"
        schema_path.write_text(json.dumps(schema))
        response = workspace / "response.json"
        response.unlink(missing_ok=True)
        command = [binary, "exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral", "--color", "never",
                   "--output-schema", str(schema_path), "--output-last-message", str(response), "--model", model, "-"]
    else:
        command = [binary, "--print", "--tools", "", "--disable-slash-commands", "--model", model]
    completed = subprocess.run(command, input=prompt, text=True, cwd=workspace, stdout=subprocess.PIPE)
    if completed.returncode:
        fail(f"AI CLI exited {completed.returncode}; original recording retained")
    return response.read_text() if kind == "codex" and response.exists() else completed.stdout
