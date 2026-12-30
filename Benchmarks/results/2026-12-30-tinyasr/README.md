# TinyASR on English meeting audio

[Telegram’s TinyASR](https://huggingface.co/TelegramMessenger/TinyASR) kept up
with a six-minute call on an M5 Max. Of the four English packs tested,
`en-ru-uk` made the fewest errors on the AMI calls. It still missed 1,159 of
3,479 words on the remote track in file mode. Cohere Transcribe 2 missed 660.
These results support keeping Cohere for saved transcripts and Nano for live
text. TinyASR remains a benchmark comparison.

## Word error

Each cell counts missing, extra and substituted words per 100 reference
words. Lower is better. Each AMI column pools four six-minute tracks by word
count. The three scripted columns are different tracks from **one** meeting,
SYN001. The local microphone tracks have no call echo.

### Finished recordings

| Engine or TinyASR pack | AMI remote | AMI mic | Scripted remote | Scripted mic | Scripted room |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 | 24.8% | 10.7% | 6.9% | 2.1% | 8.7% |
| Cohere Transcribe 2 Nano | 25.1% | 10.2% | 7.8% | 2.6% | 8.9% |
| Parakeet TDT v3 | 28.8% | 14.2% | 8.8% | 2.8% | 10.3% |
| TinyASR `en-ru-uk` | 38.8% | 22.4% | 10.0% | 7.1% | 13.0% |
| TinyASR `en-es-it-pt` | 50.7% | 30.7% | 11.7% | 8.7% | 14.6% |
| TinyASR `en-fa` | 50.6% | 37.2% | 13.7% | 7.6% | 16.1% |
| TinyASR `en-km` | 48.5% | 34.2% | 11.9% | 6.8% | 15.3% |

Across the 11 tracks, the median absolute word-start error was 217 ms for
TinyASR `en-ru-uk` and 115 ms for Cohere Transcribe 2. The timing scorer
could pair 9,272 and 10,480 words respectively. It only measures words
that match the reference in order, so missed words count in word error alone.

### Live transcription

| Engine or TinyASR pack | AMI remote | AMI mic | Scripted remote | Scripted mic |
| --- | ---: | ---: | ---: | ---: |
| Pipit with Cohere Transcribe 2 Nano, Clean | 28.1% | 15.2% | 8.4% | 2.8% |
| TinyASR `en-ru-uk` | 37.5% | 21.9% | 10.4% | 6.7% |
| TinyASR `en-es-it-pt` | 48.0% | 24.6% | 12.0% | 8.5% |

These scores use the words left after the stream ended. Pipit replayed
each track separately through `live-session --engine cohere-2-nano-clean`.
TinyASR ran through its own streaming API. Replaying the EN2002b remote
track at recorded speed gave each system the same words as its accelerated
run. Neither table measures how soon a correct word appears, who said it,
or how well the app removes echo. Speakers can overlap on the remote track,
where the order of simultaneous words can affect the score.

## Why the replay speed mattered

An unpaced Nano replay of the scripted remote track reported zero lost
buffers but skipped speech when the queue feeding the engine filled up.
That run missed 1,385 words and scored 54.1% word error. After
[#317](https://github.com/Neeeser/Pipit/pull/317), the same replay missed
146 words and scored 8.4%. All 78 lines and their times matched a separate
replay at four times recorded speed. The live table uses the corrected
result. The [replay checks](replay-checks.json) record the faulty run and
the paced control separately. The original replay used the same sources as
[v0.1.15](https://github.com/Neeeser/Pipit/tree/v0.1.15/Sources).

## How to compare another run

- Match the 11 audio hashes in [provenance.json](provenance.json) first.
  These are the [December 7 tracks](../2026-12-07-cohere-transcribe-2-native/README.md).
  The AMI calls use the original generator (version 1). The current remix
  changes the audio. Score all engines again if the hashes differ. The
  historical input list lacks the opposite-channel data needed to check
  whether the microphone picked up another speaker.
- The [Rust runtime and model files](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84)
  came from the same revision. Use mono 16 kHz float samples, Silero voice
  detection, English, four CPU threads and beam width four. Start a new
  recognizer per track. Feed `Transcription` one second at a time and drain
  after each push and at the end. For `Session`, push 100 ms at a time,
  supply a monotonic clock and keep committed words through `finish()`.
- Two extra file runs checked the strongest pack. Feeding the complete
  recording at once (`whole`) gave 38.8% AMI remote error. Lowering speech
  detection thresholds to 0.10 and 0.06 (`sensitive`) gave 38.6%.
- [Word scores](engine-scores.json) and [word timing](engine-timing.json)
  come from [score.py](../../engines/score.py) and
  [score_timing.py](../../engines/score_timing.py). The comparison re-scores
  the archived December 7 Cohere and [Parakeet](../2026-12-07-cohere-transcribe-2/README.md)
  outputs. The timing file excludes Nano’s live lines, which lack word times.
  This record omits transcript text. Re-scoring TinyASR requires a new run.
  Reference hashes use each track’s reference array
  serialized with Python’s `json.dumps(reference, sort_keys=True, separators=(",", ":"))`.
- TinyASR `en-ru-uk` processed 6,317 seconds of audio in 49.8 seconds in
  file mode and 602.4 seconds in streaming mode, timed over each process.
  Other benchmarks ran concurrently during some of these measurements.
  The per-track `rtfx` values use different timing boundaries across runners.
  Avoid ranking engines by those values.
