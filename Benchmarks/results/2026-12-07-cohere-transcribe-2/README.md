# Cohere Transcribe 2 and Cohere Transcribe 2 Nano

Run on an Apple M5 Max with 48 GB at commit `a21164d`, with the uncommitted
changes listed in `provenance.json`, finished 2026-12-07. The models are
`CohereLabs/cohere-transcribe-2.0` (2.15B parameters, 4.3 GB in bfloat16) and
`CohereLabs/cohere-transcribe-2.0-nano` (0.45B, 0.9 GB), at the revisions in
`provenance.json`.

## Questions

1. Is either model more accurate than Parakeet TDT v3 on meeting audio, alone
   and through Pipit's whole pipeline?
2. How fast are they on this Mac, and what runs them?
3. What does the "clean" transcript mode remove?

In short: both are more accurate than Parakeet. Through the pipeline the 2B
model scored lower tcpWER than Parakeet on all 14 `deciding` cases, and Nano on
11 of 14; Nano fell into a repetition loop on one case. Warm, in one process,
both run at more than 100x realtime through mlx-audio. Clean mode removes hesitation sounds, repeated
words and discourse phrases such as "you know", and now and then a short clause
of real content.

## How it ran

- Engines alone: `Benchmarks/engines/run_mlx_engine.py` with mlx-audio 0.6.10,
  on the same 11 tracks as
  [the 2026-11-22 engine run](../2026-11-22-engines-and-synthetic-pilot/README.md).
  The track audio matches that run's checksums, and Parakeet's transcripts
  from `pipit-eval asr` today are identical to the stored ones word for word
  (`parakeet-2026-12-07-transcripts.json.gz`), so the stored transcripts of the
  other engines are compared as they are.
  `score.py` re-scores those stored transcripts to the stored numbers exactly.
  Each Cohere configuration passed `language="en"` and `word_timestamps=True`;
  `verbatim` and `clean` are the two `transcript_mode` values.
- Word timing: `Benchmarks/engines/score_timing.py` pairs each engine's words
  with reference words of the same text and measures the gap between their
  start times.
- Speed: `Benchmarks/engines/measure_speed.py`, added to the repository after
  the run, with the code that ran. Its printed lines are in `speed-runs.json`.
- Reference check: Cohere's transformers implementation (transformers from
  `main`, PyTorch 2.15 on MPS, bfloat16, greedy) on the same 11 tracks.
- Whole pipeline: `pipit-eval bench --suite deciding --diarizer local` with
  `--engine parakeet` and `--engine external:<name>`, which hands each track to
  `Benchmarks/engines/transcribe_file.py` and runs the rest of the pipeline as
  the app does (`ExternalTranscriptionBackend`). One run per configuration.

## Engines alone

Word error, pooled over the tracks of each type, scored with the meeting
audit's normaliser, which drops hesitation sounds from both sides. Lower is
better. The last four rows are from the 2026-11-22 run.

| Engine | AMI call audio | AMI local mic | Synthetic call audio | Synthetic local mic | Synthetic in person |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cohere 2B, verbatim | 24.8% | 11.1% | 6.8% | 2.0% | 8.7% |
| Cohere 2B, clean | 25.9% | 15.0% | 7.1% | 2.1% | 8.8% |
| Cohere Nano, verbatim | 25.0% | 10.2% | 7.8% | 2.9% | 8.9% |
| Cohere Nano, clean | 26.7% | 13.6% | 7.9% | 2.9% | 9.1% |
| Qwen3-ASR 1.7B, 8-bit | 25.4% | 9.2% | 6.7% | 1.8% | 8.3% |
| Nemotron 3.5 Transcribe 30B-A4B | 28.9% | 10.1% | 9.6% | 3.9% | 13.6% |
| Parakeet TDT v3 (Pipit) | 28.8% | 14.2% | 8.8% | 2.8% | 10.3% |
| Whisper Large v3 Turbo (Pipit) | 32.0% | 18.6% | 11.8% | 9.0% | 12.6% |

The transformers implementation scored within 0.2 points of the MLX port on
every track type for the 2B model, and within 0.1 points for Nano except the
synthetic local microphone (2.6% against 2.9%). `engine-scores.json` has every
track; the reference runs are `reference-nano` and `reference-2b`.

Word timing over the same tracks, start of each paired word against the
reference (`engine-timing.json`). Whisper's row covers the 7 tracks whose
stored transcript has a time for each word.

| Engine | Paired words | Median gap | Within 0.25 s | Within 0.5 s |
| --- | ---: | ---: | ---: | ---: |
| Cohere 2B | 10,493 | 0.115 s | 62.3% | 77.4% |
| Cohere Nano | 10,409 | 0.110 s | 62.5% | 77.7% |
| Parakeet TDT v3 | 10,471 | 0.173 s | 61.5% | 80.1% |
| Whisper Large v3 Turbo, 7 of 11 tracks | 4,997 | 0.164 s | 59.9% | 78.0% |
| Nemotron 3.5 | 10,817 | 0.523 s | 37.9% | 49.3% |

## Speed and memory

All 11 tracks (105 minutes) in one process (`speed-runs.json`). Parakeet's
figure is `pipit-eval asr` with every track in one call, model load included;
the 2026-11-22 record's 141x started `pipit-eval` for every track. The
mlx-audio figures include model load and a 30 s warm-up. The per-track `rtfx`
in `engine-scores.json` comes from the runner that wrote the transcripts, which
times the first tracks before the model has warmed up, so it reads lower.

| Engine | Seconds for 105 min | Times realtime | Peak memory |
| --- | ---: | ---: | ---: |
| Parakeet TDT v3, `pipit-eval asr` | 30.5 | 207x | not measured |
| Cohere Nano, mlx-audio | 36.3 | 174x | 1.1 GB |
| Cohere 2B, mlx-audio | 53.6 | 118x | 4.3 GB |
| Cohere Nano, transformers on MPS | 13.4 | 472x | not measured |
| Cohere 2B, transformers on MPS | 28.0 | 225x | not measured |

Clean mode ran at the same speed as verbatim. The transformers rows leave out
model load. They are faster because transformers decodes all of a track's
35 s windows as one batch, while mlx-audio 0.6.10 decodes them one after
another and reads every token back to the CPU before choosing the next.

## Whole pipeline, `deciding` suite

tcpWER, one run each, 14 cases. Lower is better. `pipit-eval bench` prints
the median.

| Engine | Mean | Median | Cases better than Parakeet | Repeated 8-grams |
| --- | ---: | ---: | ---: | ---: |
| Parakeet TDT v3 | 47.7% | 46.2% | | 7 |
| Cohere 2B, verbatim | 45.4% | 43.4% | 14 of 14 | 10 |
| Cohere Nano, verbatim | 46.9% | 48.5% | 11 of 14 | 78 |
| Cohere Nano, clean | 50.3% | 50.8% | 5 of 14 | 92 |

Mean DER was 35.4% with Parakeet and 33.5% with either Cohere model. The
diarizer is the same; the difference comes from which words land in which
turn. `pipeline-deciding.json` has every row.

71 of Nano's 78 repeated 8-grams are on `EN2002d`, where one sentence is
written eleven times inside one 35 s window and the transcript has 1,177 words
against Parakeet's 995. In a one-off check on that case's excerpt, whose
transcripts are not stored here, Cohere's transformers implementation repeated
the same sentence the same number of times, so the loop is in the model, not
the port; starting the audio 10 s later moved the window boundaries and the
loop did not happen, and the 2B model did not loop either way. A
port needs a guard that notices a window repeating itself and decodes it again
with different boundaries.

## Clean mode

Against verbatim output from the same model on the 11 engine tracks, clean
mode removed 2.8% of Nano's words (318 of 11,292) and 2.7% of the 2B model's
(301 of 11,303), counting the words of the verbatim text that the clean text
does not have. Of Nano's: 106 hesitation sounds, 133 discourse words
("you know", "I mean", "like", "so"), 40 repeated words and 39 others, most of
them the first attempt of a restarted phrase. A few removals were a whole short
clause the speaker meant. In a one-off check on the `MTG_32046` excerpt from
the `deciding` suite, not stored here, clean removed 116 of 961 words, 55 of
them "uh" or "um".

The references keep hesitations and repetitions, so clean mode scores worse
against them by construction: 3.4 points on the AMI local microphone tracks for
Nano. The pipeline's filler-free WER moved less (median 40.7% to 42.1% for
Nano). This run does not measure whether a reader prefers the clean
transcript.

## Limits

- One run per configuration through the pipeline, so repeat noise was not
  measured. The one loop moved Nano's mean by 0.7 points (46.9% with it, 46.2%
  in the quantized record's run with the guard that removed it).
- English only, with `language="en"` forced.
- The speeds are Python decoders. A Swift port's speed is not measured.
- The external engine starts Python and loads the model for each track, so
  the pipeline rows' processing times are not the engine's speed.
