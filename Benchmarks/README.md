# Pipit benchmarks

`pipit-eval bench` runs a complete Pipit processing pipeline and compares its
meeting output with published reference transcripts. The benchmark covers
transcription, speaker separation, attribution, chunking, and transcript
assembly together.

`pipit-eval voice-bench` checks whether Pipit recognises people across meetings
and keeps overlapping speakers separate. See [Voice matching](#voice-matching).

`pipit-eval summaries` scores the summary and notes a language model writes
from a transcript. See [Summary evaluation](#summary-evaluation).

`Benchmarks/audit/audit.py` audits Pipit's transcripts of your own recorded
meetings against on-device reference transcribers, with nothing leaving the Mac
by default. See [Meeting audit](audit/README.md).

## Repository data

| Path | Contents |
| --- | --- |
| `ground-truth/*.json` | Reference speakers, turns, words, and word timings |
| `manifest.json` | Corpus files, checksums, partitions, windows, and suite rosters |
| `baselines.json` | Recorded results keyed by engine, diarizer, and case |
| `summaries/transcripts/*.txt` | Full AMI meeting transcripts in the form Pipit sends a model |
| `summaries/truth/*.json` | Answer keys: action items, decisions, open questions, and topics |
| `summaries/human/*.json` | The summaries the AMI annotators wrote, kept for comparison |
| `results/` | Dated benchmark runs kept as records, with commit, versions and transcripts. See [Recorded results](results/README.md) |
| `synthetic/` | Generator for invented meetings voiced by Gemini text to speech. See [Synthetic meetings](synthetic/README.md) |
| [Live transcription](live/README.md) | Replay a two-track call to check displayed words, short replies and the delay before text appears. |
| `engines/` | Runs other speech engines on single tracks, scores their words and word timings, and serves `--engine external:<name>` |

Audio is downloaded into `~/Library/Caches/pipit-bench`. The repository contains
no recordings. CI rejects committed audio files.

## Suites

| Suite | Cases | Purpose |
| --- | ---: | --- |
| `ami-core` | 14 | Regression coverage across AMI excerpts and full meetings |
| `ami-excerpts` | 12 | Faster AMI accuracy checks without full-meeting chunking |
| `ami-long` | 2 | Full meetings and chunk seams |
| `ami-single` | 1 | One real case for benchmark runner checks |
| `ami-overlap` | 6 | AMI meetings with 38% to 46% overlapped speech |
| `icsi` | 4 | Six to nine speakers with 28% to 39% overlap |
| `notsofar` | 5 | Recent office meetings with 4% to 46% overlap |
| `deciding` | 14 | Held-out cases used to compare engines |
| `calls` | 30 | Simulated two-track calls: a microphone track with laptop-speaker echo and a remote track, aligned or not |

Use `deciding` when ranking one engine against another. Some `ami-core` and
`ami-overlap` cases appear in published training data for local models. Those
suites can detect a regression in one fixed configuration, but they cannot
support a fair model ranking. `manifest.json` records each case as `ami-train`,
`ami-dev`, `ami-eval`, `excluded`, or `clean`. Tests restrict `deciding` to
`ami-eval` and `clean` cases.

## Voice matching

Run both speaker passes locally on the same recordings.

```sh
scripts/fetch-bench-audio.sh deciding
scripts/eval.sh voice-bench --out bench-scratch/voices.json
```

The command builds five voice profiles in a temporary store. It uses solo
speech from the annotated turns of `EN2002a` and `IS1009a`. Each person has
at least 45 seconds of speech. The test uses later meetings `EN2002b`,
`EN2002d` and `IS1009c`, where three other speakers have no profile. All
speakers in the five NOTSOFAR meetings are strangers. The command checks
the recording hashes, learns nothing from test audio and removes the
temporary store when it finishes.

Each meeting gets two rows. The live row runs a single speaker pass on the
whole clip and measures the final labels. The finished row runs the after-call
diarizer and matcher. Both rows record which diarizer actually ran. Use
`--live-only` to skip the finished pass. Add `--seconds 60` to test the
first minute of each scored clip with the same enrolment audio. The scorer
cuts the recording and reference turns together and drops words cut in
half. Each row includes the audio duration and actual model used.
`livePassSeconds` includes model loading and naming. It measures one
speaker pass, so it cannot tell you when a name first appeared on screen.

- **Voice matching** uses speech with one reference speaker. For a known
  speaker, Pipit can give the correct name, give a wrong name or miss the
  name entirely. If Pipit gives both the right and a wrong name while only
  one person speaks, the frame counts as wrong. For strangers, the error
  is giving them any name.
  `falseNameFrames` also counts names that belong to nobody speaking during
  overlap or silence.
- **Separation** pairs each detected voice with at most one reference speaker
  and vice versa. The JSON counts 10 ms frames per speaker. If two people
  speak for a second and Pipit detects one, it covers 100 of 200 frames.
  `separated` counts how many frames also match the paired speaker. `extra`
  counts voices beyond the reference count. `all` includes the entire clip
  and `overlap` isolates the times when at least two people spoke.
- **Overlapping words** use the same words that the transcript attribution
  score excludes. At each word's midpoint, `overlapWords` counts one correct
  label, one wrong label, multiple possible labels or no label.
  `liveWordNames` puts every reference word on its own line and asks the live
  transcript which name it would show. `liveOverlapWordNames` reports the
  same counts just for words that overlap another speaker. A word counts
  once even if several other people speak during it. These checks hold word
  timing fixed to isolate speaker errors. Use `bench` to measure transcription
  errors.

For a spot check, `bySpeaker` gives the first wrong name on solo speech in
seconds from the clip start. Add the reference file's `windowStart` (zero
for a full meeting) to find the same point in the downloaded audio.

## Simulated calls

Every other suite imports one recording as a file on the microphone track.
That skips what a real call goes through: the echo canceller, the speech
evidence and the rule that the microphone track belongs to the local person.
The `calls` suite imports two tracks as a generic call, so those stages run.

The generator in `Benchmarks/calls/` builds each case from the per-person
headset channels of five held-out AMI meetings (`ami-eval` or `clean`):

- One participant is the local person, chosen from `calls.seed` in
  `manifest.json`. Everyone else is on the remote track.
- Each headset channel is gated to its owner's reference speech: it is silent
  more than 0.25 s from the owner's words, and a pause shorter than 0.6 s is
  kept. A headset also hears the other people in the room, at 7 dB to 32 dB
  below its owner when they speak alone in these meetings. Generator version 3
  mutes each headset where another participant has a word and its owner has
  none within 0.1 s. Earlier versions applied this extra mute only to the
  local headset. The margin protects word edges when annotations are slightly
  off. The generator checks that the mute leaves every annotated owner sample
  intact. The remote track mixes the other headsets through Opus.
  `case.json` reports the other speakers' time before and after the mute
  separately for `localChannel` and each headset in `remoteChannels`. These
  times count exposure to other voices. They do not measure audibility.
- The microphone track is the local channel plus the remote track played
  through a simulated laptop speaker: a high-pass and soft clip, a playback
  delay, and a synthetic room impulse response.
- Each variant fixes the echo level by the correlation Pipit's own measure
  (`EchoCancellationPass.measureAlignment`) reads between the two tracks:
  `headphones` adds no echo, `laptop` targets 0.69 and `laptop-strong` targets
  0.89. Those two numbers are the median and the 90th percentile of the same
  measure over real calls recorded on laptop speakers; the recordings are kept
  outside the repository, so the targets cannot be rechecked from here. The
  generator searches the echo gain until its copy of that measure lands within
  0.002 of the target. It then reads the 16-bit files it wrote, records that
  correlation and the echo power against the local voice (`echoToLocalVoiceDB`)
  in `case.json`, and exits with an error when the stored correlation is more
  than 0.003 from the target (the search tolerance of 0.002 plus room for the
  rounding that 16-bit storage adds) or more than 0.01% of a track's samples sit at
  full scale.
- `laptop-meet` has the `laptop` audio and also writes `sensors.raw.json`, the
  record a browser reader would keep on a Google Meet call, and the bench runs
  it as a Meet meeting. The generator replays the extension's speaking tracker
  on the reference turns: a 500 ms poll, the newest voice taking the floor, a
  1.5 s hold, so one person holds the floor at a time, a turn ends at the first
  poll that names someone else, and a brief interjection does not take the floor
  from a long turn. The record lists every remote speaker under the reference speaker's name,
  writes the local person's tile as "You" with the self flag, the way the
  extension does for an English-locale client, and has no mute state, like the
  real ones. The poll and hold times
  and the share of dropped remote turns are the `sensors` numbers of that
  variant in `manifest.json`. The poll and hold are the extension's own
  constants; the dropped share is chosen, not measured.
- `laptop-far-end-late` and `laptop-far-end-dropouts` put the two tracks out
  of line. Both reach the `laptop` echo level, so a difference from `laptop`
  comes from the alignment. "Far end" in these names is an older term for the
  remote track, kept because the names are the cached case folders and appear
  in recorded results.
  - In `laptop-far-end-late` the call audio begins 1.12 s after the microphone,
    and the bench imports it at that start time, the way a capture stamps a
    track that opened late. A remote track opens on the first audio the call
    app plays, so nothing is played before then and the microphone holds no
    echo there. Remote words in those 1.12 s are lost with it.
  - In `laptop-far-end-dropouts` the microphone is the `laptop` one, byte for
    byte. The remote file loses whole capture buffers (one to four buffers of
    512 frames at 48 kHz) at random moments, 13 ms of audio per minute, with
    nothing in their place, so it slides earlier against the microphone as the
    call goes on: 85 ms to 117 ms by the end of a six-minute window and 395 ms
    by the end of the 30-minute one. The pipeline is not told about the losses,
    as in the app.
  - `case.json` records the start, every loss, and the correlation Pipit's
    measure reads on the file as recorded (`farEnd.correlationAsRecorded`). The
    echo target is checked against what the speakers played.

  The numbers come from `Benchmarks/calls/measure_alignment.py`, run over 197
  meetings recorded on one Mac. It reads each meeting's `raw/manifest.jsonl`,
  where every segment records its first frame's host time and its frame count,
  and stops at the first pause. The recordings stay outside the repository; the
  script prints only counts and percentiles.
  - Start offset: the call audio started a median 0.04 s after the microphone, and
    1.12 s is the 90th percentile of the absolute offset (the largest was
    64 s). Of the 20 offsets over a second, 14 had the call audio starting later,
    the direction the variant takes. A microphone that starts later is not
    simulated.
  - Steady clock drift between the two tracks was negligible on that Mac: at
    most 2.5 parts per million, 6 ms over a whole meeting. A microphone on its
    own clock, such as a USB one, can drift where these did not, and no
    variant models that.
  - Lost buffers do move the tracks apart. The capture pads a gap only from
    50 ms up, so shorter losses on the call audio leave the rest of the track
    early. In 81 of the 197 meetings the call audio slid earlier this way, and
    13 ms per minute is the 95th percentile of that rate. The sizes and their
    weights are the counts of steps under 50 ms seen between segments, rounded
    to the nearest one to four buffers; each sits within 5.2 ms of a whole
    number of buffers. The 11 steps that round to five buffers (48 ms to 50 ms)
    are left out, since one loss that long would have been padded. A step
    between two segments can add up several losses inside one 30 s segment, so
    the variant's single losses may run larger than real ones while the rate
    stays the same.
- `--attribution` on `bench` and `reprocess` chooses how a meeting client's
  speaker record and the diarizer share the call audio: `current` (the app),
  `diarizer-names` (the record only names clusters), `sensor-first` (turns
  label words before clusters do) and `strict-names` (`current` with the
  narrower rule for which participant a cluster is that the app used before:
  half of the whole cluster). The app always runs `current`. Only
  `bench` and `reprocess` accept the flag, and `reprocess` refuses a mode other
  than `current` on a meeting in the app's own archive. Each bench row records
  the mode, how many remote words sit under a speaker with no name, and, on a
  call case, how many remote content words sit under the right display name, a
  wrong one or none (`farEndNames`). Those counts take the words of the
  transcript that match a remote reference word within three seconds, and
  compare the speaker's display name with the reference speaker's name, which is
  what the simulated record uses.
- Scoring method. The scorer counts a speaker per person, as the app shows it:
  when a case's speaker map names several keys with one display name, they are
  one speaker, and two people who share a name are also one. Rows from this
  scorer carry `"speakerGrouping": "display-name"`. Rows without that field
  were scored per speaker key, so on a case where the speaker map names its
  speakers their speaker count, cpWER and attribution are not comparable with
  rows that have it. Compare only rows with the same `speakerGrouping`, and
  re-run a baseline before gating on it.

Build and run it:

```sh
scripts/fetch-bench-audio.sh calls
Benchmarks/calls/generate.py          # writes ~/Library/Caches/pipit-bench/calls/<case>/
scripts/eval.sh bench --suite calls --engine parakeet --diarizer local --out calls.json
Benchmarks/calls/measure_alignment.py ~/Documents/Pipit/Meetings   # recheck the start offset and loss figures
```

`generate.py --verify` also runs `pipit-eval aec` on each case and compares its
`alignmentCorrelation` with the generator's number. The generator is
deterministic for one ffmpeg, libopus and SciPy build. The manifest pins the
headset inputs. The [baseline gate](#baseline-gate) also checks the generated
tracks because those libraries can differ between machines.
Run the Python tests from the repository root (they need
ffmpeg for the codec cases and skip those without it):

```sh
uv run --with numpy --with scipy --with soundfile python -m unittest discover -s Benchmarks/calls
python3 -m unittest discover -s Benchmarks/engines -p test_call_inputs.py
```

### Comparing engines after the remix

Regenerate the calls and use a fresh `ENGINE_RUN` directory for
`Benchmarks/engines/make_inputs.py` and the engine runners. To use a separate
audio cache, set `PIPIT_BENCH_AUDIO` to the directory containing `calls/`.
The input builder checks the call files against their recorded hashes and
refuses to reuse old transcripts when the inputs change. The scorer checks
each audio hash again. Compare engines on the same generation of audio.

Overlapping voices can still leak between headsets. For AMI tracks with word
times, `score.py` lists positions to listen to in `possibleBleedSeconds` in
`scores.json`. A word of at least three letters matches the opposite track
within half a second and has no such match on the expected track. A null
value means the run supplied no usable word times. A match can be a
coincidence. The word error rate still counts all errors.

Two numbers are added for each call case, both per minute of the scored
window. They follow `Benchmarks/aec/metrics.py`:

| Metric | Meaning |
| --- | --- |
| `farEndWordsUnderLocalPerMinute` | Transcript words labelled as the local person that match a remote reference word within 3 seconds and match none of the local person's own. Words under 3 letters and common function words (articles, pronouns, "yeah", "okay" and similar) are skipped, so this count leaves those out. A transcript word is not paired with a reference word, so one word can count against several |
| `localWordsLostPerMinute` | The local person's reference words that no transcript word accounts for. A transcript word accounts for at most one reference word: it has the same text, starts within 3 seconds, and carries any label. Every word is counted, function words included, so a mislabelled word is not lost here |

The table groups cases by variant and prints the correlation the cleaner
measured before cleaning (blank when it left the track alone), the correlation
the generator recorded for the case, and the echo power against the local voice
in dB. A `*` after a variant marks simulated sensors.

How far to trust the suite: it holds five meetings from two speaker groups in
six variants, and the variants share each meeting's audio. Use it to catch a
regression in a fixed configuration, not to rank engines or models.

`localWordsLost` is mostly recognition error, not speech the pipeline dropped.
It counts any reference word whose text is not written within 3 seconds, so
hesitations (um, uh, mm), cut-off fragments, spelled-out letters, numbers the
engine writes as digits and ordinary misrecognitions all count. On the
headphone variant, which has no echo, the same engine run directly on the
unprocessed microphone file loses 9.8% of the local person's words across the
five meetings; the pipeline's 12.3% adds the canceller, the audio codec and the
rule that removes runs of echo words from the transcript. Read the figure as a difference between runs, not as the
share of the person's speech that is missing.

What stays different from a real call: the local voice is a close-talk headset
with no room sound, and even the `headphones` variant's microphone still
carries the other participants' voices where they overlap the local person's
words, which a headset on a real call would not pick up; the
tracks are aligned to the sample before the echo delay except in the two
misaligned variants, which model a late start and lost remote buffers but no
steady clock drift (none was measured on the one Mac), no loss on the microphone
track and no microphone that starts after the call audio;
there is no packet loss in the codec and no gain control; every meeting has
four participants; and the local person's share of speech is fixed by the
meeting, so reaching a very high echo correlation takes a louder echo than a
real call would have.

## Brief replies

To check whether a transcriber misses a single word surrounded by silence,
generate the clips once on macOS with `uv` and the system speech voices.
Listen to the WAVs before comparing builds. Use the same folder each time.
The scorer checks the audio hashes and writes each prediction to the result file.

```sh
./scripts/build.sh debug --product pipit-eval
Benchmarks/engines/check_replies.py generate .build/replies
Benchmarks/engines/check_replies.py score .build/replies --binary .build/debug/pipit-eval --out .build/replies.json
```

The default engine is `cohere-2-clean`. Pass `--engine cohere-2` to check the
verbatim transcript. The report counts exact replies and how many have both
word boundaries within 250 ms of the rendered speech. It reports pickup of a
distant announcement separately from words on noise or silence.

For a volume comparison, run `generate .build/levels --levels` and score that
folder separately. Each of ten utterances has two versions, 15 dB apart,
over identical noise. Treat them as pairs when comparing results. A change
in the default set can reflect both the voice level and the noise level.

## Smoke check

The smoke fixture uses local `say` voices. It checks command wiring and
transcript assembly without a corpus download:

```sh
scripts/make-bench-smoke.sh /tmp/pipit-bench-smoke
scripts/eval.sh bench \
  --truth /tmp/pipit-bench-smoke/smoke.json \
  --engine parakeet
```

The fixture has alternating speakers and no overlap. Use a real suite to test
overlap handling, chunk seams, or accuracy.

## Run a suite

Download the required audio, then run the benchmark:

```sh
scripts/fetch-bench-audio.sh deciding

scripts/eval.sh bench \
  --suite deciding \
  --engine parakeet \
  --diarizer local \
  --out /tmp/parakeet.json \
  --repeats 3 \
  --keep-scratch
```

Useful options include:

- `--diarizer local` runs what the app ships for a finished meeting: Nemotron 3
  Diarization, with the offline VBx diarizer when Nemotron is not installed or
  fails. Nemotron's answer is kept when it fills all eight speaker slots. `--diarizer vbx` runs the VBx diarizer alone, the previous
  behavior. `nemotron3` runs Nemotron with no fallback.
- `--engine parakeet-ultra` runs Parakeet Ultra, a post-trained Parakeet TDT v3
  that FluidAudio loads as `AsrModelVersion.ultra`. It is a bench candidate and
  the app does not offer it. The install is 603 MiB.
- `--engine cohere-2-nano` and `--engine cohere-2` run Cohere Transcribe 2 the
  way the app does, from FluidVoice's 8-bit Core ML builds (508 MB and 2.1 GB),
  with the transcript wording the settings hold.
- `--engine external:<name>` runs a speech model that has no Swift port
  through the rest of the pipeline. Each track goes to
  `engines/transcribe_file.py`, which runs the mlx-audio engine `<name>` from
  `engines/run_mlx_engine.py` and returns timed words. Set
  `PIPIT_EXTERNAL_PYTHON` to an interpreter with the packages in
  `engines/requirements.txt`. The app never uses it.
- `--repeats N` runs each configuration several times and compares the mean.
- `--resume` continues an output file and skips completed runs.
- `--keep-scratch` preserves meeting folders, raw model output, and transcripts.
- `--baseline Benchmarks/baselines.json` enables the regression gate.
- `--allow-missing-baseline` permits exploratory cases without recorded results.

The output file is updated after each case. A stopped campaign can resume
without repeating completed model calls.

## Metrics

| Metric | Meaning |
| --- | --- |
| `wer` | Word error rate over the serialized transcript |
| `werNoFiller` | WER after removing hesitation sounds and truncated reference words |
| `werConversational` | WER after also removing conversational backchannels |
| `cpWer` | Per-speaker WER after the best one-to-one speaker assignment |
| `tcpWer` | Per-speaker WER with a five-second word timing constraint |
| `attribution` | Word ownership under a strict one-to-one speaker mapping |
| `der` | Diarization error after split clusters are merged by reference speaker |
| `derStrict` | Diarization error under the strict speaker mapping |
| `repeatedNgrams` | Repeated 8-word passages that indicate loops or bad chunk seams |
| `rtfx` | Processing speed relative to recording duration |

Use `tcpWer` as the main result for overlap-heavy suites. It charges missed
overlapped words, words assigned to the wrong speaker, and timing errors in one
measure.

Serialized WER has an ordering floor because simultaneous speakers must be
written in one sequence. The report includes `orderingFloorWer`, speech
coverage, attribution coverage, overlap ratio, and words per minute so each
result carries its main qualifiers.

DER can exceed 100%. False alarm duration has no upper bound relative to the
reference speech duration.

## Baseline gate

Run the saved transcript checks with the local models and Nemotron 3
installed. Use a separate output directory for generated audio to keep
older mixes available.

```sh
scripts/fetch-bench-audio.sh deciding
scripts/fetch-bench-audio.sh calls
CALL_AUDIO="$PWD/bench-scratch/current"
Benchmarks/calls/generate.py --out "$CALL_AUDIO/calls"
scripts/bench-campaign.sh check --audio-dir "$CALL_AUDIO"
```

The command writes fresh results to a new folder under `bench-campaign/` and
exits nonzero if either suite fails. It checks Cohere 2, Cohere 2 Nano and
Parakeet on the 14 `deciding` meetings and the 30 `calls` variants. On macOS
26 and later it also checks Apple on `deciding`. CI checks the baseline
coverage without running the models.

The December 31, 2026 limits come from one run per case at `bb87f2c` with
default wording and attribution. The first call results predate the
`callFiles` field. Their track hashes came from the verified version 3
case files. The 11 extra Parakeet cases from `ami-core` are regression
controls only. They stay outside the model comparison.

Two Parakeet results exceeded the previous limit for filler-stripped word
error. `MTG_32046` rose from 9.99% to 11.58% and `TS3005a` from 28.08% to
29.62%. Both scores held across two more runs with the same audio and
reference words. The original scorers (`dbc07e0` and `a7bc112`, respectively)
gave the same scores on the new transcripts. The [December 7 run](results/2026-12-07-cohere-transcribe-2/pipeline-deciding.json)
already showed 11.58% for `MTG_32046`. The cause of the transcript changes
remains open.

The gate compares the actual models, speaker grouping and attribution mode.
For calls it checks both track hashes and any simulated speaker record.
If these differ, or a resumed call lacks hashes, run the suite again with
matching inputs and a new output file. Use a separate baseline for live
engines or a different mix.

A gated case needs a matching baseline entry. Default tolerances use absolute
percentage points:

| Metric | Allowed regression |
| --- | ---: |
| `werNoFiller` | 1.5 points higher |
| `attribution` | 1.0 point lower |
| `der` | 2.0 points higher |
| `tcpWer` | 2.0 points higher |

Repeated 8-grams use a fixed budget from the baseline. A case may not produce
more repeated passages than its recorded result. Improvements do not fail the
gate.

For repeated runs, numeric comparisons use the mean. The repeated 8-gram check
uses the worst run.

### Refreshing the limits

Review any regressions before updating the file. From a complete check
that includes Apple, set `RUN` to the folder the command printed.

```sh
python3 scripts/build-bench-baselines.py --shipping-calls "$CALL_AUDIO/calls" \
  "$RUN/deciding.json" "$RUN/calls.json"
```

The generator keeps the tolerances and refuses missing cases, mismatched
inputs or a higher repeat budget. For a smaller
experiment, pass `--out bench-scratch/experiment.json` without
`--shipping-calls` to write a separate set of numeric limits.

Refresh the separate Parakeet controls with `--ami-controls`. The generator
keeps the `deciding` scores for the three meetings both suites share.

```sh
scripts/fetch-bench-audio.sh ami-core
scripts/eval.sh bench --suite ami-core --engine parakeet --diarizer local \
  --out bench-scratch/ami-core.json
python3 scripts/build-bench-baselines.py --ami-controls bench-scratch/ami-core.json
```

## Summary evaluation

`pipit-eval summaries` sends each meeting in `summaries/transcripts` through the
client the app would use for a model, with the app's summary prompt, and scores
the answer against `summaries/truth`:

```sh
scripts/eval.sh summaries \
  --model ollama:qwen3.5:4b \
  --model openai:gpt-6-luna \
  --repeats 3
```

`--instructions FILE` scores a draft of the prompt without rebuilding. A model
is `provider:model` with provider `openai`, `openrouter` or `ollama`,
`custom:<base url>|<model>` for any chat completions server, or
`apple:on-device` and `apple:private-cloud` for Apple's Foundation Models on
macOS 27. The Private Cloud Compute model answers only in a build that holds
Apple's entitlement for it. OpenAI and
OpenRouter keys come from `OPENAI_API_KEY` and `OPENROUTER_API_KEY`, or from
the keys Pipit stores in the keychain.

Each answer key lists every action item, decision, and open question in its
meeting with the line it rests on. A model wrote the keys from the transcripts
alone, and they were then checked by hand against the transcripts. Items the
AMI annotators also listed carry `must_find`. The annotators' own summaries
list far fewer items, a median of two action items per meeting, so they set a
floor rather than the key.

Scoring has two parts:

- Matching. A sentence embedding model proposes which of a model's items say
  the same thing as a key item of the same kind, and the pairing is one to
  one. The default is `hindsight-ai/hs-embed-1`, run on this Mac by
  `scripts/embed-texts.py` through `uv`; `--embedder ollama:<model>` names a
  model Ollama serves instead. Embeddings find items about the same subject
  but cannot tell a decision from its opposite, so when there is a judge it
  confirms each proposed pair and only confirmed pairs count. Each run in
  `runs.json` lists the key items found and missed, the pairs the judge
  rejected, and the items that matched nothing.
- A judge, `openai:gpt-6-luna` unless `--judge` names another, and none with
  `--no-judge`. Besides confirming pairs it checks the overview, whether each
  note is true to the transcript, whether the notes cover each key topic, and
  whether items that matched nothing were said or made up. Every result
  records the judge and the version of its instructions. Compare scores only
  when both match.

The command prints three tables: what each model found, the judge's grades,
and reliability. Answers, verdicts, and embeddings are kept in the output
folder, `bench-scratch/summaries/<time>` unless `--out` names one. A rerun with
the same `--out` only asks for what is new.

Rebuild the transcripts and human summaries from the pinned annotations:

```sh
scripts/fetch-bench-audio.sh --annotations ami
python3 scripts/build-summary-transcripts.py \
  --annotations ~/Library/Caches/pipit-bench/ami_public_manual_1.6.2.zip \
  ES2004a ES2004b ES2004c ES2004d IS1009b IS1009c IS1009d TS3003b TS3003c TS3003d
```

## Data provenance

`scripts/fetch-bench-audio.sh` downloads recordings and annotation archives at
pinned revisions and verifies their SHA-256 checksums. The benchmark cuts
excerpt windows with AVFoundation.

Ground truth comes from these sources:

- [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/), manual
  annotations version 1.6.2
- [ICSI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/icsi/), core NXT
  annotations version 1.0
- [NOTSOFAR-1](https://huggingface.co/datasets/microsoft/NOTSOFAR), evaluation
  release `240825.1_eval_full_with_GT`

The derived word text, timings, and speaker identifiers, and the summary
transcripts, human summaries, and answer keys derived from AMI, are
distributed under the source corpora's Creative Commons Attribution 4.0
licenses. The recordings
remain in the local cache and are not redistributed.

Regenerate the committed truth with `scripts/build-bench-truth.py`. The script
reads pinned annotation data and selects windows deterministically. Review the
resulting diff and run the benchmark tests before replacing ground truth.

## Scorer validation

The Swift cpWER and tcpWER implementations are checked against MeetEval with:

```sh
scripts/check-scorer-against-meeteval.py \
  --truth Benchmarks/ground-truth/ES2002b.json \
  --scratch /tmp/ES2002b-parakeet-local \
  --out /tmp/parakeet.json
```

Scorer tests also cover exact transcripts, known deletion rates, shuffled
speaker labels, split clusters, filler handling, timing collars, and baseline
failures.
