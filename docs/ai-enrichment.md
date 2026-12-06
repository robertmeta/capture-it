# AI enrichment and speaker suggestions

## Choose a provider

On the first interactive recording or enrichment run, capture-it asks which provider to use. The same selection answers live questions and processes each saved meeting. Both operations send transcript text. Audio capture, transcription and FluidAudio speaker labeling run locally.

To change the saved choice or see it from another terminal, use:

```sh
capture-it provider claude
capture-it provider
capture-it provider openai --base-url http://127.0.0.1:8080/v1 --ai-model YOUR_SERVED_MODEL
capture-it provider off
```

| Provider | Default model | Live questions |
| --- | --- | --- |
| `codex` | `gpt-6.2-sol` | Low reasoning effort, ultrafast tier for the default model |
| `claude` | `haiku` | Low effort |
| `agy` | `gemini-4-hydrogen-low` | Low reasoning model |
| `openai` | Supply `--ai-model` | Uses the endpoint's streaming Chat Completions API |
| `off` | — | Disables the built-in AI |

Haiku targets low-latency questions, and Google positions Hydrogen for rapid everyday execution. You can override either choice with `--ai-model`. [Claude model guide](https://platform.claude.com/docs/en/about-claude/models/choosing-a-model) · [Google Antigravity model guide](https://antigravity.google/blog/gemini-4-neon-in-google-antigravity/)

`make install` installs the Python 3 helper beside capture-it. For a CLI provider, install and authenticate its CLI. `CAPTURE_IT_AGENT_BIN=/absolute/path/to/executable` selects a specific binary. The resolver skips wrappers that inject permission-bypass flags. For an OpenAI-compatible provider, supply its base URL, including any required `/v1` prefix. The helper appends `/chat/completions`. Set `CAPTURE_IT_API_KEY` in the environment when the server requires bearer authentication.

The private `config.json` in the capture home stores the provider, model override and endpoint URL. The default home is `~/Documents/capture-it`. Use `--home` or `CAPTURE_IT_HOME` to choose a different one. A noninteractive invocation with no choice configured uses Codex. Command options override environment settings, which override the saved choice. In particular, `--ai`, `--ai-model` and `--base-url` apply to one invocation. The corresponding environment variables are `CAPTURE_IT_AI`, `CAPTURE_IT_AI_MODEL` and `CAPTURE_IT_BASE_URL`.

```sh
capture-it teams --ai agy
capture-it teams --no-ai
CAPTURE_IT_AI=claude capture-it enrich ./my-call --no-review
```

## Questions during a meeting

Press **?** in the recording terminal, type a question and press **Enter**. **Esc** cancels the draft. The provider gets the question and the current meeting's finalized transcript lines as of submission. Speech recognition can lag behind what you just heard. If the transcript is still empty, wait for its first line and ask again.

The built-in hook checks the provider's supporting quote against the transcript, shows the timestamped passage and displays the answer as text arrives. It reports when the transcript does not establish an answer. Questions run one at a time, with a 30-second timeout. Starting the next meeting or stopping recording cancels an outstanding question. You can supply your own executable with `--query-hook`. [Live question hook format](hooks.md#live-question-hooks)

## Recover a missed meeting boundary

After saving a complete recording and timestamped transcript, `capture-it-split` runs
before speaker identification. It looks for distinct calls even if they follow each
other immediately. Capture-it also checks gaps of **five minutes or more** between
phrases against every audio channel locally. When at least 95% of the gap is quiet
(about −46 dBFS or lower in one-second windows), the splitter gives the provider
the duration as evidence. A fresh conversation after silence can qualify without
a formal goodbye. Speech that resumes the prior discussion after a break can stay
together. Each proposed cut must cite actual phrases on both sides.

For a timing-only split, run:

```sh
capture-it hooks SESSION --split-on-silence --no-ai
```

Timing-only mode cuts at the first phrase after each qualifying internal gap,
including breaks in one meeting. Leading and trailing silence produce no cuts.
`--no-ai` also turns off AI notes. `--no-split` processes the combined session.

Open `SESSION/meetings/01`, `02`, and the following numbered folders for the
recovered recordings. Each contains playable audio, a manifest and a transcript
timed from the start of that part. `split-source.json` records the original frame
range. Speaker identification, notes, custom hooks and review use each part
individually. Retrying reuses the saved parts when the source matches.
`enrich` can detect boundaries and generate notes using each part's existing
speaker analysis. `--run` targets the specific analysis you selected.

## Saved recordings

Enrich an existing meeting without repeating transcription or FluidAudio:

```sh
capture-it enrich ~/Documents/capture-it/recordings/teams-slack-2026-11-25-01
capture-it enrich ./my-call --run UUID/001 --no-review
capture-it speakers ./my-call --run UUID/001
```

`enrich` reuses the unique completed speaker analysis. If there are several, it
lists the choices and requires `--run`. With no analysis, it produces notes from
the saved transcript and no speaker-name suggestions. To regenerate speech or
diarization first, use `transcribe` or `hooks`. `hooks --transcript DIRECTORY`
can analyze a replacement transcript before enrichment. Merely upgrading does
not process existing recordings.

## Review and memory

Press **n** while recording to start the next meeting and process the previous
one in the background. Press **q** to save and finish. After processing, a
foreground terminal reviews unmatched voices in each meeting. Each suggestion
shows the proposed name, confidence, reason and exact timestamped quotations.
Multiple candidates remain separate suggestions. A mentioned name is only a
clue; it does not establish that the person speaking has that name.

- Type `:replay` to hear the current sample again while deciding.
- Type `:accept 1` to confirm suggestion 1. `:accept` also works for a sole suggestion.
- Type a name to replace a proposal.
- Type `:reject` to dismiss the displayed proposals, then name or skip the voice.
- Press Enter to skip, or use `:quit` / Ctrl-C to finish and resume later.

Confirmation assigns the name to every turn with that speaker ID in the selected
analysis. The derived text transcript is regenerated. Up to three isolated
2–8 second voice clips and their local embeddings are saved for future matches.
Without two seconds of isolated speech, assignment still applies to this
recording and the CLI explains why enrollment was unavailable. Confirming the
same person in another recording adds more examples. AI suggestions never enroll
voices or replace confirmed identities automatically. Voice matches also do not
enroll more samples automatically.

The original transcript and audio remain intact. JSONL retains anonymous speaker
IDs and the original phrases; `speaker-identities.json` maps IDs to confirmed or
voice-matched names. Rejections persist for that exact suggestion and analysis.
`--no-review` keeps processing and skips prompts. A noninteractive invocation
always leaves review for later.

## Artifacts and hooks

AI enrichment uses the existing sequential executable-hook contract. It follows
FluidAudio and precedes ordinary explicit hooks, which can consume its results.
It writes to its own `SESSION/hooks/UUID/NNN/` output directory:

| File | Contents |
| --- | --- |
| `speaker-suggestions.jsonl` | Unconfirmed names, stable suggestion IDs, analysis run, confidence, reasons, evidence and agent/model provenance |
| `meeting-notes.json` | Structured note parts with proposed titles, summaries, decisions, action items and questions |
| `notes.md` | Proposed meeting title, summary, decisions, action items and open questions |
| `response-NNNN.json` | Each AI response, including a malformed response when validation fails |
| `enrichment.json` | Completion marker, selected analysis, configured agent/model, timestamp, source hash and counts |

Long transcripts are processed in chunks of up to 40,000 serialized characters
with nearby phrase overlap. Notes are retained by part rather than making a
second whole-meeting request. A single oversized phrase fails explicitly. Names
must occur as complete word sequences in the cited quotations; punctuation in
email addresses or hyphenated names is treated as a separator. The quotations
themselves must match exactly, and evidence must include a phrase
unambiguously attributed to the proposed voice. These checks establish evidence
provenance; the human reviewer still decides whether the inference is correct.
Only completed hook results with matching analysis and transcript hashes are
offered during review. Old, partial and stale outputs are preserved but ignored.

For saved-session enrichment, Codex runs in ephemeral, read-only mode from a temporary directory
with a JSON output schema. Claude and agy run in noninteractive mode, and an
OpenAI-compatible endpoint receives a Chat Completions request.
Transcript text is quoted as untrusted data and never interpreted as commands.
The ordinary hook timeout and process-group cancellation cover the AI and its
children. These are trusted executables, not a filesystem sandbox for arbitrary
hooks. Your AI CLI's provider, authentication and configuration still apply.

Find completed output paths through `hooks/*/result.json` before using them in
automation. For example, with `AI_OUTPUT` set to one completed output directory:

```sh
jq -s 'group_by(.speaker) | map({speaker: .[0].speaker, names: map(.name) | unique})' \
  "$AI_OUTPUT/speaker-suggestions.jsonl"
jq -c 'select(.confidence == "high") | {speaker, name, evidence}' \
  "$AI_OUTPUT/speaker-suggestions.jsonl"
```

`make verify` exercises provider selection, saved notes and streaming responses
with local CLI and HTTP fixtures. After building the FluidAudio helper, `make test-ai` exercises
real local diarization, M4A review, rejection, confirmation, persistence,
enrollment and future matching with synthetic voices. Provider inference and
authentication are separate from these fixture checks.
