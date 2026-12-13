# Cohere Transcribe 2: memory per transcription and the 2B encoder on the Neural Engine

Run on an Apple M5 Max with 48 GB on 2026-12-12, at the commit and with the
uncommitted changes in `provenance.json`. The models are the copies the app
installs, `neeeeser/cohere-transcribe-2.0-nano-coreml-8bit` at
`4a91eb814153320b5b35fc364cf41a549afcfafb` and
`neeeeser/cohere-transcribe-2.0-coreml-8bit` at
`a835adff290e041fcd41d5841a80f88c75d77e6c`, run by `CohereTranscribe2Engine`
through `pipit-eval`. The app downloads them outside the Hugging Face cache, so
`provenance.json` has no revision for them. The GPU-encoder and Nano
transcripts of the 11 engine tracks match those of
[the native engine record](../2026-12-07-cohere-transcribe-2-native/README.md)
word for word.

## Questions

1. Why does a transcription with Pipit's engine peak at several gigabytes when
   FluidAudio's Cohere 2.0 runner, on the same model, stays under 1 GB?
2. Does moving the 2B model's encoder from the GPU to the Neural Engine cost
   speed or accuracy?

In short, there were two causes. First, Core ML outputs were never released
during a transcription, which added about 50 MB per minute of audio. Wrapping
each window and each decoder step in an autorelease pool keeps the footprint
flat and leaves every transcript byte-for-byte the same. Second, on the GPU
Core ML expands the 2B encoder's 8-bit palettized weights to 16-bit and holds
about 4 GB. On the Neural Engine the 2B model peaks near 0.3 GB, takes the same
wall time on 24- and 44-minute meetings, and scores 0.2 points higher tcpWER
on `deciding`.

## How it ran

- Memory: `/usr/bin/time -l` peak memory footprint of one `pipit-eval asr`
  process per recording, model load included, on three recordings:
  `calls/EN2002b-headphones/mic.wav` (6 minutes), `SYN001.mix.wav`
  (19 minutes) and `EN2002d.Mix-Headset.wav` (37 minutes). FluidAudio 0.18.7's
  `fluidaudiocli cohere-transcribe` ran on the same files with its own 8-bit
  Nano build (`Benchmarks/engines/run_fluidaudio_cohere.py` runs it over the
  engine tracks). These numbers were read from the command output; no file in
  this folder holds them.
- Placement: the encoder's compute units were switched by a temporary
  environment override in the engine, removed before commit. Everything else
  ran as the app runs it: decoder and cross-attention on the Neural Engine,
  timing heads on the CPU.
- Wall time: `wall-time-runs.txt`. One process per recording, model load
  included, three rounds alternating GPU and Neural Engine, on the first 24
  minutes of `EN2002d` and on a 44-minute file made of `EN2002d` followed by
  `SYN001`. The script waited for a 1-minute load average under 3.0 before
  starting. The 5-second clip in that file is silence, produced no words, and
  does not measure model load.
- Engine tracks: `Benchmarks/engines/score.py` over the 11 engine tracks
  (105 minutes), one process per track (`engine-scores.json`,
  `engine-transcripts.json.gz`).
- Pipeline: `pipit-eval bench --suite deciding --diarizer local`, one run per
  placement (`pipeline-deciding-*.json`). The suite cuts its cases from the
  AMI, ICSI and NOTSOFAR recordings listed under `inputs` in
  `provenance.json`.
- Placement of operations: `Benchmarks/engines/compute_plan.swift` prints the
  `MLComputePlan` of a compiled model, with each operation's chip and
  estimated cost.

## Results

Peak memory footprint of Nano, before and after the autorelease pools, with
FluidAudio for comparison:

| Recording | Before | After | FluidAudio 0.18.7 |
| --- | --- | --- | --- |
| 6 min | 0.42 GB | 0.23 GB | 0.60 GB |
| 19 min | 1.12 GB | 0.26 GB | 0.63 GB |
| 37 min | 2.08 GB | 0.31 GB | 0.70 GB |

Transcripts of all 11 engine tracks were identical before and after, for Nano
and for the 2B model with either encoder placement.

2B model, whole process, three rounds:

| Recording | Encoder on GPU | Encoder on Neural Engine |
| --- | --- | --- |
| 24 min | 26.2 / 23.8 / 24.1 s, 4.16 to 4.21 GB | 23.8 / 25.1 / 24.3 s, 0.23 to 0.24 GB |
| 44 min | 49.1 / 43.2 / 45.8 s, 4.25 to 4.29 GB | 44.9 / 45.3 / 42.4 s, 0.32 to 0.33 GB |

Nano took 13.2 s on the 24-minute file and 23.8 s on the 44-minute file.

Word error on the 11 engine tracks, pooled by track type:

| Engine | AMI far end | AMI local mic | Synthetic far end | Synthetic in person | Synthetic local mic |
| --- | --- | --- | --- | --- | --- |
| 2B, encoder on GPU | 24.8% | 10.7% | 6.9% | 8.7% | 2.1% |
| 2B, encoder on Neural Engine | 24.7% | 10.7% | 7.0% | 8.6% | 2.0% |
| Nano | 25.1% | 10.2% | 7.8% | 8.9% | 2.6% |

0.65% of words differ between the two placements, mostly in overlapping speech,
with errors in both directions.

`deciding`, 14 cases, tcpWER: encoder on GPU 45.40% mean (43.06% median),
encoder on Neural Engine 45.60% mean (43.60% median). The Neural Engine was
worse on 9 cases, better on 2 and equal on 3; the largest difference on one
case was 1.35 points.

`MLComputePlan` places every operation of the 2B encoder on the Neural Engine
when it is loaded with `.cpuAndNeuralEngine`, so none falls back to the CPU.

## Limits

- One machine. The M5 Max GPU is fast; on Macs with smaller GPUs the Neural
  Engine is likely to compare better, but that was not measured.
- During the wall-time runs a browser tab kept the GPU busy, and the load
  average stayed between 3.4 and 5.6. That load slows the GPU placement more
  than the Neural Engine placement, so on an idle Mac the GPU may be a few
  seconds faster.
- The first load of the 2B model on the Neural Engine, before macOS has cached
  its compiled form, took about 45 s longer than later loads. The runs above
  are all after that first load.
- `deciding` ran once per placement.
