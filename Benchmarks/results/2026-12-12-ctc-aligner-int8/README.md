# The timing aligner at 8 bits

Run on an Apple M5 Max with 48 GB on 2026-12-12, at the commit in
`provenance.json` with FluidAudio 0.18.7 and Canary 1B v2 at 4 bits.

## Question

Pipit gives word timings to text-only transcripts with a forced aligner,
Parakeet CTC 0.6B through FluidAudio (`CtcTranscriptAligner`,
`LocalModelUnit.ctcAligner`). When this ran, the cloud model `gpt-transcribe`
went through it; since PR 283 the app no longer offers that model, so the
aligner runs for a text-only cloud model typed under Custom and, in
`pipit-eval`, for the benchmark-only engines Canary and Cohere 03-2026.
FluidAudio downloads the full-precision encoder, 2,262 MiB. The same
repository also holds `AudioEncoder_int8.mlmodelc`, 571 MiB. Does the 8-bit
encoder time words, and attribute them to speakers, as well as the
full-precision one?

In short: almost. The two builds place 91% to 94% of words within 5 ms of each
other, and their timing error against the reference is the same. Through the
whole pipeline with Canary, the 8-bit build scores 0.21 points worse tcpWER on
average (worse on 7 of 10 cases) and 0.07 points better attribution. Its first
load takes less than half the time with 1.7 GB less peak memory; later loads
take the same time and memory as the full-precision build.

A larger problem turned up in both builds: on five-minute pieces, the length a
text-only cloud transcript is aligned in, 17.8% of words land more than five
seconds from where they were said. On 13-second pieces it is 0.7%. See
[Long pieces](#long-pieces).

## The two builds

| | Full precision | 8-bit |
| --- | --- | --- |
| Encoder | `AudioEncoder.mlmodelc`, 2,262 MiB | `AudioEncoder_int8.mlmodelc`, 571 MiB |
| Mel front end | `MelSpectrogram.mlmodelc`, 1.6 MiB | `MelSpectrogram_int8.mlmodelc`, 1.6 MiB |
| Aligner folder on disk | 2.2 GB | 573 MB |

The 8-bit encoder stores its weights as int8 and turns them back into floats
with 295 `constexpr_affine_dequantize` operations when it loads. Its inputs,
outputs and float32 activations match the full-precision encoder's. The two
mel front ends are the same program; only their compiled metadata differs.
Both builds came from `pipit-ai/parakeet-ctc-0.6b-coreml` at revision
`a0095bb4`, a byte-for-byte copy of `FluidInference/parakeet-ctc-0.6b-coreml`.
`provenance.json` records a SHA-256 of each build's weights and programs.

## How it ran

FluidAudio 0.18.7 loads only `AudioEncoder.mlmodelc` and
`MelSpectrogram.mlmodelc` from the aligner folder and has no option for the
8-bit files. No app code changed for this run. Each build got its own
Application Support folder: the 8-bit files sat under the full-precision names
in the 8-bit folder, beside copies of the other installed units and a
`units.json` that records them. Every command took `--support <folder>`.

- Aligner alone: `Benchmarks/engines/align_tracks.py` on the 11 engine tracks
  of [the 2026-11-22 run](../2026-11-22-engines-and-synthetic-pilot/README.md)
  (105 minutes; the same audio as the earlier runs, by checksum). It cuts each
  track at the widest pause near each mark and runs `pipit-eval align` on every
  piece in its own process. Three inputs:
  - the reference words in five-minute pieces, the length a text-only cloud
    transcript is aligned in (`LocalAlignmentTuning.chunkSeconds`)
  - the reference words in 13-second pieces, which fit in one model window,
    as Canary's 15-second chunks do
  - Parakeet's own transcript of each track in five-minute pieces, so the
    aligner also meets recognition errors
- Word timing scored with `Benchmarks/engines/score_timing.py`: the start of
  each word against the reference word with the same text
  (`aligner-timing.json`). The aligned words are in `aligner-words.json.gz`
  and each piece's time and memory in `aligner-runs.json`.
- Whole pipeline: `pipit-eval bench --suite deciding --engine canary
  --diarizer local`, once per build, and the full-precision build a second
  time to measure repeat noise. Canary is the local engine that takes the
  aligned path without paid API calls.
- Load: `pipit-eval align` on a 30-second clip from a fresh copy of the model
  folder, which makes Core ML compile it again, then a second time from the
  same copy, three times per build (`load-runs.txt`). Peak memory is the
  process's maximum resident size from `/usr/bin/time -l`.

## Aligner alone

Start time of each word against the reference. 12,618 reference words; the
rows for Parakeet's text pair 10,471 words by text.

| Text and piece length | Build | Median error | Within 0.25 s | Within 0.5 s | Over 5 s |
| --- | --- | ---: | ---: | ---: | ---: |
| Reference, 5 min | full | 1.06 s | 16.3% | 29.8% | 17.8% |
| Reference, 5 min | 8-bit | 1.04 s | 17.0% | 30.6% | 17.7% |
| Reference, 13 s | full | 0.39 s | 36.2% | 58.2% | 0.7% |
| Reference, 13 s | 8-bit | 0.39 s | 36.1% | 58.5% | 0.7% |
| Parakeet's text, 5 min | full | 1.04 s | 16.8% | 30.8% | |
| Parakeet's text, 5 min | 8-bit | 1.06 s | 16.8% | 30.4% | |
| Parakeet's own timings | | 0.17 s | 61.5% | 80.1% | |

The two builds against each other, same words in the same order:

| Text and piece length | Within 5 ms of the other build | 95th percentile | Over 0.5 s apart |
| --- | ---: | ---: | ---: |
| Reference, 5 min | 90.9% | 0.24 s | 3.9% |
| Reference, 13 s | 94.3% | 0.06 s | 1.8% |
| Parakeet's text, 5 min | 88.6% | 1.12 s | 6.3% |

Where the two builds disagree by more than half a second, both are usually far
from the reference: the five-minute alignments that go wrong go wrong in both
builds, in slightly different places.

Speed and memory per piece, model load included:

| Pieces | Build | Audio | Processing | Peak memory |
| --- | --- | ---: | ---: | ---: |
| 28 of 5 min, reference | full | 6,317 s | 93.2 s | 2.37 GiB |
| 28 of 5 min, reference | 8-bit | 6,317 s | 87.8 s | 2.37 GiB |
| 28 of 5 min, Parakeet's text | full | 6,317 s | 88.5 s | 2.37 GiB |
| 28 of 5 min, Parakeet's text | 8-bit | 6,317 s | 88.4 s | 2.37 GiB |
| 422 of 13 s, reference | full | 5,530 s | 171.0 s | 2.33 GiB |
| 422 of 13 s, reference | 8-bit | 5,530 s | 182.9 s | 2.33 GiB |

The 13-second pieces cover less audio because pieces with no reference words
were skipped. Alignment speed is the same for both builds within the spread of
these runs.

## Load

| Build | First load from a new folder | Later loads | Peak memory, first load | Peak memory, later |
| --- | ---: | ---: | ---: | ---: |
| full | 7.2 s, 7.4 s, 7.7 s | 0.7 s | 4.8 GB | 2.5 GB |
| 8-bit | 2.8 s, 3.3 s, 3.3 s | 0.7 s to 0.8 s | 3.1 GB | 2.5 GB |

The first load is the Core ML compile, paid once per installed copy. After
that the two builds take the same time and the same memory, which suggests
Core ML keeps the 8-bit weights as floats once loaded; that was not checked
further.

## Whole pipeline

`deciding` with Canary and `--diarizer local`. Canary returned no text for a
chunk of `IS1009c`, `Btr001`, `MTG_32046` and `MTG_32093` in every run, before
the aligner runs, so those four cases failed and the table covers the other
10. The second full-precision run matched the first on every score of every
case, so the pipeline is deterministic here and every difference below comes
from the encoder.

| Case | tcpWER full | tcpWER 8-bit | Attribution full | Attribution 8-bit | DER full | DER 8-bit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `Bed016` | 83.31% | 83.73% | 83.52% | 83.52% | 60.09% | 62.52% |
| `Bmr019` | 87.98% | 87.93% | 84.03% | 84.03% | 53.20% | 53.17% |
| `Bsr001` | 81.88% | 81.73% | 77.46% | 78.17% | 36.07% | 37.01% |
| `EN2002a` | 63.40% | 63.77% | 95.69% | 95.54% | 33.85% | 34.72% |
| `EN2002b` | 68.19% | 68.35% | 95.31% | 95.31% | 46.17% | 46.51% |
| `EN2002d` | 70.46% | 71.28% | 94.76% | 94.76% | 46.58% | 47.04% |
| `IS1009a` | 43.16% | 43.08% | 97.81% | 97.56% | 17.66% | 17.64% |
| `MTG_32000` | 60.14% | 60.48% | 94.39% | 95.41% | 19.53% | 18.56% |
| `MTG_32052` | 69.52% | 69.65% | 95.90% | 95.73% | 28.72% | 28.53% |
| `MTG_32102` | 75.90% | 76.04% | 90.08% | 89.67% | 33.95% | 34.23% |
| Mean | 70.39% | 70.60% | 90.90% | 90.97% | 37.58% | 37.99% |

- tcpWER is worse on 7 cases and better on 3; the largest change is
  `EN2002d`, 0.82 points. Filler-free WER moves 0.06 points on average: the
  assembler removes duplicate words across chunk overlaps by their times, so
  timing changes reach the text a little.
- Attribution is better on 2 cases, worse on 4 and the same on 4.
- DER rises 0.41 points on average, most of it on `Bed016` (2.4 points).
- Repeated 8-word passages: 246 against 247.
- The suite took 1,203 s on the full-precision build and 1,220 s on the 8-bit
  one; the full-precision rerun took 1,043 s, so processing time here moved
  more with other load on the Mac than with the build.

Canary's chunks are 15 seconds long, so this measures the aligner on short
pieces only.

## Long pieces

On five-minute pieces both builds misplace whole stretches. Aligning the
reference text itself, the median error over 30-second spans of one six-minute
track runs from 21 s early to 59 s late, and over all tracks 17.8% of words
are more than five seconds off. On 13-second pieces of the same audio 0.7%
are. FluidAudio runs audio longer than one 15-second model window through
overlapping windows whose outputs it averages and joins
(`CtcKeywordSpotter.computeLogProbsChunked`), and Pipit then forces the whole
piece's text through the joined output in one pass. Which of the two causes
the error was not established.

This is the path a text-only cloud model takes in the app, `gpt-transcribe`
until PR 283 and a custom one now, so its speaker attribution may suffer from
it. That was not measured through the pipeline, which would need paid API
calls, and it is the same in both builds.

## What it decided

The 8-bit encoder is close enough to use. Against the full-precision encoder
it costs 0.2 points of tcpWER on the aligned path, leaves attribution the
same, and saves 1,690 MiB of download and disk and about 4 seconds on the
first load. Since PR 283 the app downloads the aligner only for a text-only
custom cloud model, so the saving falls mostly on `pipit-eval` runs of the
text-only engines and on that one configuration, and the aligner's speed and
memory after the first load do not change. The five-minute misalignment
costs far more than the precision does, and the two builds agree more closely
on short pieces, so a fix that aligns in shorter pieces would not change this
conclusion.

A switch needs a loader on Pipit's side, since neither FluidAudio 0.18.7 nor
its `main` branch offers an 8-bit option for this model. Pipit already fetches
the aligner from its own copy (`LocalSpeechStack.modelMirrors`), so the install
can fetch
`AudioEncoder_int8.mlmodelc` and `MelSpectrogram_int8.mlmodelc` with the
tokenizer and vocabulary files and store them under the full-precision names,
as this run did; `CtcModels.loadDirect` then loads them unchanged. The unit's
`LocalSpeechStack.modelIdentity` would need a new name, so that an existing
full-precision install reads as outdated and is replaced, and
`approximateAlignerBytes` and `scripts/check-offline.sh` would need checking
against the new files.

## Limits

- One run per build through the pipeline. The pipeline was deterministic
  across two full-precision runs, so these differences are not repeat noise,
  but 10 cases is a small sample for a 0.2-point difference.
- The pipeline measured only Canary's 15-second chunks. The five-minute path
  of a text-only cloud model was measured with the aligner alone.
- Four of the 14 `deciding` cases failed in Canary before alignment, the same
  four in every run.
- Peak memory is the process's resident size. Memory the Neural Engine holds
  outside the process is not in it.
