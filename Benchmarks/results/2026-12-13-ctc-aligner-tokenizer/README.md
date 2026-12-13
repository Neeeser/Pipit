# The timing aligner with the right tokenizer

Run on an Apple M5 Max with 48 GB on 2026-12-12 and 2026-12-13, with the
change in `provenance.json`: the aligner spells transcripts with NVIDIA's
tokenizer for Parakeet CTC 0.6B (`AlignerTokenizer`) instead of the one that
downloads with the model. Same tracks, cases, model files and commands as
[the 8-bit aligner record](../2026-12-12-ctc-aligner-int8/README.md), whose
aligner numbers this record replaces.

## Question

That record found that on five-minute pieces the aligner put 17.8% of words
more than five seconds from where they were said. Why, and what does fixing it
change?

In short: the Core ML conversion of Parakeet CTC 0.6B,
`FluidInference/parakeet-ctc-0.6b-coreml` and Pipit's byte-for-byte copy of
it, carries a `tokenizer.json` and `vocab.json` from another model. 1,002 of
their 1,024 token identifiers name a different piece than the model's output
columns. With NVIDIA's tokenizer, the median word-start error on the AMI
tracks falls from 2.24 s to 0.15 s on five-minute pieces, and through the
pipeline with Canary mean tcpWER falls from 70.39% to 63.26%, lower on all 10
cases. The 8-bit encoder now gives the same pipeline result as the
full-precision one.

## How the cause was found

On one five-minute piece where the aligner was 16.5 s off on the median word:

- The per-frame log-probabilities were sound in time: the frames the greedy
  decode marks as speech rise and fall with the reference words in every
  15-second span, and FluidAudio's joining of 15-second windows drifts by a
  tenth of a frame per seam.
- A float64 Viterbi in Python chose the same path as Pipit's Swift one, so
  the alignment code was not at fault.
- The path's tokens scored a mean log-probability of -12.3 where they were
  placed. A greedy decode read under the downloaded vocabulary gave nonsense
  ("onre onre" for "on the, on the"), and the same decode read under the
  vocabulary in NVIDIA's `tokenizer.json` for `nvidia/parakeet-ctc-0.6b` gave
  the words that were said.
- With NVIDIA's tokenizer, and nothing else changed, the median error on that
  piece fell from 16.5 s to 0.17 s.

The downloaded tokenizer spells "yeah" as two tokens the model uses for other
pieces; the model writes "yeah" as one token, 439. With the wrong spelling the
alignment has nothing to match, and the path follows little more than where
there is speech. On a 13-second piece that cannot go far wrong; on a
five-minute piece it slides by tens of seconds.

## How it ran

- Aligner alone: `Benchmarks/engines/align_tracks.py` on the 11 engine tracks,
  reference text in five-minute and 13-second pieces and Parakeet's
  transcript in five-minute pieces, both builds of the encoder
  (`aligner-timing.json`, `aligner-words.json.gz`). The Mac slept for ten
  hours partway through, and the sweep ran beside the pipeline runs, so this
  record gives no speed figures; the tokenizer does not change how much work
  the model does.
- Whole pipeline: `pipit-eval bench --suite deciding --engine canary
  --diarizer local` once per build (`pipeline-deciding-full.json`,
  `pipeline-deciding-int8.json`). The pipeline was deterministic across two
  runs in the earlier record.

## Aligner alone

Start time of each word against the reference, full-precision encoder. The
AMI rows are the eight AMI tracks. The synthetic tracks' reference times run
about 0.3 s early for every engine, as the earlier engine records found, so
they are shown apart. The Parakeet row is Parakeet TDT's own word times,
paired by text, so it counts only the words Parakeet wrote correctly.

| Tracks | Text and piece length | Tokenizer | Median error | Within 0.25 s | Over 5 s |
| --- | --- | --- | ---: | ---: | ---: |
| AMI | Reference, 5 min | downloaded | 2.24 s | 15.0% | 31.8% |
| AMI | Reference, 5 min | NVIDIA | 0.15 s | 69.0% | 2.2% |
| AMI | Reference, 13 s | downloaded | 0.38 s | 39.4% | 1.1% |
| AMI | Reference, 13 s | NVIDIA | 0.12 s | 73.1% | 0.4% |
| AMI | Parakeet's text, 5 min | downloaded | 1.65 s | 18.8% | 25.5% |
| AMI | Parakeet's text, 5 min | NVIDIA | 0.15 s | 67.7% | 2.6% |
| AMI | Parakeet TDT's own timings | | 0.08 s | 92.7% | 0.1% |
| Synthetic | Reference, 5 min | downloaded | 0.78 s | 17.3% | 7.8% |
| Synthetic | Reference, 5 min | NVIDIA | 0.41 s | 30.7% | 0.4% |
| Synthetic | Reference, 13 s | NVIDIA | 0.33 s | 39.5% | 0.1% |

Over all 11 tracks with NVIDIA's tokenizer, the two encoders agree closely:

| Text and piece length | Median error, full | Median error, 8-bit | Words within 5 ms of the other build |
| --- | ---: | ---: | ---: |
| Reference, 5 min | 0.283 s | 0.283 s | 97.7% |
| Reference, 13 s | 0.226 s | 0.228 s | 98.1% |
| Parakeet's text, 5 min | 0.297 s | 0.297 s | 97.6% |

Five-minute pieces still leave more words far off than 13-second pieces: 2.2%
against 0.4% over five seconds on the AMI tracks.

## Whole pipeline

`deciding` with Canary, full-precision encoder. The same four cases failed in
Canary before alignment as in every earlier run (`IS1009c`, `Btr001`,
`MTG_32046`, `MTG_32093`), so the table covers the other 10. "Before" is the
earlier record's full-precision run.

| Case | tcpWER before | tcpWER after | Filler-free WER before | after | Attribution before | after | DER before | after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `Bed016` | 83.31% | 81.90% | 62.66% | 61.77% | 83.52% | 82.41% | 60.09% | 64.75% |
| `Bmr019` | 87.98% | 85.17% | 75.23% | 74.52% | 84.03% | 78.37% | 53.20% | 56.00% |
| `Bsr001` | 81.88% | 74.55% | 59.97% | 59.51% | 77.46% | 77.75% | 36.07% | 37.97% |
| `EN2002a` | 63.40% | 54.49% | 50.79% | 48.01% | 95.69% | 97.38% | 33.85% | 32.92% |
| `EN2002b` | 68.19% | 58.50% | 55.08% | 52.50% | 95.31% | 94.56% | 46.17% | 45.17% |
| `EN2002d` | 70.46% | 59.69% | 58.73% | 55.77% | 94.76% | 94.76% | 46.58% | 49.44% |
| `IS1009a` | 43.16% | 39.61% | 30.12% | 30.03% | 97.81% | 97.43% | 17.66% | 18.44% |
| `MTG_32000` | 60.14% | 52.12% | 47.77% | 45.43% | 94.39% | 97.58% | 19.53% | 18.81% |
| `MTG_32052` | 69.52% | 60.83% | 53.99% | 52.67% | 95.90% | 95.38% | 28.72% | 30.76% |
| `MTG_32102` | 75.90% | 65.75% | 60.16% | 57.96% | 90.08% | 91.85% | 33.95% | 34.94% |
| Mean | 70.39% | 63.26% | 55.45% | 53.82% | 90.90% | 90.75% | 37.58% | 38.92% |

- tcpWER is lower on all 10 cases, by 1.4 to 10.8 points; it charges words
  more than five seconds from the reference, which the wrong tokenizer
  produced even on 15-second chunks.
- Filler-free WER is lower on all 10: the assembler removes duplicate words
  across chunk overlaps by their times, so better times remove the right
  duplicates.
- Attribution moves little on average (better on 4 cases, worse on 5), and
  DER rises 1.3 points (higher on 7). Both measure the diarizer's speaker
  turns more than word times; the largest DER rise, `Bed016` at 4.7 points,
  was not investigated.
- Repeated 8-word passages: 246 before, 251 after.

The 8-bit encoder gives the same result: mean tcpWER 63.24% against 63.26%,
attribution 90.75% for both, DER 38.91% against 38.92%, and tcpWER
identical on eight of the 10 cases. The 0.2-point tcpWER cost the earlier record measured came
from the wrong tokenizer.

## What it decided

Ship NVIDIA's tokenizer with the app and load the aligner's tokenizer from
there (`Sources/PipitLocalAI/AlignerTokenizer.swift`,
`scripts/make-aligner-tokenizer.py`). Existing installs need no new download.
The aligner's provenance identifier gains the suffix `-nvidia-tokenizer`, so
chunks aligned before this change can be told apart.

The 8-bit encoder is now indistinguishable from the full-precision one on
these measures, which makes the earlier record's case for switching stronger.

## Limits

- Canary's chunks are 15 seconds, so the pipeline measured the aligner on
  short pieces only. The five-minute path of a text-only cloud model was
  measured with the aligner alone; through the pipeline it would need paid
  API calls.
- Five-minute pieces still put 2.2% of AMI words more than five seconds off,
  against 0.4% on 13-second pieces. A shorter chunk for text-only backends
  (`LocalAlignmentTuning.chunkSeconds`) might close that, and was not tried.
- One pipeline run per build, 10 cases.
- The Mac slept during the aligner sweep. Accuracy does not depend on time,
  but no speed is reported.
