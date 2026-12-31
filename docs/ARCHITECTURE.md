# Architecture

Pipit runs as one macOS process with separate modules for detection, capture,
storage, speech processing, and interface code. A small native host relays
browser events to the application.

## Modules

```text
PipitApp
└── PipitUI
    └── PipitServices
        ├── PipitDetection
        ├── PipitIntegrations
        ├── PipitLocalAI
        ├── PipitSpeakers
        ├── PipitAudio
        └── PipitCore

pipit-nativehost    browser event relay
pipit-cli           command line tool for people and agents
pipit-eval          benchmark and diagnostic tool
```

`Package.swift` owns those modules and the test suite. `Pipit.xcodeproj` is a
shell over the same package, generated from `project.yml`. It builds the app
bundle and the native host, and links the modules as package products.

`PipitCore` imports Foundation and contains decisions that do not require I/O.
It owns session policy, manifests, storage models, chunk planning, transcript
assembly, and recovery decisions.

The other modules own external resources and state. `PipitAudio` owns audio
devices and files. `PipitDetection` collects meeting evidence. Integrations own
system and network APIs. `PipitLocalAI` owns on-device speech models.
`PipitSpeakers` owns the local voice database. `PipitServices` connects those
modules to the application lifecycle.

## Meeting detection

Detection adapters report evidence from accessibility controls, window titles,
audio process state, and the browser sensor. They do not start or stop capture.
`SessionController` combines the evidence and owns the recording lifecycle.

```text
idle -> candidate -> recording -> reconnecting -> ended
          |                            |
          └-> discard                  └-> append another recording
```

A candidate starts both audio sources into a 15-second memory ring. Confirmation
creates the meeting directory and flushes the ring to disk. An abandoned
candidate leaves no files. Manual recordings ignore provider evidence.

When a call disconnects, Pipit closes the current recording and waits for a
rejoin. A rejoin creates another immutable recording under the same logical
meeting. Linking and separating recordings changes metadata and does not rewrite
audio.

## Audio capture

Pipit records two sources against the same host clock:

```text
microphone       -> AVCaptureSession -> SegmentWriter(mic)
meeting process  -> CoreAudio tap    -> SegmentWriter(system)
```

The streams stay separate during capture. Pipit aligns and mixes them after the
meeting using the host timestamps stored with each segment.

Neither source passes through the output device. The process tap is read through
a private aggregate that holds only the tap, so headphones, speakers, displays
and Bluetooth profile changes do not change its rate; buffers are labelled with
the aggregate's nominal rate. The microphone is captured from one device at
48 kHz Float32 with that device's own channels. `MicrophoneChoice` picks the
device, in order: the input the meeting application records from, when that is
unambiguous; the macOS default input; and, when the default is a Bluetooth
headset no other process has open, a wired microphone instead, because opening a
headset's microphone drops every application's output to its low-rate headset
profile. A device that delivers only digital zero is set aside for the meeting.
`mic_bind` and `remote_bind` in the manifest record what was chosen and why.

Audio callbacks copy buffers onto a private serial queue. File creation,
manifest writes, device rebuilds, and teardown run on the capture control queue.
Audio callbacks perform no file I/O.

The microphone and process tap use different health policies. Missing microphone
buffers indicate a failed input. A process tap may remain silent while its
application produces no audio. Pipit rebuilds the tap when the application
reports output and callbacks stop arriving, and when the callbacks keep arriving
carrying nothing but zero samples. Silence that survives that rebuild is
reported to the user.

Each track is written against the capture clock. When a source stops delivering,
the writer fills the missing time with silence, up to a bound, so the audio after
the hole is not placed early against the other track. That covers a stall that
began before the memory ring was flushed: the engine fills the time after the
ring's last packet if the source was rebuilt since, or if that packet is too
recent for a stall to have been reported yet. An older last packet comes from a
source that had gone idle, and the time after it can be the reconnect wait, so
nothing is written for it.

Capture writes 30-second CAF segments and appends lifecycle records to
`raw/manifest.jsonl`. Each segment records its own sample rate and frame count,
and timing anchors pair frame positions with capture-clock times. Reading a
track measures the rate each stretch really ran at from those anchors and reads
it at that rate, so a mislabelled stretch plays at its true speed; the meeting
then carries a `wrong_sample_rate` capture warning and keeps that track's raw
segments.
Recovery reads the manifest and file lengths, adopts complete audio after a
crash, and resumes the meeting from its last durable state.

## Storage

The default meeting root is
`~/Documents/Pipit/Meetings/YYYY/MM/<meeting>/`. Users can change it in
Settings.

```text
meeting/
├── transcript.md
├── recording.m4a
├── notes.md
├── summary.md
└── raw/
    ├── manifest.jsonl
    ├── audio/
    ├── api/
    ├── alignments/
    ├── metadata.json
    ├── transcript.raw.json
    ├── diarization.raw.json
    ├── sensors.raw.json
    ├── speakers.map.json
    └── transcript.json
```

That is a meeting recorded with **Keep raw files** set to Always (Settings, Diagnostics; `rawFileRetention`), and every meeting
recorded before that setting. With any other choice, seven days being the
default, Finder shows only the files a person opens:

```text
meeting/
├── transcript.md
├── recording.m4a
├── notes.md
├── summary.md
└── .pipit/
    ├── metadata.json, transcript.json, speakers.map.json, ...
    └── tracks -> ~/Library/Application Support/Pipit/Tracks/<meeting id>-<random>/
```

`tracks` holds what the meeting can be rebuilt from and does not need
afterwards: `segments/`, `audio/`, `original/`, `api/`, `alignments/`,
`transcript.raw.json` and `manifest.jsonl`. It is outside the meeting because it
is large and temporary, and a synced Documents folder would upload it. The link
lets every path work whichever side the files are on. The folder is left out of
Time Machine. When it cannot be made, `tracks` is a real folder in `.pipit/`.
Which layout a meeting has is chosen when it is created and never changes;
`MeetingLayout` finds it from what is on disk. Paths written as `raw/` in this
document are under `.pipit/` or `.pipit/tracks/` in such a meeting.

`RawFileRemover` deletes `tracks` once the chosen time has passed since
processing last finished. It looks when a meeting completes, at launch and every
twelve hours, and never touches a meeting with a `raw/` folder. The diarization,
sensor and speech records stay in `.pipit/`, because naming a speaker or clearing
a name reads which audio a voice was learned from.

`recording.m4a` cannot be made again after that, so it is checked first. Every
track has to decode to its full length. They are then mixed again into a separate
file, that mix is checked against the tracks, and the recording is compared with
it a tenth of a second at a time (`RecordingCompleteness`). A recording that
holds everything is left as it is, and one that falls short is replaced with the
new mix. Nothing is changed or deleted when a track is damaged, when the new mix
does not hold the tracks, when a track ran at another rate than its label, or
when a segment file is not in the manifest. `rawFilesRemovedAt` is written to
the metadata before anything is deleted, and an interrupted deletion is finished
later, or by a trim before it cuts.

The recording is compared with the cleaned microphone, which it was mixed from,
and not with the one as captured. Removing echo also removes room noise, so the
captured track is often audible where nothing was lost. The safeguard for the
person's own voice is the one the cleaning pass applies when it runs (below).

A copy of a meeting folder has the same link, so `tracks` records which `.pipit`
folder it was made for, by file number and volume. Anything that would change or
delete tracks first makes sure they are the meeting's own
(`MeetingLayout.ownRawFiles`). A copy is given its own. When the folder they were
made for no longer exists, the meeting was moved to another drive, and it takes
them over. When that cannot be told, because the drive is not connected or
cannot look a folder up by number (exFAT), it counts as a copy, and the set it
came with stays under `Tracks`, uncut by a later trim.

A link that leads nowhere, in a meeting synced from another Mac or restored from
a backup, means only that the tracks are not on this Mac. Nothing is recorded,
and a meeting not yet processed is left for the Mac that has them.

Without its tracks a meeting cannot have its echo removed, its speakers
re-analysed or its transcript rebuilt. Trim still works (below). Naming a
speaker still teaches their voice, from the vector stored during processing.
Correcting single lines changes the transcript and takes a voice away from the
wrong person, but teaches nothing, because that reads the track.

Moving a meeting to the Trash in Pipit moves its tracks into it first. Deleting
its folder in Finder leaves them under `Tracks`. They are not cleaned up, because
a meeting that cannot be found may be on a drive that is not connected or in
another meetings folder.

Source audio, manifest entries, raw model output, and imported originals are
immutable, except that Trim cuts them to the range the person keeps after they
confirm (see Trimming below) and that they are deleted as described above. Titles, notes, speaker mappings, and meeting metadata are mutable.
Markdown, summaries, and the mixed recording are derived files and can be
regenerated.

`recording.m4a` is aligned to the same timeline as `transcript.json`, so the
Meetings window plays it and follows the transcript word by word.
`PlaybackTimeline` lays the mixdowns of a call recorded in parts end to end and
maps a playback position to a recording, a turn, and a word.

Completed source tracks are compacted from CAF segments into AAC after Pipit
verifies their decoded duration. Segment deletion starts only after the archive
and metadata are durable. An interrupted compaction resumes during startup. A
meeting that failed only at its summary, which is written from the transcript,
is compacted at the next launch.

### Trimming

Trim cuts a finished meeting to a range the person picks in the player bar and
deletes the rest after they confirm. It works on a recording whose audio is
compacted, recorded in one run, and done processing; in a meeting recorded in
parts it moves only the start of the first part and the end of the last. A
meeting imported from a file is not offered Trim, because its original file in
`raw/original/` holds the whole recording.

A meeting whose tracks have been deleted is cut the same way with less to cut:
`recording.m4a` stands in for the tracks, and the assembled transcript is cut
rather than rebuilt. There is nothing to mix that recording from again, so if it
cannot be cut the trim stops and changes nothing.

`MeetingTrim` rewrites each file as a function of the old file and the range.
The track archives and the cleaned microphone are re-exported by position in
their own audio, and `recording.m4a` is cut with the same range at its own
sample rate. A range that keeps the end keeps each track to its last frame,
because the call audio can start later than the microphone and so end later than
the meeting's recorded length. Every time on the meeting timeline is clipped
and moved so the kept stretch starts at zero: raw and assembled transcripts,
diarization, sensor turns, speech evidence, the speaker map's line corrections
and cuts (a correction survives while any part of its line does), speaker
suggestions, and the manifest.

The manifest is cut by each track's position in its joined audio, the way the
archives are, not by capture time. The two agree only while a track has no gap
in it, so a recording with a stall or a crash tail would otherwise keep a
manifest that disagrees with its audio. A crash tail is clipped like any other
segment. The trimmed manifest's per-track lengths and first-frame times match
the new archives, and processing reads the meeting's length from it.

A cloud chunk is text only; its word timings are in `raw/alignments/`. The
alignment is cut with the chunk, and the chunk's text is rebuilt from the words
that remain. A chunk with no alignment keeps the words that fall wholly inside
the range when they are spread evenly through the chunk, so deleted speech is
not kept at the cost of dropping a word at each edge. The stored responses in
`raw/api/`, the summary, `transcript.md`, the folder suggestion (which quotes
the speech it was made from), the AI title and description and a cleaned
microphone with nothing left in range are deleted.

Speaker clusters keep their identifiers, so names given to them stay.

`MeetingTrimmer` writes every replacement beside the original and decodes the
new audio to check its length. It forces the replacements and their folders to
disk, then writes `raw/trim.journal.json`, which lists every replacement with
its size, every file to delete and the metadata change as absolute values. It
swaps the files in with the metadata last, through `updateMetadata` so only the
trim's fields change. The journal is the record that a trim is in progress. A
failure or quit in the swap leaves it; the pipeline finishes the swap straight
away, or at launch if that fails too. Each file is moved with `rename(2)`,
which replaces the target in one step; `replaceItemAt` parks the old file at
the staged path for a moment, and a stop there left the removed stretch in a
`.trimming` file. With `rename(2)` a staged file stops being there only by
being swapped in, so finishing treats a missing staged file as swapped when
the target exists, whatever has been written to the target since (a speaker
edit, for instance). A staged file that is present with a size other than the
one recorded is an error, unless the target already has that size, in which
case it is an old file left by an exchange and is deleted. A staged file and
its target both missing is an error.

Redoing the microphone, re-analysing speakers, regenerating the summary and
rebuilding the transcript refuse while the journal exists, and a second trim is
refused. Changes to who said what, and to speaker suggestions, are refused only
while the trim is still changing the files: from the first staged file until
the swap and the voice step are done. After that the files are where they will
stay, and edits are saved even though the journal remains until the transcript
is rebuilt and the meeting processed. Parked voice adjustments are made first;
an edit is refused with a reason only if one cannot be, and not at all when
there is no voice memory. A suggestion change that is skipped is logged, and
the suggestion shows again. At launch, `*.trimming` files left by a trim that
stopped before its journal was written are removed; a trim leaves
`raw/trim.staging` while it stages, so the sweep looks for that one file. A
journal written by an earlier build without an `id` reads with one made from
its creation time.

The pipeline keeps the job slot and the meeting's folder from the first swap
to the end of the voice step, and every other job that takes the slot checks
for the journal afterwards and stands down while it exists. A meeting
that ends up with an earlier first frame removed whole (the microphone ends
before the cut, the call audio starts after it) starts at the first frame that is
kept, and everything is moved to that start.

A meeting that still holds a legacy `mixed.caf` is refused, since the file
would be left whole. Notes in
`notes.md` are the person's own and stay; the confirmation says so.

After the swap the pipeline discards the decoded working copies in Caches and
the meeting's folder under `Application Support/Pipit/Backups`, where redoing
the microphone copies files that hold the removed stretch. It then moves the
voice memory (below), rebuilds the transcript, and processes the meeting again
from enrichment. A trimmed meeting (`trimmedAt` in the metadata) is not filed
by rules again; its folder is renamed once, after processing, to match its new
start, unless a job is in or waiting for the folder, in which case the launch
sweep does it. The journal is removed before that rename. A failure to rebuild the
transcript is reported apart from the trim, which has happened by then.

A track's first-frame time after a trim is its old first-frame time plus where
the cut starts in its joined audio, not the capture time of the first kept
frame, because the meeting timeline is a lead-in plus a position in the joined
audio and a gap in the capture clock would otherwise shift the track against
the other one. The first kept segment is stamped with it, including a crash
tail that had no start of its own, and the track's other segments move by the
same amount.

Voice profiles are stored separately at
`~/Library/Application Support/Pipit/Speakers/voices.sqlite`. Meeting folders
and exports contain no voice vectors. The store records what each vector was
derived from as spans of a meeting's seconds. A trim retracts the spans in the
removed stretch through the same path a correction uses, which drops a vector
that no longer stands on enough audio, then moves the rest by the start of the
cut (`SpeakerStore.trimEvidence`). The shift is recorded in the voice database in
the transaction that makes it, under the journal's `id` (a UUID, so two trims
never share one), so a repeat of the same trim does nothing. The same transaction removes the meeting's
speaker occurrence rows for clusters heard only in the removed stretch and
lowers the speech seconds of the others. When the voice database cannot be
reached, the adjustment is parked in `raw/trim.voice.json` and made at the next
launch; it does not keep the meeting locked.

Known limits of the voice memory: a cluster that is partly cut keeps the
embedding its occurrence row was made from, which was computed over the whole
meeting, and a vector that survives the retraction keeps a centroid that
includes the removed audio. The spans and the seconds are corrected; the
vectors cannot be recomputed without the audio. Occurrence rows for sensor
keys are not adjusted.

Events other than segments (markers, restarts, device descriptions) are kept
or dropped by capture time. After a gap in the capture clock they can be off
by the length of the gap; they describe the capture and place no audio. A recording made by reading the enrolment
script aloud is kept beside it, under
`~/Library/Application Support/Pipit/VoiceEnrollment/<identity>/`, and is deleted
when that person's learned voice is forgotten or they are deleted.

## Speech processing

```text
finalizing -> audio_safe -> transcribing -> diarizing
           -> resolving_speakers -> enriching -> complete
```

`audio_safe` marks the point where the recording is durable. Network work starts
only after this state. Each later stage records its state and can resume after a
failure.

A stage that fails is tried again in the same run, up to three attempts in that
run, when its error is marked retryable: network and service problems, an empty
or looping transcript, and an unrecognised failure on this Mac. A cancellation,
a missing key and a failed model install are tried once. The failure also
records what another attempt would change. A failure that repeats the same
result (a transcript that loops, a reply that cannot be read, a request the
service refuses, or an unrecognised failure while enriching after the paid
request was answered) is counted in the meeting's file, across launches. Once
three such failures are counted the launch sweep leaves the meeting for the
Retry button, and Retry gives the stage its attempts back. A conversation whose
first recording reached that cap while enriching is not summarized again on its
own either; the summary's own button still asks. A failure fixed in
Settings (a missing key or model) or cleared by waiting (a network outage, a
download) is started again at every launch and is never counted, so an outage
neither uses up that cap nor resets it. A success clears the count, and a quit
during a stage is not counted.

`transcribing` begins by subtracting the call audio from the microphone. A call
taken on speakers puts the call audio back into the microphone through the air.
Pipit records that call audio separately through the process tap, and that
recording is the reference an echo canceller needs. The canceller is two stages:
LocalVQE's adaptive filter, which lines the call audio up on its own and removes
the linear part of the echo path, then DTLN-aec, a network trained on speech
that removes the distortion a loud laptop speaker adds. Both are vendored, the
filter as C++ under `Sources/CLocalVQE` and the network as Swift over
Accelerate in `PipitAudio`, with their model files as resources of that module.
`Benchmarks/aec` is the harness that chose them. It scores a canceller by the
remote words a transcript would put under the user's name and the user's own
words it would lose. Measured on 10 October 2026, this pair leaked 0.18 words
per minute on clips with nonlinear echo, as a loud laptop speaker produces,
and kept 76.6% of the user's words, where the WebRTC canceller
that shipped before it kept 60.4%. On real-device recordings the pair leaked
0.56 words per minute and kept 92.8% (WebRTC: 0.85 and 98.3%), and on 65
recorded meetings the two scored the same. The call audio is handed to the
canceller 10 ms early, because the tap's timestamps can run a few milliseconds
behind the microphone's and no canceller models an echo that arrives before its
reference.

The call audio is lined up with the microphone once per run of the recording. A
call that dropped and was rejoined holds several runs under one manifest, and
each run opens writers of its own. A source that stalled around the rejoin lost
a different amount of audio on each track, so the call audio can sit seconds from
where it sat in the run before: on one 59 minute call it had to move +1.76 s onto
the microphone's clock before the rejoin and -1.46 s after. Each run is placed from
its own host times, then measured. The loudness envelopes of that run's
microphone and call audio are compared, and the measured offset replaces the
manifest's when the peak is clear, beats the manifest's offset by a margin and is
larger than the filter absorbs on its own. A run too short to measure keeps the
manifest's offset, and a run in which the call audio recorded nothing is handed to
the canceller as silence. The canceller runs once, in order, over the whole
microphone and is given the call audio at each run's own offset. The cleaned file
stays one file on the microphone's clock.

The result is written to `raw/audio/mic.cleaned.m4a`, and every stage from
transcription onward reads it in place of the recording, which is the segment
chain before compaction and `mic.m4a` after it. The recording itself is never
written to. The cleaned file is kept unless the pass measurably took the user's
own speech down. Before cleaning, Silero voice activity detection runs over the
raw microphone. The judged windows are the quarter-second windows where that
detector marks speech, the microphone is above its floor (its quietest twentieth
plus 10 dB), and the call audio was quiet in the window and for the second before
it. The second after the call audio is left out because the room's reverberant tail
of the echo is still arriving and the canceller is right to remove it. Quiet room
noise is left out because the speech network stage suppresses it by design.
Over the judged windows the level must not have dropped more than 2 dB at the
median, and no more than one window in ten may have dropped by more than 10 dB.
Where no detector is installed the speech requirement is dropped and the level
floor and the one-second tail pick the windows alone. Four cases keep the
microphone exactly as it was captured: a pass that damaged the user's own windows, a meeting whose remote track holds nothing, a
meeting whose call audio played for under ten seconds or an imported single-track
recording, and a meeting whose cleaning pass failed.

The record of a cleaned meeting holds what happened to the call audio, measured
on the audio: the median drop over the windows it was playing in, and how well
the microphone's loudness envelope followed the remote track's before and after the
pass, averaged over the runs with each weighted by the audio it was measured on.
A cleaned track whose envelope still follows the call audio holds the
speakers, and the meeting shows a line saying so, because the transcript may
then show the other side's words as the user's. The assembler also drops a
run of microphone words that is mostly the remote track's own words said at the
same moment, which is what such a track produces. A word counts when the remote
track holds the same word within a second of it, and each remote word counts for
one microphone word at most, so a user who answers in the remote track's words a few
seconds later, or repeats a word the other people on the call said once, keeps them. Backchannels
("yes", "okay") are never counted either way, so a reply made of them stays. A run ends at the user's own content words, so a
line that joins an echo, the user's sentence and more echo loses both echoes and
keeps the sentence. Lines less than two seconds apart are searched together,
because an echo can be split across two lines. A word or two the microphone
mis-heard at the edge of a run goes with it when it is spelled like the remote
words beside the run's source. A line without word timings is judged whole, by
its span.

That rule needs the remote track's words, so it cannot see a remote voice that
reached the microphone while the remote track recorded nothing, which is what
a process tap delivering digital silence leaves behind. After the remote
voices are recognised, `MicrophoneVoiceCheck` judges each microphone line of
three seconds or more by its voice: the line's embedding is scored against the
local user's profile and against every remote cluster of the meeting. A line
that does not sound like the user and clearly matches a remote cluster moves
to that cluster's speaker key; one that clearly is not the user and matches
nobody becomes unattributed; every other line stays with the user. Nothing is
removed, and a line a person already moved stays where they put it. The check
runs after every assembly, so rebuilding the transcript, re-analysing speakers
and redoing the microphone keep the result. Without a profile for the local
user, or for lines shorter than three seconds, the microphone is the user's as
before.

The pass runs once per meeting and records what it decided, whatever it decided.
A pass that failed is never retried. If the disk fills during it, that meeting is
never cleaned, and the user keeps the transcript they would have had before the
cleaner existed. Retrying instead would repeat a full decode and encode of the
whole meeting on every resumed run of a machine that cannot write the file.

A person can run it again on a finished call (Remove echo in the meeting
header), for a meeting recorded before the current canceller or cleaned under
an older rule. `ProcessingPipeline.redoMicrophone` refuses a one-track
recording, a meeting that is not finished, and one with no call audio recorded.
Otherwise it copies the files it will replace to
`Application Support/Pipit/Backups/<meeting>/<time>/`, sets
`microphoneRedoRequestedAt`, moves the meeting back to `transcribing`, and runs
that stage as a microphone-only pass: drop the microphone's raw chunks,
alignments and `speech.json`, clean the recording again (the cleaner reads the
recording, never its own output), transcribe the microphone, then assemble the
transcript and markdown again and rebuild the mixdown. The remote track's words, the
diarization runs, every cluster name, the local user's name, titles, notes and
the summary are not touched. Corrections and line cuts on microphone lines are
removed, because they are anchored to the old words and chunks. Corrections on
the remote track's lines stay. The marker is cleared in the same write that marks
the meeting complete, so a crash or a failure leaves the old transcript
readable. A quit is finished by the launch sweep, and a failure by the sweep
or Retry as described above. Voice profiles are
not re-learned, and enrolments that came from a removed correction are not
retracted.

The alignment is per run and the decision is not: one decision covers the whole
meeting. The median is taken over every window where the call audio was playing,
whichever run it fell in, and the cleaned file is kept or thrown away entire. A
call that starts on speakers and moves to headphones half way through keeps the
cleaned track across the headphone stretch. Plugging in headphones mid-call is
ordinary. Deciding per window rather than per meeting is not built.

A cleaned meeting keeps a third audio file. `mic.cleaned.m4a` sits beside the
two archived tracks at the same 48 kbps mono, so a cleaned meeting costs about
50% more archived audio than one left as recorded. Settings reports the total
under Storage, which walks the meeting folders and counts every file in them.

Local processing uses Apple SpeechAnalyzer on supported macOS versions,
Parakeet through FluidAudio, or Cohere Transcribe 2 (Nano or 2B) from
FluidVoice's 8-bit Core ML builds, run by `CohereTranscribe2Engine` in
`PipitLocalAI`. Pipit downloads copies of those builds from the project's
Hugging Face repositories at pinned revisions and checks each file against the
repository's `SHA256SUMS` (`HuggingFaceSnapshot`).
FluidAudio's default models (Parakeet, the CTC aligner, Nemotron 3 speaker
separation and the voice detector) also come from the project's copies on the
`pipit-ai` organization, through FluidAudio's repository overrides
(`LocalSpeechStack.modelMirrors`), so an upstream change cannot alter what a
released Pipit installs. `scripts/model-mirrors.json` records the upstream
commit each copy holds, and the weekly `Upstream models` workflow opens an
issue when an upstream model or pinned package has a newer revision to
evaluate. The CTC aligner's copy carries a tokenizer from another model, so
Pipit spells transcripts for it with NVIDIA's tokenizer for Parakeet CTC 0.6B,
which ships inside the app (`AlignerTokenizer`) under the Creative Commons
Attribution 4.0 license, with a notice that names its source and Pipit's change.
Cohere built Cohere Transcribe 2 and released it under the Apache License 2.0,
and the downloaded copies carry that license and its notice.
The Cohere engine cuts its own windows, times words with the model's own heads,
and can leave out hesitations and repeated words. Speaker separation runs locally unless the selected
cloud model returns words and speakers together. Voice matching stays local for
every configuration.

Long recordings are divided into overlapping chunks when a backend requires it.
Completed chunks are written as they arrive. Transcript assembly places both
tracks on one timeline, removes repeated overlap text, and assigns words to
speaker intervals.

Pipit runs one processing job at a time. A queued job waits between stages while
capture is active. Capture keeps priority over speech work.

Optional enrichment reads the canonical transcript and can produce a title,
summary, notes, and textual speaker suggestions. An enrichment failure leaves
the recording and transcript available for retry.

The model that does this is chosen separately from transcription, in Settings
under AI Features. `LanguageModelProvider` lists the choices: Apple
Intelligence, Apple's on-device Foundation Models through
`AppleIntelligenceClient` on macOS 27 and later; OpenAI, which
keeps the responses endpoint and the key it has always used; OpenRouter and any
server that answers `POST {base}/chat/completions`, through
`ChatCompletionsClient`; and Ollama, through `OllamaClient`. All of them read
their instructions and answer schema from `LanguageModelPrompts`, so a provider
changes the envelope and not the words. A new provider is a case in the enum, a
case in `LanguageModelFactory`, and its own key in `LanguageModelKeyring`.

Apple Intelligence is the provider a new install starts with on a Mac that
runs it at first launch, so titles, summaries and notes work with nothing to install or sign in
to. `PipitApp` passes it to `PipitRuntime`, which applies and saves it only when
there is no settings file and no meeting yet, so someone who used Pipit
without changing a setting keeps the provider they had. Its requests are sized to
`LanguageModelProvider.appleContextTokens`, under the model's 8,192-token
window, because an answer sized to the full window sometimes overran it. A
request whose answer overruns the window, does not decode, or is stopped by
Apple's safety filter is made up to three times, each in a fresh session. The
client needs the macOS 27 SDK to compile, so it sits behind
`#if compiler(>=6.4)`; a build from an older Xcode leaves it out, and Settings
says this version cannot use Apple Intelligence.

Ollama is called on its own `/api/chat` endpoint, because only that request can
set `num_ctx`. Its default window is small next to a meeting (4,096 tokens in
the versions this was written against, scaled with memory in newer ones), and a
longer prompt is truncated with a warning in Ollama's own log and no error to the
caller. `ContextWindow` turns the window the person
picks into a number of meeting minutes for the slider and a number of
characters for the splitter. A meeting that does not fit is cut between lines
by `TranscriptChunker`; `ChunkedLanguageModel` summarises each part, then asks
for the title and summary of the whole meeting from the notes on the parts. The
minutes figure assumes 250 tokens for a minute of conversation and holds 3,000
tokens back for instructions and the answer. Both numbers are estimates chosen
to split early, and neither has been measured against a tokenizer.

An answer is asked for as a JSON schema first. A server that refuses the schema,
or a model that answers in prose, gets one more request with the schema written
into the instructions, and `ModelJSON` reads the object out of the reply
whether it is fenced, preceded by prose, or preceded by thinking.

## Live transcript

While a meeting records, Pipit can show what is being said in a floating
window. The live text is for reading during the call. The transcript saved with
the meeting still comes from the speech processing above, run over the whole
recording after the call.

```text
SegmentWriter receives a buffer -> LiveAudioQueue -> LiveTranscriptSession
  mic:    LiveTrackResampler -> LiveEchoRemover -> live engine -> lines
  remote: LiveTrackResampler -> live engine -> lines
          -> remote scratch file -> repeated speaker passes
```

`CaptureEngine` pushes every buffer that reaches a segment writer into a
`LiveAudioQueue`. The push takes one lock and appends to storage reserved in
advance, so the audio threads never allocate or wait. A full queue drops new
buffers and counts them; the recording is already written by then.

`LiveTranscriptSession` drains the queue on its own task. Each track is
resampled to 16 kHz mono and placed on one timeline by host time. The
microphone is cleaned of the call audio with the shipped echo canceller, using the
call audio at the same timeline position as the reference. Each track feeds its own
engine through its own stream, so an engine waiting for the speech model does
not hold up the other track. The session never waits on the main actor.

`LiveTrackEngine` puts the live engines behind one interface. Apple's
`SpeechAnalyzer` streams provisional and final text. Parakeet and Cohere
Transcribe 2 (Nano and full) share `PhraseLiveEngine`: it cuts each track into
phrases at pauses with the voice detector, reads an open phrase every two
seconds for provisional text, and settles it when the phrase closes. Cohere
writes the wording chosen for the saved transcript, so clean wording applies to
the live text too. The engine is chosen in Settings, separately from the one
that writes the saved transcript, from the same downloaded models. Until the
person picks one, `LiveTranscriptSettings.automaticEngine` uses Cohere
Transcribe 2 Nano whenever its model is on the Mac and Apple's engine
otherwise; Settings marks Nano as recommended.

Remote speakers are labelled by running the offline diarizer over a scratch
file of the call audio so far. The first pass runs once 20 seconds of call audio are
written; each later pass waits four times as long as the previous one took,
between 20 seconds and 4 minutes. `LiveSpeakerLabels` keeps each speaker's label across
passes by time overlap, and `SpeakerRecognitionService.liveNames` names voices
the person has named without writing to the voice store. The scratch file lives
under the processing scratch directory in Caches and is deleted when the
recording ends.

`LiveTranscriptWindow` builds a standard titled window that shows the lines as
a chat, newest at the bottom, with search in the toolbar. It opens from the
menu or, when the setting is on, with each recording, without taking focus from
the call. Its pin sets `LiveTranscriptSettings.keepsWindowOnTop`, which puts the
window at the floating level and into every space, a full-screen meeting's
included. Typed notes go to `notes.md` through the same path as Add Note. The
window sets `NSWindow.sharingType` to `.none` while the setting to hide it from
screen sharing is on.

`pipit-eval bench --live-engine` scores the live engines against reference
transcripts. Use [`pipit-eval live-session --pace 1`](../Benchmarks/live/README.md)
to replay a recording at normal speed and measure live speaker labels and delays.

## Speaker identity

Diarization writes immutable speaker intervals. `speakers.map.json` adds mutable
cluster mappings, line corrections, and transcript boundaries above that raw
output. Re-analysis appends another diarization run and keeps the previous run.

`sensors.raw.json` records what the meeting client itself said: the roster keyed
by the platform's own identifier, who was seen unmuted, and who held the floor
when. Mute state is kept as a record of what the client reported and is not
consulted when deciding who spoke, because holding the floor settles that and a
tile whose overlay never resolved would otherwise outrank it.
It is immutable like the diarization beside it, because it is evidence about a
recording rather than a conclusion about one.

Three things read it. Word attribution goes to the diarizer's clusters first,
because the diarizer hears the voices and a turn names one floor holder at a
time, which is wrong wherever two people talk at once. A turn labels only the
words no cluster interval overlaps, and those words go under the key of the
cluster matched to that participant, so one person is one speaker. The key is
the platform's own participant identifier only for a participant no cluster is
matched to. A word near a cluster but outside it goes to a turn that covers it
before it goes to that cluster. The exception is a call whose roster holds one
other person and where the local user is known, from the client's own flag, the
English "You" on a Meet tile or the microphone: every remote word up to the last
reading is theirs. A third person in the roster, however briefly, ends that
reading. Cluster naming (below) is what puts the client's names on
the clusters. Voice enrollment embeds each participant's turns cut to the
solo speech the diarizer heard inside them, so voice memory learns a
known-identity voice without waiting for a confirmation. Cluster naming gives a
diarization cluster a participant's name when that participant's turns cover a
quarter of the cluster, hold half of what the turns cover in it, and lead the
runner-up by 1.5 times, with the local user's turns counted at half weight. That
carries the name onto the stretches the sensor did not see. The client marks one
floor holder at a time, so where people talk over each other its turns reach
only part of each voice. Enrollment keeps the stricter bar of half the whole
cluster with the local user at full weight, because a wrong voice in a profile
carries into later meetings.

Sensor names sit at an origin above a voice match and below the microphone
track, so a person's own correction always wins. The sensor never sets the
diarizer's speaker count and never moves a boundary.

The remote track never holds the local user, so a participant who is the local
user is marked and kept out of word attribution and cluster naming. The meeting
client's own flag is used where it is authoritative. Otherwise the participant
the microphone heard speaking is marked, and so is any participant whose name is
the local user's name or one of their aliases. The marking is applied each time
the record is read; `sensors.raw.json` keeps what the client said.

A confident voice outranks a client name that names somebody else. After voice
matching, a cluster that resolved to a named person at the high band is compared
with the name the client put on it. If the client's name belongs to another
known person, or to nobody the voice's person could be, the cluster and the
participant's `sensor_` key take the voice's person. If the name is another
spelling of the same person ("Firstname Lastname" for a stored "Firstname L"),
the speaker shows the stored name and the client's spelling is added to that
person's aliases. A client name that equals a stored name or alias, ignoring
case and diacritics, links to that person even without a voice match, and no new
person is made from it. Where no voice match is confident the client's name
names the speaker as before. Names a person set or confirmed are never touched.

A cluster split evenly between two people is named for neither, a timeline
covering too little of the diarized speech names nobody, which is what
disagreeing clocks look like, and a floor nobody confirmed ends at the last
reading that saw it rather than running to the end of the call. A sensor that reports nothing leaves
naming exactly as it was before, which is by voice alone.

One identity is the person using this Mac, flagged in the store and named in
Settings from that row. The microphone track of a remote call is theirs by
construction, so it is written into `speaker_occurrence` under the `local` key
with no vector: every count of the meetings a person was in reads that table,
and the track it covers produces no diarization cluster of its own. Taking a
name off that track writes the row back with nobody behind it.

Their profile can also be built without a meeting. Reading a short script aloud
is embedded as one speaker and enrolled directly, which is what makes an
in-person or imported recording recognisable as them: neither carries a
microphone track whose speaker is known in advance.

Named people and recurring unnamed voices share one identity store. A confirmed
speaker name can add meeting audio to a profile. Automatic recognition reads the
profiles and never trains them. Human corrections take precedence over automatic
matches.

Line corrections use positions on the meeting timeline. They remain attached to
the corrected audio when transcript assembly or speaker re-analysis changes line
and cluster identifiers.

A cluster identifier is only meaningful inside one recording. A call that dropped
and was rejoined is two recordings under one row, and both number their speakers
from zero, so every correction names the recording it belongs to.

The summary belongs to the conversation, not to a recording. Enrichment for the
recording a conversation started with reads every recording in time order, with
each line stamped on the conversation's timeline, which is the one the summary's
moments are played against (`PlaybackTimeline.position(timelineSeconds:)` maps a
moment to the recording that holds it). A conversation too long for one OpenAI
request keeps the start and end of each recording in proportion to its length and
marks where the middle is left out, so the later ones are not dropped. Every
recording's notes go in too, on the same timeline. A recording folded into an earlier one skips enrichment, and so does one
that is linked while its own request is in flight.

Linking or separating recordings, or a continuation finishing, leaves the
conversation owing a rewrite of its summary. The rewrite asks the model once from
every recording that has words, writes only the summary, title and description,
and never changes the processing state, the folder or the calendar link, so a
failed request is reported and leaves a finished meeting finished. It waits while
any recording is still being processed, and every job that ends pays what its
conversation owes, then tells the window to reload. The debt is also written to
the first recording's metadata (`summaryNeedsRewrite`) and cleared when a rewrite
is written with no newer debt pending, so a rewrite that could not run, for want
of a key or because the app quit, is paid at the next launch. Each launch
marks every conversation of several recordings that has a `summary.md` and no
`summaryCoversParts` on its first recording, because summaries written before
rewrites existed were built from the first recording only. A rewrite, or an
enrichment that read the whole conversation, sets the mark; a link or a
separation clears it. Launch rewrites run after the other launch work, are not
announced when they fail, and stop for a conversation whose failure asking again
cannot fix (`summaryRewriteGivenUp`). The summary tab offers "Write again" for a
meeting that carries the mark and already has a summary. A rewrite that replaces
a summary first copies it to the Backups folder and does not run if the copy
cannot be made. Folder names follow titles as always, so a rewritten title
renames the folder at the next launch. Separating after
merging a row that was already a conversation does not restore the earlier
grouping.

A conversation is one folder on disk. Each linked recording's folder sits in the
`Parts` folder of the recording the conversation started with, under its own
name, and a separated one goes back beside that recording.
`ProcessingPipeline.tidyConversationFolders` makes the moves after a link, after a
separation, at the end of every processing run and at launch, and only for a
recording that has finished processing and that no job is writing into, so a
recording linked while it is still processing moves when its run ends. Anything
that moves the first recording's folder (a title rename, filing, trash) checks
every recording of the conversation for a running job, because the parts move
with it. A part cannot be filed on its own. The first recording's
`transcript.md` holds the whole conversation in time order, with a heading where
each recording starts, and each part keeps its own `transcript.md`. The audio is
still one `recording.m4a` per recording.

## Reading the archive

The meetings window lists every recording, grouped by when and searched by title,
notes, speaker name, and transcript text. The transcripts are read once in the
background, so search covers titles immediately and words a moment later.

Selecting a meeting opens the same controls that used to appear only when a
meeting finished. Naming a speaker rewrites `speakers.map.json` and re-renders
`transcript.md` for the recording it belongs to.

Right-clicking a row archives it or moves it to the Trash. Archiving writes
`archivedAt` into `metadata.json` and moves the row to the Archived filter,
where it is put back from. Every file stays where it is.

Moving to the Trash asks first, then hands every folder the conversation was
recorded in to the Finder's Trash, both halves of a rejoined call included, and
drops that meeting's rows from `speaker_occurrence` so it stops counting towards
how many meetings a voice has been heard in. The confirmed voice material stays.
Putting a folder back from the Trash puts the meeting back in the list, and a
job still running for it carries on with the restored folder. The occurrences do
not come back, because only a processing stage writes them.

The meeting being recorded is refused. A folder that will not move leaves the
recording the conversation started with in place, so its row still reaches what
is left, and an archive on a volume with no Trash is reported as the volume
rather than as a fault on one meeting.

An imported recording is filed under the date the recorder wrote rather than the
date the file was copied. Pipit reads the container's creation date, then a
timestamp in the filename, then the file's date on this Mac, and refuses anything
before 1990 or more than a day ahead. `metadata.json` records which of the three
it used. The manifest remains the authority on how long the audio runs.

## Command line and agent skill

`pipit-cli` ships in `Pipit.app/Contents/MacOS` and links only `PipitCore`. It
reads the archive the same way the application does and loads no speech model.
`pipit root`, `pipit meetings list`, and `pipit meetings show` print the
meetings folder chosen in Settings, the meetings in it, and the files of one
meeting. `--json` output carries a `schemaVersion`, and a change that is not
additive raises it.

The file is named `pipit-cli` because `pipit` would collide with the `Pipit`
executable on a case-insensitive volume. `pipit-cli install` links the name
`pipit` into `~/.local/bin` and copies the skill from `Contents/Resources/skills`
into the skills folder of each agent found in the home directory
(`~/.claude/skills` and `~/.agents/skills`). It replaces a skill folder only when
its `SKILL.md` is named `pipit`, and refuses to link from a disk image.

Settings has an Agents page that does the same through `AgentInstaller`, the one
type both the tool and the page call. Each row reads Installed, Update available
(the installed copy differs from the one in the app), or Not installed, and
Remove deletes only a link to a `pipit-cli` or a skill folder named `pipit`.
`pipit-cli uninstall` does the same from a terminal.

`skills/pipit/SKILL.md` is the skill. It tells an agent to run `pipit` and read
the files it names, and it leaves the archive layout to the command so a layout
change does not leave installed skills pointing at old paths. The same folder is
discoverable from the repository by skill installers.

## Diagnostics

`PipitCore/Diagnostics` keeps a local log of what Pipit did, under
`~/Library/Logs/Pipit/`, so a bug can be investigated without the person's
meetings. [The diagnostics contract](DIAGNOSTICS.md) fixes the line format and
the limits. Every event is a kind whose payload is enums, numbers, checked
version strings and random identifiers, so a title, a name, a path or an
error's description has no field to arrive through. A failure is recorded as a
`DiagnosticCode`, mapped exhaustively from each error enum.

`DiagnosticLog.record` returns at once from any thread. A utility queue appends
the lines, merges identical events within a minute, continues a day in a new
part at 2 MB, and keeps 14 days and 10 MB. A full queue, a failed write or a
nearly full disk drops the event and counts it; nothing is thrown to the
caller. Capture events are recorded from the capture control queue, never from
an audio callback.

`PipitRuntime` takes the log and hands it to capture, detection, processing and
model installation. The application passes the real one and every other
runtime gets `DiagnosticLog.disabled`. Each arm of capture starts a session
identifier, which the meeting's `session_start` manifest line also carries.
`pipit-nativehost` writes a file of its own beside the app's.

A report is built in three steps. `DiagnosticReportCollector` (PipitServices)
reads the runtime's state on the main actor, and the Keychain, volumes,
archive, log and crash summaries off it. `DiagnosticSnapshot` (PipitCore)
turns those answers into the report's sections through an allowlist written
key by key. `DiagnosticBundleBuilder` adds the events and crashes, fits them to
the server's limits, gzips the JSON with `DiagnosticCompression` (zlib), and
refuses a report `DiagnosticReportValidator` would. Report a Problem previews
the result and hands it to Export, which writes a `.zip` with
`DiagnosticExport`, or to Send, through the `DiagnosticReportSending` the
application gives `WindowManager`: the runtime's `DiagnosticReportSender`.
When a sender is there, the window asks it for the report's ID and deletion
secret before building the preview, so the preview is the report that is
sent, and gives the identity back when it closes without sending.

Reports leave the Mac through `DiagnosticReportSender`, an actor in
`PipitServices`. It hands out each report's ID and deletion secret before the
report is built (`KeychainDeletionSecrets`), writes the exact gzip body to
`outbox/` before the first attempt, and sends it with `DiagnosticReportClient`
in `PipitIntegrations`, an ephemeral `URLSession` against the website's report
service. A confirmed report moves to the receipts in `sent.json`. Which answer
drops, retries or confirms a report, and how long a retry waits, is pure policy
in `PipitCore` (`DiagnosticSendPolicy`, `DiagnosticOutbox`), as are the rules
of automatic sharing (`DiagnosticSharingPolicy`) and the crash prompt
(`DiagnosticCrashRoute`, `DiagnosticCrashOffers`). `DiagnosticSharingScheduler`
looks every 15 minutes: it retries what is due and, only while the setting is
on, sends a crash report after a confirmed crash and a daily report, never
while Pipit records or processes, offline, in Low Data Mode, or on an expensive
network (`NWPathMonitor`). The application connects the collector and the
bundle builder to it through `PipitRuntime.setDiagnosticReportBuilder`. A
crash while sharing is off sets `PipitRuntime.crashReportOffer`, which
highlights Report a Problem in the menu, and posts one notification whose
Review… opens Report a Problem on a `crash` report.

## Browser sensor

```text
Firefox, Chromium: content script -> background -> pipit-nativehost -> Unix socket -> Pipit
Safari:            content script -> background -> PipitSafariExtension.appex -> group socket -> Pipit
```

One add-on runs in every browser. `extension/build.sh` writes a Firefox build
(MV2), a Chrome build (MV3) that Brave, Edge, Arc and Vivaldi load unchanged,
and a Safari build (MV3). The sensor reports provider, meeting state, URL,
roster, and audible-tab state. Native detection continues when the extension
disconnects.

Firefox and the Chromium browsers start `pipit-nativehost` and hold a port
to it. Each Chromium browser reads host manifests from its own data folder,
so Pipit writes one per installed browser when the person sets up the Chrome
add-on, and refreshes existing ones on launch. The Chrome manifest carries a
public key that pins the add-on's identifier to
`SensorTransport.chromeExtensionID`, which the host manifests allow.

Safari has no native messaging host. It hands each message to the app
extension inside `Pipit.app/Contents/PlugIns`, which Safari runs sandboxed and
may stop between messages. The extension relays to a second socket inside the
app group the two share (`<team>.com.pipit.sensor`), the only folder the
sandbox lets it reach. The add-on says hello once a minute, and Pipit treats
two and a half minutes of silence as the add-on gone. Safari's audio comes
from WebKit's GPU process, so Safari's evidence names `com.apple.WebKit.GPU`
for the tap, and those processes stay with the generic detector unless Safari
has a meeting of its own.

Pipit accepts sensor connections only from its bundled native host when a browser
launched that host, or from its own Safari extension inside its bundle. On a
signed build both must carry Pipit's team and their own signing identifier.
Sensor evidence is combined with native evidence. It cannot end a recording by
disappearing on its own, with one exception: a call the add-on reported in a
background tab, whose tab then ends, closes or goes silent, no longer counts as
open just because the browser still holds the microphone. A call the add-on
never reported is kept while the browser holds the microphone, since the add-on
may not run where that call is. The relay helpers (`pipit-nativehost` and the
Safari extension) exit when their file is replaced by a newer Pipit, so the
browser starts the new one.
