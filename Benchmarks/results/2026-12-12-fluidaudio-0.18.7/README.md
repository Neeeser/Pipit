# FluidAudio 0.18.7 against 0.18.2

Run on an Apple M5 Max with 48 GB on 2026-12-12, at commit `cd8e0e4` with the
version bump in `provenance.json`: FluidAudio pinned at 0.18.7, and the backend
identifiers and install receipts that name the package version moved from
`0.18.2` to `0.18.7`. The 0.18.2 runs used the same commit before the bump, on
the same Mac, earlier the same day.

## Question

FluidAudio 0.18.3 to 0.18.7 change code Pipit runs: Parakeet long-form
transcription (seam-gap repair at window edges and file ends, FluidAudio
PR 1256), Parakeet Unified's last encoder frame (PR 1226), and the offline
diarizer's clustering (the AHC dendrogram cut per subtree, PR 1224; the VBx
PLDA scale applied once, PR 1251; clusters trained only on embeddings with
20% clean speech, PR 1252). Does the bump change Pipit's accuracy or speed?

In short: through the pipeline, mean tcpWER is about a quarter of a point
better on both suites, and the offline diarizer alone scores about 2 points of
tcpWER better. On `calls`, speaker timing (DER and attribution) is slightly
worse, concentrated in six cases. Parakeet alone is 48% slower, all of it from PR 1256; through the
whole pipeline that is 1% to 5% more processing time.

## How it ran

- Whole pipeline: `pipit-eval bench --suite deciding` and `--suite calls`,
  `--engine parakeet`, once with `--diarizer local` (what the app runs:
  Nemotron 3 Diarization, with the offline diarizer when Nemotron is missing
  or fails) and once with `--diarizer vbx` (the offline diarizer alone, which
  the app also runs when the person types a speaker count). FluidAudio's
  Nemotron and LS-EEND code is the same in both versions, so the clustering
  fixes show up only in the `vbx` rows. One run per configuration.
- Parakeet alone: `Benchmarks/engines/run_pipit_engine.py parakeet` on the 11
  engine tracks of
  [the 2026-11-22 run](../2026-11-22-engines-and-synthetic-pilot/README.md),
  scored with `Benchmarks/engines/score.py`.
- Speed: both builds back to back, alternating, on the same Mac
  (`speed-runs.json`). To find where the time went, a second worktree was
  built against each FluidAudio release from 0.18.3 to 0.18.6 and against
  single commits inside 0.18.7, and timed the same way.

The 0.18.2 runs reproduce the earlier records: 47.7% mean tcpWER on
`deciding` and 28.1% on `calls`, as in
[the Cohere records](../2026-12-07-cohere-transcribe-2-native/README.md), and
Parakeet's transcripts of the 11 engine tracks are identical, word for word,
to the ones stored on 2026-12-07. The 74 pipeline inputs match that record's
checksums.

## Whole pipeline

Means over the cases. tcpWER, filler-free WER and DER are lower-better;
attribution is higher-better. "Cases better / worse" counts the cases where
0.18.7's tcpWER is lower, and where it is higher.

| Suite and diarizer | tcpWER 0.18.2 | tcpWER 0.18.7 | Cases better / worse | Filler-free WER | DER | Attribution |
| --- | ---: | ---: | ---: | --- | --- | --- |
| `deciding`, `local`, 14 cases | 47.68% | 47.44% | 10 / 3 | 40.58% → 39.91% | 35.40% → 34.87% | 90.46% → 90.98% |
| `calls`, `local`, 30 cases | 28.10% | 27.88% | 19 / 9 | 33.45% → 33.60% | 28.95% → 29.26% | 87.81% → 87.46% |
| `deciding`, `vbx`, 14 cases | 62.10% | 59.90% | 12 / 2 | 40.58% → 39.91% | 37.74% → 38.21% | 81.23% → 82.86% |
| `calls`, `vbx`, 30 cases | 39.30% | 37.12% | 29 / 1 | 33.34% → 33.62% | 31.01% → 31.39% | 84.78% → 84.97% |

- Repeated 8-word passages did not change: 7 over `deciding` and 42 over
  `calls` in every configuration.
- On `calls`, the local person's lost words went from 9.89 to 9.79 a minute
  with `local` and from 10.08 to 9.96 with `vbx`. Remote words labelled as the
  local person stayed under 0.2 a minute.
- The largest `vbx` gains were on `MTG_32102` (85.4% to 74.3%), `Bed016`
  (86.6% to 79.8%) and the six-minute `EN2002b` calls (about 53% to 46%). The
  largest loss was on `MTG_32093` (72.0% to 75.5%).
- With `vbx`, tcpWER fell while DER rose slightly: the clusters cover about the
  same speech, and the gain is in which words go to which speaker.
- Six `calls` cases with `local` move past the baseline gate's limits (DER up
  more than 2 points or attribution down more than 1), while their tcpWER
  stays the same or improves. The largest is `IS1009c-laptop-far-end-late`:
  DER 20.9% to 30.1%, almost all of it false alarm (18.0% to 27.4%), and
  attribution 89.3% to 82.5%. The `EN2002d` cases lose up to 6 points of
  attribution (`EN2002d-headphones` 76.4% to 70.4%, `EN2002d-laptop-strong`
  89.9% to 84.6%). The same cases move the same way with `vbx`. FluidAudio's
  Nemotron code did not change, so the likely cause is the words PR 1256
  recovers (4 to 14 more per case here) stretching speaker turns over
  silences; that was not tested.

## Parakeet alone

Word error on the 11 engine tracks, pooled by track type, from `score.py`.

| Track type | 0.18.2 | 0.18.7 | Deleted words |
| --- | ---: | ---: | --- |
| AMI call audio (4 tracks) | 28.8% | 28.1% | 21.1% → 20.1% |
| AMI local microphone (4) | 14.2% | 14.5% | 6.2% → 6.1% |
| Synthetic call audio (1) | 8.8% | 8.8% | 5.6% → 5.6% |
| Synthetic in person (1) | 10.3% | 10.0% | 6.5% → 6.2% |
| Synthetic local microphone (1) | 2.8% | 2.8% | 0.1% → 0.1% |

On the AMI call-audio tracks 0.18.7 writes 4 to 19 more words a track, from
the seam-gap repair putting back speech the windows dropped.

## Speed

`pipit-eval asr --engine parakeet` over all 11 tracks (105 minutes) in one
process, model load included:

| Build | Seconds | Runs |
| --- | ---: | ---: |
| 0.18.2 | 29.8 to 31.0 | 5 |
| 0.18.3, 0.18.4, 0.18.5, 0.18.6 | 29.0 to 29.8 | 2 each |
| 0.18.7 at `d7074337`, the commit before PR 1256 | 29.7 to 29.9 | 2 |
| 0.18.7 at `d2d7800b`, PR 1256 | 44.3 | 1 |
| 0.18.7 | 44.0 to 45.1 | 5 |

The whole slowdown arrives with PR 1256. It probes the span after the last
word, probes gaps of 1.5 s or more that end in a punctuation mark, and tries
two more windows when every placement of a gap's probe decodes nothing. Its
author measured 2% more time on 5.8 hours of read speech. Meeting tracks have
many long gaps, since a remote track is silent while the local person talks,
and here it costs 48%. On one six-minute track the time went from 2.4 s to
4.0 s.

The builds at `d7074337` and `d2d7800b` and the 0.18.7 release also kept their
text (`engine-transcripts.json.gz`, `batchText`), scored the same way from one
batch call. PR 1256 alone moved AMI call audio from 29.1% to 28.5%, the AMI
local microphone from 14.7% to 15.0% and synthetic in-person audio from 10.3%
to 10.0%, so on these tracks its effect on accuracy is small and mixed. These
batch figures differ from the per-track table above by up to 0.4 points,
because each track there ran in its own process; compare them only with each
other.

Parakeet is a small part of the pipeline's time. The 30-minute
`IS1009c-laptop-meet` call took 139.0 s and 143.8 s on 0.18.2 against 140.9 s
and 145.8 s on 0.18.7, with tcpWER 15.89% and 15.76%. All of `deciding` took 95 s on
0.18.2 and 100 s on 0.18.7. The `calls` suite run took 1,691 s against
2,041 s, but two of its 30-minute cases took 2.3 times as long there and not
when rerun alone, so most of that difference was other load on the Mac.

## What it decided

Bump to 0.18.7. Through the pipeline, mean tcpWER improves slightly on both
suites. The offline diarizer, which handles typed speaker counts and Nemotron
failures, scores about 2 points better. Against that, speaker timing is worse
on six `calls` cases, and transcription takes about 1.6 s more per six minutes
of track.

## Limits

- One run per configuration through the pipeline, so repeat noise was not
  measured. The tcpWER changes in the `local` rows, about a quarter of a
  point, are inside the 3.5-point single-case noise the pilot measured. Their
  direction is the same on both suites; their size is not established.
- The live transcript was not measured. The app's live engine runs Parakeet
  on short phrases, which take the single-window path that PR 1256 does not
  touch. Parakeet Unified (PR 1226) is a `pipit-eval` candidate only and was
  not measured either.
- The commit-by-commit timing covers the 0.18.7 commits up to PR 1256 that
  touch Parakeet's batch path. `d2d7800b` has one run because the second was
  stopped early.
- Existing installs: the offline diarizer's receipt is judged by the whole
  revision, so a receipt written under 0.18.2 goes through the one-time
  adoption check on first load, which allows the network. FluidAudio pins the
  same diarizer repository revision in both versions, and 0.18.2 already
  tagged the folder with it, so the check should find every file in place and
  load without downloading; that was read from the code, not run against an
  old install. The
  voice-profile embedding identifier stays
  `fluidaudio-offline-diarizer-0.15.6-256`.

## Files

| File | Contents |
| --- | --- |
| `pipeline-<suite>[-vbx]-<version>.json` | `pipit-eval bench` rows for each suite, diarizer and FluidAudio version |
| `engine-scores.json` | `score.py` rows per track for each version |
| `engine-transcripts.json.gz` | `perTrack`: each version's Parakeet words per engine track; `batchText`: the text of the commit-by-commit builds |
| `speed-runs.json` | Every timing above, with the pin each per-build run resolved |
| `provenance.json` | Commit, the bump's diff, machine, package versions, the run scripts' checksums, and a SHA-256 for each engine track and pipeline input |
