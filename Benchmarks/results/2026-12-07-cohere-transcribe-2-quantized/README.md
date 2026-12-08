# Cohere Transcribe 2 at 8 and 4 bits, decoded in batches

Run on an Apple M5 Max with 48 GB on 2026-12-07, after
[the first Cohere Transcribe 2 run](../2026-12-07-cohere-transcribe-2/README.md)
of the same day, at the commit and with the uncommitted changes in
`provenance.json`. Same models, revisions, tracks and cases.

## Questions

1. Do 8-bit and 4-bit copies keep the accuracy of the bfloat16 models?
2. How much faster is MLX when every window of a recording is decoded at
   once, and does a guard against repetition loops stop the loop Nano fell
   into on `EN2002d`?
3. How do the models do on the simulated two-track calls, where the echo
   canceller and the local-person rules run?

In short: 8-bit loses nothing measurable and 4-bit up to half a point.
Decoding in batches makes Nano about 2.6 times and the 2B model about 1.6
times faster, with word error within 0.3 points, and the loop guard removed
Nano's loop.
On the 30 simulated calls both 8-bit models scored lower tcpWER than Parakeet
on every case, and put about 97% of words under the right person against
Parakeet's 88%.

## How it ran

- Quantized copies made with `mlx_audio.convert --quantize --q-bits 8` and
  `--q-bits 4` from the bfloat16 checkpoints; the word timing heads stay in
  float32. Engines `cohere-2b-8bit`, `cohere-2b-4bit`, `cohere-nano-8bit` and
  `cohere-nano-4bit` in `Benchmarks/engines/run_mlx_engine.py`.
- Batched decoding: `Benchmarks/engines/cohere_batched.py`, engines ending in
  `-batched`. It cuts the recording at the same quiet points as mlx-audio,
  encodes up to 32 windows together, decodes them together and checks for the
  end token every 16 steps. A window whose text repeats one 8-word run three or
  more times is cut in two near its middle and decoded again.
- Speed: `Benchmarks/engines/measure_speed.py` over all 11 engine tracks (105
  minutes) in one process, model load and a 30 s warm-up included, verbatim
  mode. Its printed lines are in `speed-runs.json`.
- Pipeline: `pipit-eval bench --suite deciding` and `--suite calls` with
  `--diarizer local`, one run each.

## Accuracy alone

Word error on the 11 engine tracks, as in the first run. Lower is better.

| Engine | AMI call audio | AMI local mic | Synthetic call audio | Synthetic local mic | Synthetic in person |
| --- | ---: | ---: | ---: | ---: | ---: |
| 2B, bfloat16 | 24.8% | 11.1% | 6.8% | 2.0% | 8.7% |
| 2B, 8-bit | 24.6% | 11.0% | 6.6% | 2.1% | 8.7% |
| 2B, 4-bit | 24.9% | 11.0% | 6.8% | 2.1% | 9.1% |
| 2B, 8-bit, batched | 24.6% | 11.0% | 6.6% | 2.1% | 8.7% |
| Nano, bfloat16 | 25.0% | 10.2% | 7.8% | 2.9% | 8.9% |
| Nano, 8-bit | 25.0% | 10.2% | 7.8% | 2.6% | 9.0% |
| Nano, 4-bit | 25.2% | 10.7% | 7.8% | 2.6% | 8.9% |
| Nano, 8-bit, batched | 25.1% | 10.1% | 7.8% | 2.6% | 8.9% |
| Parakeet TDT v3 | 28.8% | 14.2% | 8.8% | 2.8% | 10.3% |

Word timing moved by at most 0.001 s in median and 0.4 points in the share
within 0.5 s across every variant (`engine-timing.json`).

## Size, speed and memory

| Engine | On disk | Seconds for 105 min, one by one | Batched | Peak memory, batched |
| --- | ---: | ---: | ---: | ---: |
| 2B, bfloat16 | 4.3 GB | 53.6 (118x) | 34.0 (186x) | 6.9 GB |
| 2B, 8-bit | 2.4 GB | 45.0 (140x) | 32.0 (197x) | 5.3 GB |
| 2B, 4-bit | 1.5 GB | 45.0 (140x) | 34.1 (185x) | 4.4 GB |
| Nano, bfloat16 | 0.9 GB | 36.3 (174x) | 14.2 (445x) | 3.7 GB |
| Nano, 8-bit | 541 MB | 26.1 (242x) | 13.8 (457x) | 3.4 GB |
| Nano, 4-bit | 350 MB | 25.6 (246x) | 15.7 (403x) | 3.2 GB |
| Parakeet TDT v3, `pipit-eval asr` | 460 MB | 30.5 (207x) | | |

Peak memory one by one was 4.3, 2.7, 1.8, 1.1, 0.8 and 0.6 GB in the same
order. The batched peaks come from the 19-minute track, whose 33 windows go in
one batch of 32 and one of 1. On that track a batch of 8 held the 8-bit 2B
model to 3.5 GB and Nano to 1.9 GB. Nano took 3.6 s to 3.9 s on that track at
a batch of 8 and 3.2 s to 4.5 s at 16 or 32 over three measurements, one made
while another benchmark ran, so this run does not separate batch sizes from 8
up. The first measurement of Nano at 4 bits one by one took 63.8 s;
a second run took 25.6 s, which is the figure above, and the first is not
explained.

For the 2B model the encoder takes about 60% of a batch (1.3 s of 2.2 s for 16
windows), so batching the decoder helps it less than Nano, whose decoder takes
most of the time.

## Whole pipeline, `deciding` suite

tcpWER over the 14 cases, one run each. Lower is better. The first three rows
are from the first run.

| Engine | Mean | Median | Cases better than Parakeet | Repeated 8-grams | `EN2002d` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Parakeet TDT v3 | 47.7% | 46.2% | | 7 | 43.3% |
| 2B, bfloat16 | 45.4% | 43.4% | 14 of 14 | 10 | 41.2% |
| Nano, bfloat16 | 46.9% | 48.5% | 11 of 14 | 78 | 51.2% |
| Nano, bfloat16, batched with loop guard | 46.2% | 43.6% | 12 of 14 | 6 | 41.3% |
| Nano, 8-bit, batched with loop guard | 46.1% | 43.7% | 13 of 14 | 8 | 41.1% |
| 2B, 8-bit, batched with loop guard | 45.4% | 43.6% | 14 of 14 | 10 | 41.5% |
| 2B, 4-bit | 45.6% | 43.8% | 14 of 14 | 10 | 41.7% |

`pipeline-deciding.json` has every row of this run.

## Simulated calls

`--suite calls`, 30 cases: five AMI meetings in six variants each. One run
each. Lower is better except attribution.

| Engine | Mean tcpWER | Median | Cases better than Parakeet | Attribution | DER | Repeated 8-grams |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Parakeet TDT v3 | 28.1% | 29.4% | | 87.8% | 29.0% | 42 |
| Nano, 8-bit, batched with loop guard | 25.6% | 25.6% | 30 of 30 | 96.6% | 24.0% | 26 |
| 2B, 8-bit, batched with loop guard | 24.6% | 24.5% | 30 of 30 | 97.5% | 22.9% | 45 |

Pooled over each variant's five cases, the local person's words lost per
minute were 7.2 to 9.0 for the two Cohere models and 8.4 to 10.1 for Parakeet.
Remote words filed under the local person were 0.2 per minute or fewer in
every variant except `laptop-far-end-dropouts`, where they were 0.58 for
Parakeet, 0.35 for Nano and 0.11 for the 2B model. On the
`laptop-meet` variant, where a simulated meeting client names the speakers,
remote content words under the right name were 2,674 for Parakeet, 2,779 for
Nano and 2,791 for the 2B model. `pipeline-calls.json` has every row.

## Limits

- One run per configuration through the pipeline.
- `provenance.json` records the engine tracks under `inputs` and, added after
  the runs, the `deciding` recordings and the call tracks under
  `pipelineInputs`.
- The loop guard was written after the loop was seen on `EN2002d`. In a
  one-off check on that excerpt, not stored here, the batched decoder without the guard wrote the repeated sentence
  nine times in one window; with the guard that window was cut in two and the
  sentence appears twice, as in the 2B model's transcript. Whether the guard fires where it should
  not is not measured.
- Speeds are mlx-audio in Python on one machine.
