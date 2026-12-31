# Echo canceller bake-off

Compare how much of the call leaks into the microphone after cleanup and
how much local speech survives. The benchmark measures the audio directly
and checks which words a speech recognizer can still hear.

## What is here

| File | Role |
| --- | --- |
| `fetch.py` | Downloads the public clips and models into `~/Library/Caches/pipit-bench/aec`, verified against Git LFS checksums. Nothing is committed: the AEC Challenge clips carry no dataset licence of their own. |
| `candidates.py` | Every canceller under test behind one `run(mic, ref, out)` signature. |
| `harness.py` | Runs one tier of recordings through every candidate, transcribes the outputs through `pipit-eval asr --json`, and writes `results-<tier>.json` and `.md`. |
| `metrics.py` | Echo removed, residual correlation, SI-SDR, and the transcript scores. |
| `check_timing.py` | Tests early and late call audio with separate scores for echo, local speech and overlap. |
| `aecmos.py` | Microsoft's AECMOS scorer (MIT), without the torch import. |
| `requirements.txt` | Python packages for the harness. |

## Tiers

- `synthetic`: AEC Challenge synthetic validation clips, file ids under 500
  with nonlinear echo, first 200. The clean near-end is known, so echo
  removed, SI-SDR, leaked and lost words are all measured.
- `real`: AEC Challenge 2021 real-device blind set, clean half, 100
  devices. Remote single talk (echo removed, leaked words), near-end single
  talk (the user's own level and words), double talk (leaked words, AECMOS).
- `meetings`: Pipit meeting folders read in place with `--meetings DIR`.
  Private. Decoded excerpts go under `--work` and nowhere else. The user's
  own words are taken as the microphone's words the other people on the call did not also say.
  A meeting that ends before `--start` is skipped.
- `mixes`: remote-only stretches of one private meeting plus user-only
  stretches of another, prepared as WAV files listed in a JSON spec.

## Scores

The word counts compare recognizer outputs. They can miss the same word on
both recordings. Each local reference word can explain one matching output
word within three seconds. `keptShare` is the fraction matched.
`lostPerMinute` counts unmatched local words per scored minute of clips with
local reference words. The table gives this duration as `localReferenceMinutes`.
`leakedPerMinute` counts remaining output words also heard on the call track
within three seconds, excluding short and common words. It uses all scored
minutes. `--skip-seconds` removes the opening from both rates.

`echoRemovedMedianDB` is measured
on the audio over remote windows, never taken from a canceller's own report.
`siSdrMeanDB` compares against the clean near-end after removing the
canceller's own block delay. `aecmosEcho` and `aecmosOther` are the 1 to 5
scores of Microsoft's model on the real and synthetic tiers.

## Running

```sh
python3 -m venv .venv && .venv/bin/pip install -r Benchmarks/aec/requirements.txt
.venv/bin/python Benchmarks/aec/fetch.py
./scripts/build.sh debug
export LOCALVQE_BIN=/path/to/localvqe   # built from github.com/localai-org/LocalVQE, ggml/ directory
.venv/bin/python Benchmarks/aec/harness.py --tier synthetic --work /tmp/bakeoff
.venv/bin/python Benchmarks/aec/harness.py --tier real --work /tmp/bakeoff
.venv/bin/python Benchmarks/aec/harness.py --tier meetings --meetings ~/Documents/Pipit/Meetings --work /tmp/bakeoff --seconds 300
```

`--candidates a,b` limits the run, `--limit N` the clips, and
`--offset-shift S` moves every reference by `S` seconds first, which is how a
recording that stalled mid-call looks to the canceller.

Run candidates you want to compare together. Each invocation regenerates the
audio and replaces the results table for that tier and its options. The transcript
cache matches the audio, recognizer and evaluation binary.

Parakeet is the default recognizer. Add `--asr-engine cohere-2-nano` or
`--asr-engine cohere-2` to check how much the word counts depend on the
recognizer. These runs add the engine name to the results filename.
Use separate work directories to keep the output audio from different runs.

For the public tiers, the run fails if an expected track is missing or if
a candidate changes the length of the microphone recording. Some devices
recorded a longer or shorter playback track. The harness trims the extra
playback or pads it with silence in the work directory. The microphone
and the downloaded source files stay intact.

## When the microphone hears the call first

After fetching the synthetic tier and building `pipit-eval`, run

```sh
.venv/bin/python Benchmarks/aec/check_timing.py --work .build/aec-timing --limit 8
.venv/bin/python -m unittest discover -s Benchmarks/aec
```

The check uses each clip's separate echo, call and local speech files.
It measures the peak delay and shifts the call track to put the echo
30 ms early, on time or 70 ms late. No offset is supplied to Pipit.
Each case plays the echo alone, both voices together, then the local
voice alone. These are three views of the same source, not three independent
recordings. Listen to `mic.wav` and `clean.wav` in the case directory.
`report.json` records whether Pipit would use the result. A rejected
cleanup is scored as the original microphone.

In `timing.json`, more echo removal is better, local loss should stay near
zero and higher overlap SI-SDR means the output during simultaneous speech
more closely resembles the clean local voice. Check all three together.
The delay check measures the recorded pass. The Swift tests also exercise
live capture in small packets.

## The pass Pipit ships

`pipit-eval aec --mic FILE --reference FILE --out FILE` runs the shipped pass
on two files. The harness reports two rows for this one run. `shipped`
scores the filter output. `shipped-with-fallback` scores the original
microphone whenever the two-file pass rejects a cleanup. `cleanupsKept`
counts accepted cleanups. A short clip can have too little call audio to
qualify. A complete recording can also have speech and timing information
unavailable to this two-file check.

`PIPIT_ECHO_STAGE=filter` or
`network` runs one stage of it alone, which is how the Swift port of DTLN-aec
was checked against onnxruntime (they agree to 7e-7 on a two-minute clip) and
how a change to either stage is checked again.

## Results

The [December 31 comparison](../results/2026-12-31-echo/README.md)
covers 200 synthetic clips and 300 real-device recordings. It includes
the two stages of Pipit's filter, the earlier WebRTC AEC3 pass, the
other candidates and the audio Pipit would keep after the two-file check.

The older tables used a different word count. The current scorer matches
each reference word once and counts only minutes with a local reference
when calculating the rate of lost words.
