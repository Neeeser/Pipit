# Verification

Verified behavior has been run and checked. An implementation alone does not
count as verification.

The latest hardware checks used a MacBook Pro with an M2 Pro. The machine ran
macOS 27 with Xcode 26 and no Developer ID signing identity.

## Automated checks

Run the application and browser sensor suites with:

```sh
./scripts/test.sh
(cd extension && npm test)
```

The application suite covers these areas:

| Area | Coverage |
| --- | --- |
| Capture | Device recovery, segment writing, mixed sample rates, and process taps |
| Detection | Slack, browser calls, provider changes, stale evidence, and fallback paths |
| Storage | Manifest recovery, immutable artifacts, archive compaction, and reconnects |
| Processing | Backend selection, chunking, alignment, assembly, retry, and resume |
| Speakers | Attribution, corrections, identity matching, merges, and voice evidence |
| Interface | Settings, meeting review, file selection, and model pickers |
| Benchmarks | Ground-truth parsing, scorer behavior, suite policy, and baseline gates |
| Diagnostics | Crash report reduction, exit classification, the report format, and the token rule |

The echo canceller tests synthesize their speech with the system `say`
command, voices Daniel and Karen, rendered once per test process. A machine
without those voices fails those tests at the first fixture rather than
measuring a tone, because the canceller that ships is a network trained on
speech and removes a tone as noise.

The extension suite covers event ordering, stale tab state, provider detection,
and manifest generation.

A pull request runs the browser suite and, in one macOS 26 job, lint and the
application tests that are not tagged `.slow`. A push to `main` instead runs
every application test, split across three macOS 26 jobs, and a fourth job builds
the Xcode project, builds the release configuration, assembles the application
bundle, verifies its signature and resources, and archives the debug symbols.
A Linux job scans the repository for keys and audio files. The
`Build and test` check passes only when every test job passed. The release
workflow reads that check on the commit it releases, which on `main` covers
every test. `scripts/ci-plan.sh` picks the test jobs: a commit that changes only
`VERSION`, `CHANGELOG.md`, `project.yml` and `Pipit.xcodeproj` runs lint and
the project check but no tests when its parent commit passed every test, since
the tests read none of those files.

## Notarized browser test build

Run CI manually with `notarize` enabled to build a Developer ID signed,
notarized app for Safari testing. This run uploads a `Pipit-notarized-<commit>`
artifact and creates no release or tag. It uses the signing
and notarization secrets listed in [Releasing](RELEASING.md#requirements).

```sh
gh workflow run ci.yml --ref <branch> -f notarize=true
```

Download the artifact, extract `Pipit-notarized.zip`, and install `Pipit.app`
in Applications. Enable Pipit in Safari's Extensions settings and allow it on
the meeting sites. Developer settings are not part of this test. Chrome keeps
its unpacked installation path until a Chrome Web Store listing is available.

## Opt-in checks

These commands use hardware, downloaded models, network services, or long audio.
They do not run in the ordinary suite.

| Check | Command |
| --- | --- |
| Prevent model downloads during tests | `./scripts/check-offline.sh` |
| Capture through real audio devices | `PIPIT_LIVE_CAPTURE=1 ./scripts/test.sh --filter LiveCapture` |
| Run on-device speech models | `PIPIT_LOCAL_MODELS=1 PIPIT_LIVE_FIXTURE=/tmp/pipit-fixture ./scripts/test.sh --filter LocalModelTests` |
| Call OpenAI speech endpoints | `PIPIT_LIVE_OPENAI=1 PIPIT_LIVE_FIXTURE=/tmp/pipit-fixture OPENAI_API_KEY=... ./scripts/test.sh --filter LiveOpenAI` |
| Process a long recording | `PIPIT_LIVE_LONG=1 PIPIT_LIVE_FIXTURE=/tmp/pipit-fixture ./scripts/test.sh` |
| Run a capture soak | `PIPIT_SOAK_MINUTES=30 ./scripts/test.sh --filter Soak` |
| Update the application through Sparkle (needs a signing identity) | `./scripts/test-update.sh` |
| Send a synthetic logged failure through the report service, replay it, and delete it | `PIPIT_LIVE_DIAGNOSTICS_URL=https://pipit-website.vercel.app ./scripts/test.sh --filter DiagnosticLiveReportTests` |
| Crash the bundled app, list and symbolicate its report, then kill it without one | `PIPIT_LIVE_CRASH=1 ./scripts/check-crash-report.sh` |

Create the local fixture with:

```sh
./scripts/make-live-fixture.sh /tmp/pipit-fixture
```

The crash check needs `dist/Pipit.app` from `scripts/bundle-app.sh` and
`dist/dSYMs` from `scripts/archive-dsyms.sh`, built from the same tree, and
Pipit quit. It sends the bundled app SIGABRT, waits up to 90 seconds for
ReportCrash, and requires `pipit diagnostics crashes --json` to list the crash
with the killed pid and the executable's UUID, and `atos` to resolve one of its
faulting frames in Pipit to a Swift line. It then sends SIGKILL and requires the
last launch to read as `unclean_unknown`. The report it causes stays in
`~/Library/Logs/DiagnosticReports`.

Benchmark commands and their data requirements are documented in
[Benchmarks](../Benchmarks/README.md).

## Observed on hardware

The following paths have been exercised outside unit tests:

- The shipping capture engine recorded microphone and process audio, rotated
  segments, closed its manifest, and read the result through the storage layer.
- A 32-minute capture wrote 65 closed segments with flat resident memory and no
  engine restarts.
- Pipit recovered a killed recording from its manifest and open segment, then
  advanced it to `audio_safe`.
- Firefox Google Meet detection reached candidate and confirmed states through
  native window and microphone evidence.
- The Firefox sensor held a Google Meet prejoin screen as a candidate without
  creating a meeting.
- A real Slack Huddle was detected, recorded, and ended through the audio-only
  path while Accessibility and Screen Recording were denied.
- A Zoom 7.2.5 desktop meeting, joined as a guest through the join preview and
  the waiting room on macOS 26, armed capture in the waiting room, recorded from
  the moment the guest was let in, was filed as Zoom under the meeting's name
  with both participants, and ended within three seconds of leaving.
- A Microsoft Teams 26 desktop meeting, joined as a guest through the join
  screen and the lobby on macOS 26, armed capture on the join screen, recorded
  from the moment the guest was let in, was filed as Microsoft Teams with the
  guest's own tile in the roster, and ended within four seconds of leaving.
- The same flow in the Teams desktop app signed in to a personal Microsoft
  account, whose window titles end with the account: armed on the join screen,
  recorded from admission, and filed under the meeting's name.
- The same meeting joined in Chrome on Teams on the web: the add-on reported
  the call, Pipit recorded it from admission as Microsoft Teams, and it ended
  when the tab closed.
- The same meeting joined as a guest in Firefox 162 with the add-on loaded
  temporarily: Pipit recorded it from admission as Microsoft Teams and paused
  when the guest left. Teams' guest page in Firefox draws its tiles without
  the labels the add-on reads, so that call has no roster.
- A Slack huddle on the web in Chrome on macOS 26, between two accounts of one
  workspace: the add-on reported the huddle from its own window, Pipit
  recorded it as a Slack Huddle under the other person's name, saved both
  participants, and ended within five seconds of leaving. Slack draws the
  huddle in a window it opens blank and fills from the main window, so the
  add-on reads it only with `match_about_blank` in its manifest.
- Discord's desktop app on macOS 27.2: its renderer helper
  (`com.hnc.Discord.helper.Renderer`) took the microphone as a voice channel was
  joined, kept it while muted and while deafened, and released it within a
  quarter of a second of disconnecting. The window kept showing the call as
  connected after the disconnect while another window covered it, and updated
  once brought forward.
- A Discord voice channel joined from the desktop app with Pipit running on
  the same Mac: Pipit recorded it as Discord and finished it after the
  disconnect.
- A Discord voice channel on the web in Chrome, between two accounts, one of
  them in the desktop app: Pipit recorded it as Discord named after the voice
  channel and server, saved both participants with their Discord IDs and the
  local account marked, saved speaker turns, and paused within five seconds of
  the web account disconnecting.
- A Slack huddle in Firefox 162 with the add-on loaded temporarily, between two
  accounts: Pipit recorded it as a Slack Huddle from the start, named it after
  the other person, saved both participants with the local account marked and
  six speaker turns, and paused when the huddle ended. The add-on read the
  huddle window Slack opens blank, and Slack's speaker marks in it.
- A Discord voice channel in Firefox 162 and in Safari on macOS 27.2: Pipit
  recorded it as Discord named after the voice channel and server, saved the
  participant, and paused after the disconnect. In Safari, until the add-on was
  allowed on discord.com, Pipit asked about the call as an unrecognised one,
  and switched to Discord once the add-on reported it.
- A Google Meet call joined in Firefox 162, signed in to a Google account and
  asking to join a meeting another account hosted: Meet's waiting screen shows
  its Leave call button and the line "Please wait until a meeting host brings
  you into the call". Pipit held the call as waiting for 36 seconds and
  recorded it as Google Meet from the moment the host let the guest in.
- Google Meet installed as a Chrome 158 app, in its own window
  (`com.google.Chrome.app.*`): for a third of a second after Ask to join the
  page showed Leave call before its waiting line. With in-call readings held
  until they last a second, Pipit held the call as waiting for 36 seconds,
  recorded it as Google Meet from admission with both participants, tapped
  Chrome's audio helper for the call audio, and paused four seconds after the
  guest left.
- The same in Safari on macOS 27.2, before the add-on read that line: once the
  add-on was allowed on meet.google.com, Pipit recorded the call as Google Meet
  from the waiting screen and paused when the guest left.
- A FaceTime call on macOS 27.2, joined from a FaceTime link in the FaceTime
  app: the call's microphone and output were held by `com.apple.avconferenced`,
  not by the FaceTime app, from the moment the call was joined until it ended.
  Pipit armed as the call was joined, filed it as FaceTime after eight seconds,
  asked whether to keep it under FaceTime's default policy, tapped
  `avconferenced` for the call audio, and saw the call end when FaceTime quit.
- The same link opened in Chrome 158 on macOS: FaceTime on the web works there,
  and the add-on reported the name, join and waiting screens as not in a call.
  Slack showed no huddle control in Safari, which Slack does not support for
  huddles.
- Safari on macOS 27.2 listed the add-on of a build signed with an Apple
  Development certificate in its Extensions settings without unsigned
  extensions being allowed, and asked once per site before the add-on could
  read it.
- The Swift diagnostic log, report builder, Keychain secret store, and sender
  sent a synthetic failure to the production website, replayed the same body,
  looked up its receipt, and deleted it. A separate database check confirmed
  exact gzip storage, failure-code indexing, and deletion of metadata and body.
- A packaged application launched as a menu-bar-only process and installed its
  native messaging host and browser resources.
- Local transcription and diarization completed with network access denied
  after their models were installed.
- OpenAI transcription, diarization, enrichment, and long-recording chunking
  completed against live endpoints.
- Speaker corrections, re-analysis, and recurring identity updates were driven
  through the installed application interface.
- A Developer ID signed build checked a local appcast, downloaded the newer
  build, verified its EdDSA signature, and replaced itself on quit.

## Remaining manual checks

- Screen & System Audio Recording missing, Microphone granted: remove Pipit
  from that list in System Settings, start a call, and confirm the menu bar
  icon turns red with a mark, a floating "Pipit can't record the other
  people in this meeting" panel appears in front of the call on the screen
  the pointer is on, the panel carries the System Settings picture with
  Pipit draggable from it and an Open System Settings button, a "Recording
  problem" notification arrives, the meeting's header shows the warning
  after it ends, and `metadata.json` carries
  `system_audio_permission_missing`. With the panel dismissed and the call
  still running, it returns after a minute. Switching Pipit on in the pane
  closes the panel and clears the red icon on its own.
- Microphone missing only: remove Pipit from the Microphone list, press
  Start In-Person Meeting twice within a minute, and confirm no meeting
  folder is created, the "Pipit can't record this meeting" panel appears in
  front both times with an Allow Microphone button, allowing it in the macOS
  prompt starts the recording without a second press, and the icon is plain
  again.
- Both missing: press Start Recording and confirm the panel offers Open
  Setup instead, and that Setup opens on the Microphone step with red marks
  on Microphone and Screen recording.
- Red icon from launch: with any of Microphone, Screen & System Audio
  Recording or Accessibility missing, launch Pipit and confirm the bird is
  red with its mark within a few seconds, before any recording is asked
  for, and that the menu's first item names what is missing. Grant it and
  confirm the bird is plain again within half a minute, or at once while
  Setup is open.
- Setup placement: with a second display attached, put the pointer on one
  screen and open Setup from the menu; it appears centred on that screen, in
  front. Close it, put another application in full screen, reopen Setup from
  the menu, and confirm it comes up in front of the full-screen application.
- Firefox check: on a Mac with Firefox, launch a fresh install and confirm
  no "access data from other apps" prompt appears before the Firefox page.
  Press "Check Firefox for the add-on" there and confirm macOS asks once.
  Choose Don't Allow and confirm the page says macOS blocked the check, and
  that quitting and relaunching raises no prompt. Choose Allow on another
  account and confirm the add-on's state is read on every later launch.
- Language model providers: for each of OpenRouter, a local Ollama and a custom
  endpoint (LM Studio or
  llama.cpp), choose it under AI Features, pick a model, press Test
  Connection, then reprocess a short meeting and confirm a title, summary and
  notes arrive. With Ollama, also confirm that "Found" shows beside it while it
  runs, that quitting it turns the row to "isn't running", that a meeting
  longer than the chosen window is processed in parts (the log reports the
  count, not the content), and that the summary of a meeting that fits only
  after raising the slider covers the end of the call. Remove a key and
  confirm the stage is passed over rather than failed.
- Setup marks: continue past Calendar and alerts with both off, past AI
  Features with no key, and past Firefox without installing the add-on, quit
  and relaunch, and confirm all three show a blue check. Turn calendar and notifications on and confirm the row
  turns green. A required step never done shows a red X on every launch,
  including after an unsigned reinstall dropped the grant.
- Documents prompt at launch: install an unsigned rebuild and launch it.
  macOS asks for access to the Documents folder again, because the code
  signature changed. Confirm the menu bar icon and Setup appear while that
  prompt is still unanswered, and that the Meetings window fills in once
  Allow is pressed. A build signed with the local identity is not asked
  again.
- Speaker jump: open a meeting with a short-spoken speaker, hover its chip,
  and confirm an arrow appears at the chip's right. Pressing it scrolls the
  transcript to that speaker's first turn, marks the turn with a blue band,
  and a strip at the top right reads the name and "1 of N". Pressing again
  steps to the next turn and wraps. The chip's name click still opens the
  assign picker, and the right-click menu offers both.
- Find in transcript: press Command-F on the Transcript tab, type a word,
  and confirm every match is tinted, the current one bright and scrolled
  into view, the count reads "1 of N", Return and Shift-Return step, and
  Escape closes the strip and clears the tint.
- Meeting playback: open a finished meeting and confirm a player sits
  between the speakers and the tabs, with one lane per speaker in the chip
  colours. Press Space, or the play button, and confirm the word being
  spoken is tinted, its turn is banded, the speaker's chip is ringed, and
  the transcript scrolls with the audio. Double-click a word and confirm
  playback jumps to it; click a turn's time and confirm it plays that turn.
  Scroll the transcript while it plays and confirm "Back to playing"
  appears and returns to the playing turn. Space in a title or notes field
  still types a space.
- Local signing identity: run `scripts/make-signing-identity.sh`, rebuild and
  reinstall twice, and confirm Microphone, Accessibility and Screen & System
  Audio Recording stay granted across the second install.

These paths still need direct observation:

- A two-hour continuous capture
- Zoom detection and recording in the browser
- Chrome sensor delivery through a packed extension
- The Chrome add-on loaded unpacked in Chrome, Brave, Edge and Arc after
  Settings > Browsers > Set up the add-on, reporting a Meet call in each
- The Safari extension in a Developer ID build: listed in Safari's Extensions
  settings, reporting a Meet and a Zoom call, recording the call audio from
  WebKit's process, and Settings showing it off within three minutes of being
  turned off
- A full Google Meet join, refresh, leave, and reconnect through the sensor
- Other participants' names in the Teams desktop app with a signed-in account,
  which Teams shows a guest as "Unknown user"
- Speaker turns from Teams on the web saved with a recording
- Slack huddles in Safari
- Speaker turns from Discord in Firefox and Safari
- Sleep, wake, screen lock, and Bluetooth device changes during capture
- Other applications' playback level is unchanged from the moment recording starts
- A call taken on speakers, with diagnostic files set to Always in Settings:
  `raw/audio/mic.cleaned.m4a` holds the local user and
  not the call audio, `raw/audio/mic.m4a` still holds both, and the transcript
  carries the remote track's words on the remote track only. The same call taken on
  headphones writes no cleaned file at all
- The local user's voice profile is enrolled from the cleaned microphone rather
  than from the recording, and it is matched in every other meeting against
  embeddings taken from raw tracks. The cost of that domain shift is unmeasured.
  The nearest figure there is comes from enrolling on call audio and testing on
  room audio, which cost 0.01 to 0.03 of similarity
- On an input device with more than two channels, the mono downmix keeps the
  channel carrying the most energy over the first 30 seconds. The scan runs only
  above two channels, so a mono or stereo device is mixed down the way it always
  was. A device whose microphone is not its loudest channel would record the
  wrong one
- A signed and notarized build installed on a clean Mac
- Calendar matching against a real calendar
- Voice recognition across real meetings recorded weeks apart
- A dropped and rejoined call stored as one logical meeting on hardware
- A visual walkthrough of onboarding, settings, and meeting review

Update this file when a manual check is observed. Record the path and result.
Keep raw transcripts, recordings, credentials, and participant names out of the
repository.
