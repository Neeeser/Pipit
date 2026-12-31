# Check what appears in the live transcript

`live-session` sends two audio tracks through the app's live session, including
microphone echo removal. It scores the lines left in the window when recording
stops. The reference comes from a script or human annotations, so a mistake
shared by the live and after-call engines still counts.

From the repository root on a Mac with `uv` and the Parakeet and voice
activity models installed, generate a call in a new folder and replay it.

```sh
Benchmarks/live/generate.py .build/short-call
scripts/eval.sh live-session --meeting .build/short-call \
  --truth .build/short-call/truth.json --engine parakeet --pace 1 --show-text
```

The call has ten one-word turns. Listen for the overlap on “Monday” and
“Tuesday,” a quiet “Morning” and “No,” and the final “Yes” just before the
recording ends. A station announcement in the microphone audio belongs to
neither speaker. The script records it separately in `truth.json`, so its
words count as extra if they appear in the transcript.

The script times each word from the samples rendered by macOS `say`. Voices
can change between macOS versions. Listen to both WAVs and reuse the same
files when comparing runs. The remote file starts half a second after the
microphone. The replay restores that offset from `case.json` and checks the
audio and reference files against their recorded hashes.

For human speech, generate the [simulated calls](../README.md#simulated-calls)
and replay a case with the matching annotation file.

```sh
scripts/eval.sh live-session \
  --meeting ~/Library/Caches/pipit-bench/calls/EN2002a-headphones \
  --truth Benchmarks/ground-truth/EN2002a.json --engine parakeet --pace 1
```

Use `--seconds N` to replay the first N seconds. The scorer excludes words
cut by either end of the replay. Cases with dropouts lose samples partway
through a track and need new timestamps before they can be scored.

## Choose the playback speed

Use `--pace 1` for live speaker labels and delays. Speaker passes run on a
timer. Fast playback can finish before the next pass, leaving many lines
without labels. The label counts measure coverage. Use the
[voice benchmark](../README.md#voice-matching) to check who got the right
name. On a recorded meeting, `--recognize` requires `--pace 1` and cannot be
combined with `--truth`.

Omit `--pace` or use `--pace 0` to check words and line timestamps as fast as
the session can drain. At any speed other than 1, `live-session` omits speaker
and delay measurements. The separate `live` command also omits delay
estimates from its table, text display and JSON. The JSON keeps audio
timestamps and model runtime.

## Check that fast playback preserves speech

A long replay once lost audio without reporting any dropped buffers.
Use `--check-replay` to play the same audio at recorded speed and then as
fast as possible. The check sets both speeds, so omit `--pace`.

After generating the simulated calls, run this check with Parakeet or
replace `parakeet` with `cohere-2-nano-clean` to test Nano with clean wording.

```sh
scripts/eval.sh live-session --check-replay --engine parakeet \
  --meeting ~/Library/Caches/pipit-bench/calls/IS1009c-headphones \
  --truth Benchmarks/ground-truth/IS1009c.json --seconds 1200
```

Allow 20 minutes for the first pass, plus model loading and the fast pass.
The remote track must extend past ten minutes, the size of the original
engine queue, and contain speech recognized after that point. Either pass
fails on dropped buffers and omits word error scores for that pass.
The check also fails if a line is missing or its
text, start or end changes on either track. Simultaneous lines on different
tracks can appear in either order. The check reports counts and the first
difference without printing words unless you add `--show-text`.

## Read the numbers

- Word error rate (WER) counts substitutions, insertions and deletions per
  reference word, separately for each track. With no reference words, the
  report gives insertion counts and leaves WER unscored.
- A short turn has one or two complete words. Each must appear on the right
  track in a line overlapping its reference time. One “yes” cannot cover two
  turns. Different spellings such as “alright” and “all right” also count
  as mismatches. The count of words outside reference speech includes only lines
  that overlap no reference words on that track.
- At recorded speed, the report times the first visible text and final update
  of each line against the first and last reference words overlapping its
  audio span. These are line delays. Early guesses may change, and timing a
  line does not tell you whether its words were right.

Use these cases to check a change on the same audio. Synthetic voices cover
a few controlled conditions. In the human recordings several people can
speak at once on the remote track, and the order of their words can affect WER.
