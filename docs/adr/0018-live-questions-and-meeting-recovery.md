# 0018. Ask live questions and recover missed meeting splits

- Status: Accepted
- Date: 2026-12-04

## Context

A participant needs an answer before the call moves on. The terminal takes one
question at a time. At submission it records the byte offset of the last
published transcript line and the current meeting’s file. A background hook
reads this prefix, checks the provider’s supporting quote and streams the
answer into the recording controls. Rotation and shutdown cancel the process
group. Keyboard handling and speech publication can continue independently.

## Provider selection

A capture home stores one provider selection for live and saved processing.
A per-command setting overrides it. Codex, Claude and agy use their native
CLIs. OpenAI-compatible servers use Chat Completions with the model and URL
the user supplied. The saved config holds no API key.

## Missed splits

Post-meeting enrichment can propose boundaries with a quoted close and a
separately quoted opening. A complete timestamped transcript and complete audio
are required. The application checks the evidence and converts each opening
time to a frame offset. It stages all derived sessions before publishing the
set under the original meeting. Each derived session can be played or processed
independently. The original audio and transcript remain the recovery source.
