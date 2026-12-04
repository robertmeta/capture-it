# Detect missed meetings before speaker identification

- Status: Accepted
- Date: 2026-12-04

A recording can span several calls when the operator misses the new-meeting key.
Running speaker analysis on the combined source mixes unrelated participants
and makes each call harder to review.

Run the dedicated `capture-it-split` hook on the finalized source transcript.
The core checks internal transcript gaps of at least five minutes against the
local audio on every channel. The configured provider uses those durations and
transcript evidence to identify transitions. Timing-only mode accepts qualifying
gaps directly. Audio and voice fingerprints stay local to these operations.

Validate cuts against the source transcript and publish all derived meetings
together. Preserve the original recording. Run the remaining hooks and speaker
review on the resulting meetings in order. On a detector failure, process the
original and report a partial result. Reuse a previously published set when the
source matches. An explicit speaker run targets its own session. Operators can
select the original with `--no-split`.
