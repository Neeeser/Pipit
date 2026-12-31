# Echo cancellation on 500 public clips

Pipit's filter removed more echo than the previous WebRTC pass on synthetic
clips and kept more of the local speaker's words. On real devices it let
through fewer remote words. WebRTC preserved slightly more local words on
the local-only recordings. These results support keeping the current
filter. The recordings are too short to estimate how often Pipit keeps
the original microphone on whole meetings.

The highest synthetic signal score came from the standalone 2.7K LocalVQE
filter followed by DTLN 512. It matched 80.4% of local words and leaked
0.03 remote words per minute. On real devices its leak rate rose to 0.82
compared with 0.56 for Pipit. During simultaneous speech alone, WebRTC
had a small lead over Pipit (1.47 vs 1.57 leaks per minute).

## What reaches the transcript?

The two-file check scores two versions of the same recording. **Pipit
filter** is the cleaned microphone. **Pipit after fallback** uses the original
microphone when Pipit declines the cleanup. This distinction matters most
on short recordings.

The check needs at least 40 active quarter-second windows of call audio.
Only 13 of the 200 ten-second synthetic clips qualified. On real devices,
Pipit accepted 82 of 100 remote-only recordings and 83 of 100 with both
voices. It left all 100 local-only recordings untouched. This explains the
100% local word match after fallback on the real set. No clean local
reference exists for the simultaneous voices on that set. A full meeting
also supplies a longer timeline and can supply additional timing evidence.

## Filter comparison

The synthetic set has 200 clips (33.3 minutes) with nonlinear echo and a
clean local recording. The real set has 300 recordings (57.2 minutes) from
100 devices. Each device recorded the local speaker alone, the remote
speaker alone and both talking together.

- **Kept** is the share of words recognized in the local reference that
  Parakeet also recognized in the output within three seconds. Each output
  word can match once. On the real set this uses only local-only clips.
- **Leaks** counts output words that match the remote track after matching
  the local reference, per minute of audio. The real set also has a separate
  rate for simultaneous speech. A shared word there can look like a leak.
- **Local signal** is mean SI-SDR in dB. Higher means the audio more closely
  matches the clean local voice after aligning the filter delay.
  **Echo removed** is the median level reduction in dB on real remote-only
  clips while the remote track is active. Higher is better for both.

| Filter | Synthetic kept | Synthetic leaks/min | Local signal | Real kept | Real leaks/min | Both talking, real leaks/min | Echo removed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Pipit filter | 77.4% | 0.09 | 14.27 | 96.1% | 0.56 | 1.57 | 39.74 |
| Pipit after fallback | 41.4% | 28.62 | -0.22 | 100.0% | 7.49 | 4.88 | 38.21 |
| Adaptive stage alone | 62.0% | 15.18 | 3.64 | 100.0% | 32.49 | 8.43 | 7.05 |
| Network stage alone | 78.7% | 0.09 | 13.37 | 96.1% | 0.89 | 1.57 | 45.64 |
| WebRTC AEC3 | 62.6% | 0.12 | -0.89 | 97.8% | 0.80 | 1.47 | 32.91 |
| DTLN 128 | 74.5% | 0.57 | 11.66 | 96.8% | 1.19 | 1.68 | 42.23 |
| DTLN 256 | 80.8% | 0.15 | 12.63 | 95.4% | 1.10 | 1.73 | 44.21 |
| DTLN 512 | 82.6% | 0.12 | 13.46 | 96.6% | 0.89 | 1.57 | 45.20 |
| LocalVQE 1.2 (1.3M) | 76.3% | 0.09 | 8.80 | 95.9% | 2.03 | 1.68 | 63.67 |
| LocalVQE 1.3 (4.8M) | 77.7% | 0.63 | 9.94 | 96.3% | 13.85 | 1.47 | 56.08 |
| LocalVQE 1.4 (2.7K) | 66.8% | 16.17 | 5.52 | 99.2% | 30.41 | 5.23 | 10.51 |
| LocalVQE 1.4 (200K) | 73.0% | 2.01 | 9.24 | 97.3% | 3.67 | 1.68 | 32.80 |
| 1.4 (2.7K) + DTLN 512 | 80.4% | 0.03 | 14.65 | 96.6% | 0.82 | 1.63 | 41.90 |
| 1.4 (200K) + DTLN 512 | 78.4% | 0.09 | 13.01 | 95.3% | 0.77 | 1.57 | 58.09 |
| 1.4 (200K) + DTLN 256 | 78.8% | 0.06 | 12.53 | 95.5% | 0.84 | 1.57 | 55.39 |

The two isolated stages use Pipit's alignment. The standalone LocalVQE and
DTLN candidates use their own processing. The WebRTC row uses the original
alignment and pass from `aa42831`. Only the fallback row applies a cleanup
decision. The stored scores include Microsoft's AECMOS estimates of echo
and other artifacts. Several runs shared the machine, so processing times
are unsuitable for comparing speed.

## How much does the recognizer matter?

The recognizers ranked Pipit and standalone DTLN 512 differently. On
synthetic clips, Parakeet matched more local words with DTLN (82.6% vs
77.4%). Nano matched more with Pipit (91.8% vs 90.4%). All 1,000 pairs
of filter outputs matched sample for sample across the two runs.

A word can be missing from a recognizer's output even when it is audible.
On synthetic clip `syn0`, Parakeet returned no words from DTLN 512.
Cohere 2 Nano returned ten. The same audio went to both recognizers.
On the clean synthetic references, Parakeet returned words for 168 of 200
clips and Nano for all 200. The recognizer changes the reference as well
as the result. These percentages measure agreement with that reference.

| Recognizer | Filter | Synthetic kept | Synthetic leaks/min | Real kept | Real leaks/min |
| --- | --- | ---: | ---: | ---: | ---: |
| Parakeet | Pipit filter | 77.4% | 0.09 | 96.1% | 0.56 |
| Parakeet | Pipit after fallback | 41.4% | 28.62 | 100.0% | 7.49 |
| Parakeet | DTLN 512 | 82.6% | 0.12 | 96.6% | 0.89 |
| Cohere 2 Nano | Pipit filter | 91.8% | 0.03 | 99.6% | 0.63 |
| Cohere 2 Nano | Pipit after fallback | 75.7% | 53.10 | 100.0% | 7.49 |
| Cohere 2 Nano | DTLN 512 | 90.4% | 0.06 | 98.4% | 0.94 |

A listening check on two public clips with simultaneous speech
(`device-013_dt` and `device-080_dt`) found audible local speech after
both WebRTC and Pipit. The remote voice was fainter with Pipit on those
excerpts. The scores cover the whole set. This listening check covers only
two examples, selected after looking at differences in the word counts.

## When the echo arrives early or late

The same 16 sources ran at three offsets. The check repeats each source
with echo alone, simultaneous speech, then local speech alone. Pipit kept
the cleaned audio in all 48 trials. The table shows medians. Local loss
should stay near zero.

| Echo relative to playback | Echo removed | Local loss | Local signal during overlap |
| --- | ---: | ---: | ---: |
| -30 ms | 36.16 dB | 0.00 dB | 18.33 dB |
| 0 ms | 35.27 dB | 0.00 dB | 17.28 dB |
| 70 ms | 35.80 dB | 0.00 dB | 16.32 dB |

## Reproduce the run

Use the [echo setup](../../aec/README.md) to fetch the public AEC Challenge
files and install the Python packages. Build the evaluation tool in release
mode. `provenance.json` records the app, harness and model revisions. The
LocalVQE CLI used the recorded submodule revision and a CPU build.

```sh
source .venv/bin/activate
./scripts/build.sh release --product pipit-eval
export PIPIT_EVAL="$PWD/.build/release/pipit-eval"
export VECLIB_MAXIMUM_THREADS=1 OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1
mkdir -p bench-scratch
git clone https://github.com/localai-org/LocalVQE.git bench-scratch/LocalVQE
git -C bench-scratch/LocalVQE checkout f53063c9eb2a85f96479867d1dd911dc3bf6319b
git -C bench-scratch/LocalVQE submodule update --init --recursive
cmake -S bench-scratch/LocalVQE/ggml -B bench-scratch/build -GNinja \
  -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_ACCELERATE=ON
cmake --build bench-scratch/build --target localvqe -j4
export LOCALVQE_BIN="$PWD/bench-scratch/build/localvqe"

unset PIPIT_ECHO_STAGE
for tier in synthetic real; do
  python Benchmarks/aec/harness.py --tier "$tier" --work bench-scratch/all
  for stage in filter network; do
    PIPIT_ECHO_STAGE="$stage" python Benchmarks/aec/harness.py \
      --tier "$tier" --candidates shipped --work "bench-scratch/$stage"
  done
  bash Benchmarks/results/2026-12-31-echo/webrtc-reference.sh \
    --tier "$tier" --work bench-scratch/previous
  python Benchmarks/aec/harness.py --tier "$tier" --work bench-scratch/nano \
    --candidates shipped,dtln512 --asr-engine cohere-2-nano --no-aecmos
done
python Benchmarks/aec/check_timing.py --limit 16 --work bench-scratch/timing
```

The run used several batches on identical case lists and included the
opening of every clip. Parakeet scored all candidates. Nano scored a subset
using the same samples, including the original filter files on real devices.
On 161 real clips the tracks differed in length.
The harness padded 100 playback tracks with silence and trimmed 61 to
the microphone length. All DTLN candidates ran again after fixing the
last incomplete 128-sample block. Every published output has the same
frame count as its microphone input.

- [Provenance](provenance.json) includes 1,216 source checksums. Each
  synthetic case uses its public file ID. Real device numbers follow the
  sorted device list in `real_cases` starting at 1. The suffixes `st`,
  `nst` and `dt` mean remote only, local only and both respectively.
- [Parakeet](parakeet-scores.json) and [Nano](nano-scores.json) include
  per-scenario summaries. To recalculate them, decompress the corresponding
  [Parakeet](parakeet-cases.json.gz) or [Nano](nano-cases.json.gz) file
  and pass each tier and candidate's rows to `harness.aggregate`. Count
  `decision == "cleaned"` for accepted cleanups. The files omit transcripts
  and word examples.
- [Delay scores](delay-scores.json) contain all 48 trials.
