# Which models work best for meeting transcripts?

Cohere Transcribe 2 had the lowest average error on the 14 held-out meetings
and on both versions of the simulated calls. Nano was close. On one six-minute
live call, Nano finished a line a median 0.30 seconds sooner than the larger
model. These measurements support keeping the existing model choices.

## Saved transcripts

Each score below is the mean of one run per case. Word error counts words in
transcript order. The speaker and time score (`tcpWer`) matches speakers
one-to-one and compares their words within a five-second window. It can be
lower than ordinary word error when several people speak at once. Lower is
better for both measures.

| Engine | Word error on 14 meetings | Speaker and time error on 14 meetings | Same measure on 30 original calls | Same measure on 30 current calls |
| --- | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 | 39.68% | 45.60% | 24.75% | 24.03% |
| Cohere Transcribe 2 Nano | 40.21% | 46.06% | 25.52% | 24.76% |
| Parakeet TDT v3 | 41.32% | 47.44% | 27.78% | 27.13% |
| Apple SpeechAnalyzer | 48.73% | 52.05% | Unmeasured | Unmeasured |

Cohere Transcribe 2 beat Parakeet on the speaker and time score in all 14
meetings. It beat Nano in 10. The 45.60% mean reproduces the
[Neural Engine result](../2026-12-12-cohere-transcribe-2-encoder-placement/README.md).
The [earlier 45.40%](../2026-12-07-cohere-transcribe-2-native/README.md) used
a GPU encoder.

The call suite uses six conditions for each of five AMI meetings. They share
the same conversations. The original mix (generator version 1) matches the
audio checksums from December 7 and 12. The current mix (version 3) changes
both tracks in all 30 cases, including how much of another speaker leaks
into a headset. Comparing the two rightmost columns holds the build fixed.
For example, Cohere Transcribe 2 measured 24.91% in the December 7 record,
24.75% on the same audio here and 24.03% on the new mix.

Both Cohere models beat Parakeet on all 30 calls in each mix. The larger
model beat Nano in 24 of the original cases and 29 of the current cases.
On the current mix, correct word attribution averaged 98.31% for the larger
model, 98.13% for Nano and 85.27% for Parakeet. This checks which speaker
said each word. It does not require recognising a person by name.

Per-case scores are in [meetings](pipeline-deciding.json),
[original calls](pipeline-calls-v1.json) and [current calls](pipeline-calls-v3.json).

## Live words and delays

The [five NOTSOFAR room recordings](pipeline-live-notsofar.json) are a subset
of the 14 meetings. The live engine received each file directly. The table
uses word error on finalised lines, with verbatim wording for Cohere.

| Engine | Median word error | Mean word error |
| --- | ---: | ---: |
| Cohere Transcribe 2 | 35.89% | 34.77% |
| Cohere Transcribe 2 Nano | 37.53% | 35.12% |
| Parakeet TDT v3 | 43.26% | 40.79% |
| Apple SpeechAnalyzer | 45.28% | 43.65% |

Cohere Transcribe 2 beat Nano on three of the five recordings. The live
engine gives times for whole lines. Use the separate session test below to
measure how long someone waits for text.

The [two-track session test](live-session-scores.json) played the current
`EN2002d-laptop` mix at recorded speed. Cohere used Clean wording for this
test. The microphone reference has 591 words and the remote reference has
875. The delays are medians measured against the start and end of reference
speech. Other tests ran on the same Mac, so treat the timings as one sample.

| Engine | Mic word error | Remote word error | Remote short turns fully matched | First words | Final text |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 Clean | 17.3% | 31.1% | 16/41 | 1.27 s | 1.45 s |
| Cohere Transcribe 2 Nano Clean | 19.8% | 32.3% | 16/41 | 1.09 s | 1.15 s |
| Parakeet TDT v3 | 17.6% | 40.3% | 12/41 | 0.75 s | 1.02 s |

Each engine also ran unpaced. All six sessions reported zero dropped
buffers. For each track, the final text and line boundaries matched at the
printed precision of 0.01 seconds. Lines on different tracks with the same
start time sometimes appeared in a different order. The fast run gave the
speaker model only one pass, compared with 16 or 17 at recorded speed.
Use normal playback for speaker labels and delays.

## Voice matching

The [voice test](voice-scores.json) enrolled five voices from two meetings
and scored one full-length speaker pass on each of eight other recordings.
Pooling the annotated speaker time, Nemotron 3 separated 80.56% correctly
overall and 70.64% during overlap. For known voices the live matcher named
2,759 words correctly, named 115 incorrectly and left 640 unnamed. It also
put a name on 173 of 11,588 words from unknown voices. See the
[voice scoring rules](../../README.md#voice-matching) for how these counts
differ from the labels shown during a call.

## Reproduction

Use the release build at the commit in [provenance.json](provenance.json).
It lists the input hashes, model identifiers and package versions. The
`meetings` and `headsets` paths are relative to the downloaded audio cache.
`calls-v1` and `calls-v3` each refer to a separate generated `calls` folder.
The original mix requires the matching cached files. Keep the two folders
separate and check hashes before comparing a new model.

```sh
scripts/fetch-bench-audio.sh deciding
scripts/fetch-bench-audio.sh calls
scripts/build.sh release --product pipit-eval
mkdir -p bench-scratch/current
Benchmarks/calls/generate.py --out bench-scratch/current/calls
eval_bin=.build/release/pipit-eval
for engine in cohere-2 cohere-2-nano parakeet apple
do
  "$eval_bin" bench --suite deciding --diarizer local --engine "$engine" \
    --out "bench-scratch/deciding-$engine.json"
  "$eval_bin" bench --suite notsofar --live-engine --diarizer local --engine "$engine" \
    --out "bench-scratch/live-$engine.json"
done
for engine in cohere-2 cohere-2-nano parakeet
do
  "$eval_bin" bench --suite calls --audio-dir bench-scratch/current --diarizer local \
    --engine "$engine" --out "bench-scratch/calls-$engine.json"
done
for engine in cohere-2-clean cohere-2-nano-clean parakeet
do
  "$eval_bin" live-session --engine "$engine" --pace 1 \
    --meeting bench-scratch/current/calls/EN2002d-laptop \
    --truth Benchmarks/ground-truth/EN2002d.json
done
"$eval_bin" voice-bench --live-only --out bench-scratch/voices.json
```

The pipeline files combine the individual engine rows. The session file
records counts and timing summaries from the command output. This record
contains scores only. Recomputing them with another scorer requires running
the engines again.
