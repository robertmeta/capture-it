# Capture hooks

The first-party [FluidAudio offline hook](fluid-audio-hook.md) adds anonymous
speaker turns and conservative labels after recording. Its code/model setup is
optional and explicit; it uses the same executable contract described below.

Hooks let a terminal program process the saved audio, or the audio and transcript.
Your hooks are explicit executable files. After `make setup`, the first-party
`capture-it-fluid` installed beside the CLI is selected automatically; use
`--no-fluid` to skip it. The installed `capture-it-ai` follows FluidAudio and uses the selected provider.
Use `--no-ai` to skip it. Arbitrary plugins and agents are never discovered.

```sh
capture-it teams --hook ./examples/hooks/inspect-session.py
capture-it teams --hook ./my-diarizer --hook ./my-notes --hook-timeout 900

# Run again on existing audio without recording or re-transcribing.
capture-it hooks ~/Documents/capture-it/recordings/teams-2026-11-25-01 --hook ./my-notes

# Use the new text after retrying transcription.
capture-it transcribe ~/Documents/capture-it/recordings/teams-2026-11-25-01 --out ./retry-text --hook ./my-notes
capture-it hooks ~/Documents/capture-it/recordings/teams-2026-11-25-01 --transcript ./retry-text --hook ./my-notes
```

Each `--hook` names an executable file, such as a script with a shebang.
Relative paths resolve in the directory where you start capture-it. Arguments
and shell fragments are not accepted in that value; put them inside your script.
`--hook-timeout` defaults to 900 seconds per executable with the installed
FluidAudio helper selected, otherwise 300. The examples need Python 3, which
the core CLI does not. The built-in splitter runs first. If it publishes parts,
each subsequent hook receives the child session and its own output directory.
The source hook result lists the ordered paths in `meetingDirectories`.
FluidAudio runs before notes and custom hooks by default. Explicit placement
selects FluidAudio once at the chosen position. `--no-fluid`
disables automatic selection while retaining explicit hooks.

## Live question hooks

Use `capture-it teams --query-hook /path/to/answer` to handle **?** in the recording terminal. The executable runs when you submit a question. Its first argument is the absolute path of a private UTF-8 JSON file containing the current meeting's transcript through the last finalized line.

```json
{
  "version": 1,
  "event": "meeting-question",
  "question": "Who owns the release?",
  "transcript": "[00:00:09.000] Priya owns the release.\n"
}
```

Write plain UTF-8 answer text to stdout. Flush each chunk to make it visible while work continues. Write a brief error to stderr and exit nonzero if the question fails. The answer limit is 16 KiB. Capture continues during the query and the recording's transcript output stays separate. The hook has 30 seconds to finish. Meeting rotation and shutdown cancel the hook's process group. Capture-it removes the temporary question files after completion. [Built-in providers and settings](ai-enrichment.md#choose-a-provider)

## Post-session handoff

Capture finalizes the audio and finishes its transcription attempt before hooks run.
Hooks run sequentially in the selected order, in their own processes. Neither the agent
nor its output participates in the recording worker queues.

Your executable receives one argument: an absolute path to `input.json`:

```json
{
  "version": 1,
  "event": "session-finished",
  "sessionDirectory": "/absolute/path/to/session",
  "sessionManifest": "/absolute/path/to/session/session.json",
  "audio": "/absolute/path/to/session/recording.m4a",
  "wav": "/absolute/path/to/session/recording.m4a",
  "transcript": "/absolute/path/to/session/transcript.txt",
  "segments": "/absolute/path/to/session/transcript.jsonl",
  "transcriptSummary": "/absolute/path/to/session/transcript.json",
  "transcriptComplete": true,
  "recordingStatus": "complete",
  "transcriptionStatus": "complete",
  "meeting": {
    "title": "Weekly Planning",
    "source": "accessibility-window-title",
    "verified": false,
    "status": "candidate",
    "windowTitle": "Weekly Planning | Microsoft Teams"
  }
}
```

Transcript fields are omitted when their files are absent. Audio-only capture
still invokes hooks with the audio. Partial transcripts can be passed too; inspect
completion fields before deciding what to do. `transcriptionStatus` describes
the original session; when you select a retried transcript, `transcriptComplete`
comes from that transcript's own summary. A failed capture may supply a closed
partial WAV, marked `recordingStatus: failed`. Unclosed or mismatched audio is
rejected.

The optional `meeting` object carries [title evidence](meeting-metadata.md).
An Accessibility title is a window-title candidate, not a verified meeting
subject. `--title` supplies an explicit title. Older sessions may have no meeting
object; no title or participant identity should be invented in that case.

The same handoff includes environment variables:

| Variable | Value |
| --- | --- |
| `CAPTURE_IT_EVENT` | Absolute `input.json` path, also passed as argument 1 |
| `CAPTURE_IT_SESSION` | Session directory |
| `CAPTURE_IT_AUDIO` | Saved M4A or WAV path |
| `CAPTURE_IT_WAV` | Compatibility alias for the same audio path |
| `CAPTURE_IT_TRANSCRIPT` | Text path, or an empty string |
| `CAPTURE_IT_HOOK_OUTPUT` | Private output directory for this executable |

Stdin is `/dev/null`; hooks should use non-interactive modes. The working
directory and other environment variables are inherited from your terminal.
Use the supplied absolute paths rather than depending on the current directory.

## Outputs and failures

Each invocation gets a new directory, so re-running hooks preserves earlier runs:

```text
SESSION/hooks/UUID/
  input.json
  result.json
  001/
    stdout.log
    stderr.log
    ...your derived files...
  002/
    ...
```

`result.json` records each executable, status, exit code or termination signal,
duration and output directory. Statuses are `complete`, `failed`, `timed-out`,
`interrupted` and `skipped`. A failed or timed-out hook does not prevent the next
hook from running. Interrupting cancels the current process group and skips the
remaining hooks. Background descendants are stopped when the hook exits too;
hooks must finish their work before returning and must not detach services.
Later hooks can read `result.json` beside their input JSON to find earlier
hooks' statuses and output directories. The input artifact paths stay unchanged.

First Ctrl-C during recording saves audio and finishes text, then runs the hooks.
In a foreground interactive recording, `q` starts the same graceful stop without
Enter. Repeated `q` never cancels transcription or hooks; Escape does nothing.
Another Ctrl-C skips or cancels hooks. During automatic shutdown, or the standalone
`hooks` command, Ctrl-C cancels remaining work immediately. Audio closure still
takes priority. Hook output stays in its logs; transcript stdout remains clean.
Hook failure or cancellation yields exit 2 when audio succeeded; recording failure
keeps exit 1. The original capture and transcript remain available for a retry.

Hooks run as your normal user and can access your files. Use hooks you trust and
write derived work into `CAPTURE_IT_HOOK_OUTPUT`. This is a process boundary,
not a sandbox or a guarantee against a hook intentionally changing its inputs.

## AI enrichment

The installed [AI enrichment hook](ai-enrichment.md) produces validated speaker
suggestions and notes, then foreground review can confirm and enroll a voice.
Use `capture-it provider` to inspect the saved selection and `--no-ai` to skip automatic AI processing.

## Terminal AI example

The sample hook uses the selected CLI or OpenAI-compatible endpoint and writes `notes.md` to its private hook output directory. Run it from a checkout containing its sibling provider module. [Agent notes example](../examples/hooks/agent-notes.py)

```sh
capture-it provider claude
capture-it teams --hook ./examples/hooks/agent-notes.py --hook-timeout 900
```

To give this explicit hook a different provider, set `CAPTURE_IT_AGENT`. Use `CAPTURE_IT_AGENT_BIN` for an executable override with a CLI provider. The selected provider receives transcript text and may incur charges.

For an audio-only pipeline, write a hook that invokes your chosen audio analysis
tool using `CAPTURE_IT_AUDIO`. For combined processing, use both that file and the
transcript. See [speaker attribution](speaker-attribution.md) for the distinction
between anonymous speakers and people's names.


The `audio` field and `CAPTURE_IT_AUDIO` environment variable identify the
saved audio file. Version-1 `wav` and `CAPTURE_IT_WAV` also carry this same
path for existing consumers. The filename extension may be `.m4a` or `.wav`.
Use the file extension or decoder metadata to determine its format. Imported
sessions can contain mono or stereo audio at the source sample rate.
