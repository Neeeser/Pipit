# Diagnostics

Pipit keeps a small log of what it did, so a bug on someone's Mac can be
investigated without their meetings. This document is the contract between the
app, the diagnostic bundle, and the report service on the website
(`Neeeser/pipit-website`). Change it together with both sides.

## Principles

- Collected and kept on this Mac. Nothing is sent unless the person presses
  **Send**, or has turned on **Share diagnostics automatically**, which is off
  by default.
- An allowlist, not redaction. Every field below is an enum, a number, a
  boolean, a version, or a random identifier. Free text never enters an event:
  no titles, names, transcripts, notes, paths, URLs, device names, model names a
  person typed, or error descriptions.
- No account, install, or device identifier. Identifiers are random and scoped
  to one launch, one recording, one processing attempt, or one report.
- Diagnostics never interrupt recording or processing. Every write is best
  effort, bounded, and off the audio threads. A failure is counted, not thrown.

What diagnostics do not promise:

- **Durability.** Events are appended as they happen without an fsync per
  line. They survive Pipit crashing, except events still queued in memory at
  that moment. The last seconds can be lost on power loss or a kernel panic.
  Pipit fsyncs at session start and stop, after a failure event, and on a
  clean exit. Rotation deletes the oldest data first.
- **Unlinkability.** Reports carry no identifier that follows a Mac, but they
  are not anonymous. The hosting provider sees the sender's IP address. The
  hardware model, OS build, app build, and settings together can single out
  one Mac, especially while Pipit has few users. Automatic uploads from one Mac
  can be linked to each other. A note or contact address identifies the
  sender. Timestamps show when Pipit was used. Product copy says "no account or
  device identifier", never "anonymous".

## Files on this Mac

All under `~/Library/Logs/Pipit/`, outside meeting folders and away from voice
profiles:

| Path | Contents | Limit |
| --- | --- | --- |
| `events/events-YYYY-MM-DD.ndjson` | App events, one JSON object per line | 2 MB per file, then `events-YYYY-MM-DD.1.ndjson`, `.2`; 14 days or 10 MB in total, oldest first |
| `events/nativehost-YYYY-MM-DD.ndjson` | Events from `pipit-nativehost` | 256 KB per day, 14 days |
| `state/launch.json` | The current launch record (below) | One file |
| `state/automatic-sharing.json` | Automatic sharing's cut-off, next daily report, and crashes to send (Automatic sharing) | One file, deleted when sharing is turned off |
| `state/crash-offers.json` | Crash incidents already offered to the person (Crash prompt) | 50 newest |
| `crashes/<incident>.json` | Reduced crash summaries, each with its pid and launch time | 10 newest, 90 days |
| `outbox/<reportID>.json.gz` | The exact body of a report waiting to be confirmed | Until confirmed, at most 7 days |
| `outbox/<reportID>.state.json` | That report's kind, times, attempts, and next attempt (Report service) | With its body |
| `sent.json` | Receipts of sent reports, no secrets (Report service) | Until the person removes them |

The Safari extension is sandboxed and writes
`<app group container>/Diagnostics/events/nativehost-YYYY-MM-DD.ndjson`,
capped at 64 KB for the current UTC day. The next day's first write removes
older files. The app reads these events into bundles, including relay failures
that happened while the app was unreachable.

Deletion secrets live in the Keychain: service
`com.pipit.app.report-deletion`, account = report ID.

**Clear Diagnostics** deletes `events/`, `state/` (except the current launch),
`crashes/`, and `outbox/` with the deletion secrets of the reports in it.
Deleting `state/` restarts automatic sharing's cut-off from that moment and
forgets which crashes were offered; the crashes are deleted with it. It keeps
`sent.json` and the deletion secrets of sent reports unless the person also
chooses **Clear and Forget Sent Reports**.

## Event lines

```json
{"v":1,"t":"2026-10-21T03:18:16.123Z","launch":"9F1C…","session":"…","job":"…","kind":"processing.stage_failed","p":{"stage":"transcribing","attempt":2,"code":"processing.rate_limited","retryable":true}}
```

| Key | Meaning |
| --- | --- |
| `v` | Line schema version, 1 |
| `t` | UTC time, milliseconds |
| `launch` | Random UUID, new each process launch |
| `session` | Random UUID of the recording session, when the event belongs to one. Also written into that meeting's `session_start` manifest event, so the meeting can be found on this Mac. A report never carries the meeting ID, which contains a title slug. |
| `job` | Random UUID of one processing attempt |
| `kind` | Event name, below |
| `p` | Payload: only the keys listed for the kind |
| `n` | How many events the line stands for, when identical events within 60 s were merged. The first of a burst is written on its own at once and the repeats as one line with `n` when the window closes, so a count is the sum of `n`, with a line that has none counting once |

Payload values are enum raw values, integers, finite doubles, booleans, or
version strings containing up to four numeric parts, optionally followed by an
`alpha`, `beta`, `rc`, or `dev` suffix with numeric or hexadecimal parts and a
numeric build suffix. Missing or invalid versions become `unknown` or `invalid`;
`DiagnosticToken.version` owns the exact pattern. Two strings have their own
patterns: `hardware` is a model identifier such as `Mac15,3`, matching
`^[A-Za-z0-9,]{1,32}$`, and `commit` is 7 to 40 lowercase hex digits or
`unknown`. Anything that came from outside Pipit (an add-on's version, an
NSError domain) is checked against its pattern and replaced with `invalid` when
it does not match.

### Kinds (schema 1)

| Kind | Payload |
| --- | --- |
| `app.launched` | `version`, `build`, `commit`, `os`, `osBuild`, `hardware`, `arch` |
| `app.terminated` | (none) |
| `app.previous_exit` | `class` (see Exit classes), `previousLaunch` |
| `permission.state` | `permission` (`microphone`, `system_audio`, `accessibility`, `calendar`, `notifications`), `state` (`granted`, `denied`, `not_determined`, `restricted`) |
| `detection.meeting` | `source` (`MeetingSource`), `evidence` (`browser_addon`, `window_title`, `accessibility`, `process_audio`, `slack`), `browser` (`BrowserKind`, optional) |
| `session.started` | `source`, `trigger` (`auto`, `manual`, `import`, `reconnect`), `segmentSeconds` |
| `session.stopped` | `trigger` (`auto`, `manual`, `quit`, `error`), `seconds`, `segments` |
| `capture.bound` | `track` (`mic`, `remote`), `transport` (`built_in`, `usb`, `bluetooth`, `aggregate`, `virtual`, `other`), `sampleRate`, `channels`, `targets` (remote only) |
| `capture.restarted` | `track`, `reason` (manifest `capture_restart` reason), `count` |
| `capture.health` | `track`, `state` (manifest `source_health` state) |
| `capture.warning` | `code` (`CaptureWarning.dedupKey`) |
| `processing.stage_started` | `stage` (`ProcessingState`), `attempt` |
| `processing.stage_finished` | `stage`, `attempt`, `seconds` |
| `processing.stage_failed` | `stage`, `attempt`, `code` (DiagnosticCode), `retryable` |
| `model.install_started` | `unit` (`LocalModelUnit`) |
| `model.install_finished` | `unit`, `bytes`, `seconds` |
| `model.install_failed` | `unit`, `code` |
| `update.checked` | `outcome` (`up_to_date`, `available`, `failed`), `code` (when failed) |
| `browser.addon_connected` | `browser`, `addonVersion`, `hostVersion`, `protocol` |
| `browser.addon_disconnected` | `browser`, `reason` (`silence`, `closed`, `error`) |
| `browser.connection_rejected` | `browser` (optional), `reason` (`peer_verification`, `capacity`, `protocol`) |
| `browser.message_unparsable` | `browser` |
| `nativehost.started` | `browser` |
| `nativehost.app_unreachable` | `code` |
| `nativehost.exited` | `reason` (`browser_closed`, `app_closed`, `replaced`, `error`), `relayed` |
| `diagnostics.dropped` | `count` (events lost to a full queue or a failed write) |
| `report.sent` | `kind` (`user`, `crash`, `automatic`), `bytes`, `outcome` (`accepted`, `replayed`, `rejected`, `failed`), `status` (HTTP status, when there was one) |

A new kind is added here first, then to the `DiagnosticEvent` enum, with a test
that encodes it.

## DiagnosticCode

A stable string naming a failure category: `<area>.<case>[.<detail>]`, where
detail is a number or a token. Examples:

- `processing.rate_limited`, `processing.server_error.503`
- `processing.audio_unreadable`
- `language_model.unreachable`, `language_model.model_not_found`
- `model.install.network`, `model.install.disk_full`
- `net.NSURLErrorDomain.-1009`
- `error.<domain>.<code>` for an error with no mapping, where the domain matches
  `^[A-Za-z0-9_.]{1,64}$` or is replaced with `other`

Typed errors map to codes at the boundary that catches them. The mapping is
exhaustive over each error enum, so a new case cannot compile without a code.

## Exit classes

`state/launch.json` describes this launch:

```json
{
  "launch": "random UUID, the launch of this launch's event lines",
  "pid": 4242,
  "startedAt": "2026-10-21T03:10:00.123Z",
  "bootSession": "kern.bootsessionuuid",
  "binaryUUID": "LC_UUID of the main executable, lowercase",
  "version": "0.1.8",
  "clean": false
}
```

`startedAt` is the kernel's start time for the process, UTC with
milliseconds, because that is what a crash report's `procLaunch` gives.
`bootSession` and `binaryUUID` are left out when they cannot be read. The file
is written atomically at launch, and a clean exit rewrites it with
`"clean": true`, only when it still holds that launch's record. At the next
launch, Pipit reads the record before writing its own and classifies the
previous launch:

| Class | Evidence | Crash prompt |
| --- | --- | --- |
| `crash` | A Pipit crash report that matches the record (below), whatever `clean` says | Yes |
| `hang` | A Pipit hang report that matches the record. Not produced yet: hang reports are not read | No, listed in diagnostics |
| `clean` | `clean` is true and no report matches | No |
| `system_restart` | The boot session UUID changed and no report matches | No |
| `unclean_unknown` | Same boot, or a boot session that could not be read, and no report: force quit, `kill -9`, debugger, or a report not yet written | No, listed in diagnostics |

The rows are checked in this order. A matching crash report wins over
`clean`: a crash in a teardown handler after `clean` was written is still a
crash.

A report matches the record when all of these hold:

- it is the app's own (`process` is `app`), not the native host's, the
  command line's, or the Safari extension's;
- its `pid` is the record's `pid`;
- its `procLaunch` is at most 120 seconds before the record's `startedAt` and
  at most 2 seconds after it. A report without `procLaunch` matches only when
  it was captured after `startedAt`;
- when both the report and the record name the executable's UUID, they are
  the same.

When two reports match, the one launched nearest `startedAt` is the launch's.

ReportCrash can write a report after Pipit has relaunched. Pipit scans again
2 minutes after launch and upgrades `unclean_unknown` to `crash`, or to `hang`
for a hang report, when a matching report appears. Every other class stands.

## Crash summaries

Read from `~/Library/Logs/DiagnosticReports/<executable>-*.ips`, where the
executable is `Pipit`, `pipit-nativehost`, `pipit-cli`, or
`PipitSafariExtension`. The first line of an `.ips` is a JSON header; the rest
is the report. Only `bug_type` 309, a crash, is read. Hang and spin reports
carry other bug types in a layout Apple does not document and are not read
yet. A report marked `isNonFatal` or `isSimulated` is ignored, since the
process did not end. A report is Pipit's when its bundle identifier is one of
`com.pipit.app`, `com.pipit.nativehost`, `com.pipit.cli`, and
`com.pipit.app.safari-extension`, or, when it names no bundle identifier, when
its process name is one of the four executables. A report that is not JSON, is
cut short, or lacks a pid, an incident identifier, or a time is skipped.

A summary keeps:

```json
{
  "incident": "UUID from the report, lowercase",
  "class": "crash",
  "process": "app",
  "occurredAt": "2026-10-21T03:18:16Z",
  "app": {"version": "0.1.8", "build": 812},
  "os": "15.6.1",
  "osBuild": "24G90",
  "exceptionType": "EXC_BAD_ACCESS",
  "signal": "SIGSEGV",
  "termination": "SIGNAL.11",
  "faultingThread": 0,
  "frames": [{"image": 0, "offset": 123456}],
  "images": [
    {"name": "Pipit", "uuid": "…", "arch": "arm64", "base": 4295000064},
    {"name": "other", "arch": "arm64", "base": 7000000000}
  ]
}
```

`process` is `app`, `nativehost`, `cli`, or `safari_extension`.
`exceptionType`, `signal`, `termination` (`<namespace>.<code>`), and
`faultingThread` are left out when the report has none. A missing version, OS,
OS build, or architecture is `unknown`, and a missing build is 0.

Only the faulting thread's frames, at most 128 from the top, and only the
images those frames name, in the report's order; a frame's `image` indexes the
summary's `images`. A frame without an image index or offset in range is
dropped. An image outside the Pipit bundle, `/System/`, and `/usr/lib/` is
named `other` and carries no `uuid`: no dSYM of ours resolves it, and its UUID
says what someone has installed. Every other string passes the token rule
(Report format) or is replaced with `invalid`, and UUIDs are lowercase.
Dropped: `crashReporterKey`, `asi`, `lastExceptionBacktrace`, exception
reason, message, and subtype, thread names and queues, register state, VM
regions, `procPath`, parent process, and symbol names. Frames are
symbolicated by us with the release dSYMs (`docs/RELEASING.md`).

`crashes/<incident>.json` wraps the summary with what matches it to a launch
record on this Mac; `launchedAt` and `binaryUUID` are left out when the report
has none. Only `summary` goes into a report:

```json
{
  "pid": 4242,
  "launchedAt": "2026-10-21T03:10:00.123Z",
  "binaryUUID": "LC_UUID of the crashed executable, lowercase",
  "summary": {}
}
```

## Report format (schema 1)

A report is one JSON document, gzip-compressed, sent as the request body.

```json
{
  "schemaVersion": 1,
  "reportID": "random UUID, equal to the Idempotency-Key header",
  "kind": "user",
  "createdAt": "2026-10-21T03:18:16Z",
  "deletionSecretHash": "base64url(SHA-256(UTF-8 deletion secret)), 43 chars",
  "app": {"version": "0.1.8", "build": 812, "commit": "40 hex or unknown", "channel": "release", "configuration": "release"},
  "system": {"os": "15.6.1", "osBuild": "24G90", "hardware": "Mac15,3", "arch": "arm64", "memoryGB": 16, "cpuCores": 8, "freeDisk": "20-100GB", "language": "en"},
  "summary": {
    "settings": {},
    "permissions": {},
    "models": [],
    "browserAddOns": [],
    "storage": {},
    "recentFailures": [],
    "diagnostics": {"eventsDropped": 0, "oldestEvent": "…", "eventsIncluded": 1524, "eventsOmitted": 0}
  },
  "events": [],
  "crashes": [],
  "note": "only for kind user, at most 4000 characters",
  "contact": "only for kind user, at most 254 characters"
}
```

`kind` is `user` (Report a Problem), `crash` (sent from the crash prompt, or by
automatic sharing after a crash), or `automatic` (the daily upload). `note` and
`contact` are the only free text and are rejected on any other kind.

**Token rule.** Except `note` and `contact`, every string anywhere in the
report must match `^[A-Za-z0-9_.,:+#=-]{0,64}$`: no spaces, slashes, `@`, or
quotes. The server rejects a report that breaks it. This is a second line of
defence: a title, a name, a path, a URL, or an email address cannot pass it.

**Limits.** Compressed body at most 1,048,576 bytes. Decompressed at most
8 MB. At most 20,000 events, 10 crashes, 128 frames per crash. When the events
do not fit, the newest that fit are sent and `summary.diagnostics.eventsOmitted`
says how many were left out; the preview shows the same.

The fixture `Tests/Fixtures/Diagnostics/report-v1.json` is a
synthetic valid report. The website keeps its own copy of the format and its own
fixture, so a change here is not checked against it until the two are compared
by hand. The schema version stays 1: the website rejects any other, and a new
field that passes its validation (as `recentFailures[].cause` does) does not
need a new version.

### Sections

Built by `DiagnosticSnapshot` (PipitCore) from values `DiagnosticReportCollector`
(PipitServices) reads, and assembled by `DiagnosticBundleBuilder`.

- `app`: `version`, `build` (0 when not a number), `commit`, `channel`
  (`dev` for a `-dev.<sha>` version, `prerelease` for any other suffix,
  `release` for none), and `configuration` (`debug` or `release`).
- `system`: `os`, `osBuild`, `hardware`, and `arch` as `app.launched` records
  them; `memoryGB` rounded to the nearest whole GiB; `cpuCores`, the logical
  core count; `freeDisk` for the home folder's volume; and `language`, the
  language code of the first preferred language, without its region
  (`en` for `en-GB`), or `unknown`.
- **Free disk** is a bucket in decimal gigabytes, never a byte count: `lt5GB`,
  `5-20GB`, `20-100GB`, `gt100GB`, or `unknown` when the volume does not say.
  `<` and `>` break the token rule.
- `summary.settings`: the keys below and nothing else.
- `summary.permissions`: every permission named as in `permission.state`,
  with its state. A grant System Settings shows that the running build cannot
  use is `restricted`.
- `summary.models`: one row per unit that has a receipt or that the settings
  need, in `LocalModelUnit` order. `state` is `installed` (the receipt names
  the model files this build loads), `outdated` (other files), or, for a
  needed unit with no receipt, `installing`, `failed`, or `missing`. A
  FluidAudio model fetched from its repository's `main` branch is
  judged by the model named before ` @ `, so a receipt an older FluidAudio
  wrote for the same files stays `installed`. Whisper and the diarizer are
  judged by the whole revision.
  `revision` is the receipt's with ` @ ` written `_` and any other space `-`
  (`parakeet-tdt-0.6b-v3-int8_FluidAudio-0.18.2`), and for whisper without
  WhisperKit's `openai_whisper-` prefix
  (`large-v3-v20240930_turbo_632MB_argmax-oss-swift-1.1.0`), or `invalid` when
  that still breaks the token rule. `bytes` is the receipt's. A receipt's
  `detail` is never read.
- `summary.browserAddOns`: one row each for `firefox`, `chrome`, and
  `safari`. `state` is `on` while the add-on holds its connection, `off` when
  it has not connected this launch, and `disconnected` when it did and
  dropped. `addonVersion`, `hostVersion`, and `protocol` are what the add-on
  said when it connected; Firefox's fall back to what it last reported, kept
  in settings. `hostManifest` is whether the native messaging manifest is in
  place: Firefox's, or for Chrome any Chromium browser's.
  `chromiumHostManifests`, on Chrome's row only, maps each Chromium browser
  that has run on this Mac (`chrome`, `chrome_beta`, `chrome_canary`,
  `chromium`, `brave`, `microsoft_edge`, `arc`, `vivaldi`) to whether its own
  manifest is in place, since each reads only its own folder. Safari's row has
  no host fields: its extension does not use the host.
- `summary.storage`: `meetings`, counted as the Meetings window counts them,
  and `freeDisk` for the meetings folder's volume.
- `summary.recentFailures`: the ten newest failures still standing on
  meetings: `stage`, `code` (the DiagnosticCode recorded with the failure, or
  `unknown` for one recorded before codes were kept), `retryable`
  (whether this kind of failure is retried within a run; the failure
  shown stopped that run, so it is the kind's property, not a promise), `cause` (`same_result`, `settings`
  or `waiting`: what another attempt would change), `attempts` (failures at that
  stage that repeat the same result, counted across launches; waiting and
  Settings failures and a run a quit interrupted are not counted), and `at`. Only a
  `same_result` failure with 3 or more attempts has used them all and waits for
  Retry; `settings` and `waiting` failures are started again at every launch.
  `cause` is absent from reports by older builds, and for a failure stored
  before causes were recorded it is inferred from the code. The failure's
  message is never read; it is prose for the person and can name a file.
- `summary.diagnostics`: `eventsDropped`, the sum of every
  `diagnostics.dropped` count in the log; `oldestEvent`, the oldest event on
  this Mac, left out when there is none; `eventsIncluded`; and
  `eventsOmitted`.

### Settings in a report

An allowlist written key by key in `DiagnosticSnapshot.settings`. A field
added to `AppSettings` stays out of reports until it is added there, here,
and to the test that holds the two equal. Free text never appears: it becomes
a count or a yes/no.

| Key | Value |
| --- | --- |
| `launchAtLogin`, `showNotifications`, `showsDockIcon`, `receivesBetaUpdates`, `hasCompletedOnboarding` | Booleans |
| `transcriptionBackend`, `diarizationBackend` | `local` or `openai` |
| `localTranscriptionModel` | `LocalTranscriptionModel` |
| `cloudTranscriptionModel` | One of the models Settings offers, else `custom` (`none` when empty) |
| `recognizeKnownVoices`, `rememberRecurringVoices`, `learnMyVoice`, `learnFromCorrections` | Booleans |
| `hasLocalUserIdentity` | Whether a voice identity stands for the person using this Mac |
| `vocabularyHintCount` | How many vocabulary hints there are |
| `metadataProvider` | `apple-intelligence`, `openai`, `openrouter`, `ollama`, or `custom` |
| `metadataModel` | Apple Intelligence: `on-device`. OpenAI: one of the models Settings offers, else `custom`. OpenRouter: a catalogue identifier `vendor/model` written `vendor:model`, else `custom`. Ollama and a custom endpoint: always `custom`. `none` when empty |
| `metadataContextTokens` | The context window requests are sized to |
| `hasOpenAIKey`, `hasOpenRouterKey`, `hasCustomEndpointKey` | Whether the Keychain holds a key, asked without reading it |
| `customEndpointScheme` | `none` (nothing typed), `http`, `https`, or `other` (not a web address) |
| `customEndpointIsLoopback` | Whether the endpoint is `localhost`, `127.x`, or `::1` |
| `generateTitle`, `generateDescription`, `generateNotes`, `generateSummary`, `suggestSpeakers`, `suggestFolders`, `filesMatchingMeetings`, `noticesRecurringMeetings` | Booleans |
| `folderReach` | `SuggestionReach` |
| `hasLocalUserName` | Whether a name other than the default is set |
| `segmentSeconds`, `preRollSeconds`, `meetingEndGraceSeconds`, `meetingReconnectWindowSeconds` | Numbers |
| `alwaysRecordAppCount`, `neverRecordAppCount` | Lengths of the two application lists |
| `detectionPaused` | Boolean |
| `slackAutoStart`, `googleMeetAutoStart`, `zoomAutoStart`, `teamsAutoStart`, `discordAutoStart`, `faceTimeAutoStart`, `unknownCallsAutoStart` | `always`, `ask`, or `never` |
| `slackAutoStop`, `googleMeetAutoStop`, `zoomAutoStop`, `teamsAutoStop`, `discordAutoStop`, `faceTimeAutoStop`, `unknownCallsAutoStop` | Booleans |
| `storageRoot` | `default` or `custom` |
| `storageVolume` | `internal`, `external`, `network`, `cloud_synced` (in iCloud Drive, under `~/Library/CloudStorage`, or synced in place by iCloud), or `unknown` |
| `firefoxProfileAccess` | `notAsked`, `allowed`, or `blocked` |
| `firefoxSensorHasConnected` | Boolean |

### Building a report

`DiagnosticBundleBuilder.build` takes the sections, every event line on this
Mac (`events/`, both families, and the Safari extension's file), and the
crash summaries in `crashes/`, with the report ID, kind, time, and deletion
secret hash its caller made. Events are read back through `DiagnosticEvent`,
so a line this build cannot read is left out, and written again as the line
schema writes them; one whose strings break the token rule is left out too.
They go out in time order. When they do not fit, the oldest are left out:
first past 20,000, then until the JSON is under 8 MB and the gzipped body
under 1,048,576 bytes, and `eventsOmitted` counts them. A report may start
at a time, and then leaves out the events and the crashes before it, without
counting them as omitted: the daily upload starts where the last confirmed
one did, and a `crash` report at the crashed launch's start. At most ten
crashes, newest first. The result passes `DiagnosticReportValidator`, or
nothing is produced.

Report a Problem asks the report sender for the report ID and the deletion
secret before it builds the preview, so the ID the preview shows is the one
sent, and the preview, the export, and the sent body are one report but for
the note and contact. Closing the window without sending gives the ID and
secret back, and the secret is deleted from the Keychain. A report the
service refuses takes its secret with it, and the next **Send** goes under a
new ID. Automatic sharing builds its reports the same way, each under a new
ID.

Measured with the synthetic log in `DiagnosticBundleTests`: 14 days of
typical use (1,180 events, 272 KB of log) makes a 275 KB report that gzips
to 25 KB. A log near the 10 MB cap (35,450 events, 7.0 MB) is cut to the
20,000 newest, 3.9 MB, 164 KB gzipped, with 15,450 omitted.

## Export

**Export Diagnostics** in Settings and **Export…** in Report a Problem save
`Pipit-Diagnostics-<UTC time>.zip`, such as
`Pipit-Diagnostics-20261021T031816Z.zip`, holding one folder of the same
name with:

- `report.json`, the report pretty-printed;
- `report.json.gz`, the exact body **Send** uploads;
- `README.txt`, what each section is and what is never included.

The archive is written in process (`DiagnosticArchive`: DEFLATE entries and
UTF-8 names, no ZIP64). An export carries a note or contact only when the
person typed one. **Export…** in Report a Problem saves the report under the
ID it would be sent with; nothing is sent, and the ID and its secret are given
back when the window closes unless the report was sent. **Export
Diagnostics** in Settings saves a `user` report under a random ID and a
hash-shaped value no secret is held for.

## Report service

Hosted by the website project on Vercel, storing into its Neon Postgres
database. Base URL: `https://pipit-website.vercel.app`.

| Request | Response |
| --- | --- |
| `POST /api/reports` with `Content-Type: application/vnd.pipit.report+json`, `Content-Encoding: gzip`, `Idempotency-Key: <reportID>` | `201 {reportID, receivedAt, expiresAt}`; `200` with the same body for a replay of the same ID and contents; `409` for the same ID with different contents; `400 {error}` for an invalid report; `413` too large; `415` wrong type; `429` rate limited; `503` daily cap or storage full |
| `GET /api/reports/<id>` with `Authorization: Bearer <deletion secret>` | `200 {reportID, receivedAt, expiresAt}` or `404` |
| `DELETE /api/reports/<id>` with `Authorization: Bearer <deletion secret>` | `204` or `404` (unknown ID and wrong secret look the same) |
| `GET /api/cron/expire-reports` with `Authorization: Bearer <CRON_SECRET>` | `200 {deleted}`; Vercel Cron calls it daily |

`/reports/delete` on the website takes a deletion code and deletes the report.

**Idempotency.** The app creates the report ID and the deletion secret (32
random bytes, base64url) before the report is built, stores the secret in the
Keychain and, before the first attempt, the exact body in `outbox/`, and
retries with the same ID and body.
The server inserts with `ON CONFLICT (id) DO NOTHING` and compares the stored
body hash and deletion hash; equal is a replay, different is `409`.

The secret is 32 bytes from `SecRandomCopyBytes`, written as canonical
base64url (43 characters, no padding). `deletionSecretHash` is
base64url(SHA-256(UTF-8 of that string)). The Keychain account is the report
ID in lowercase, and the report ID is a lowercase UUID everywhere the app
writes it.

**Deletion code.** Shown in Settings as `<reportID>.<deletion secret>` with
**Copy Deletion Code**. It works on the website from any Mac. **Delete from
Server** sends the `DELETE`; on `204` or `404` the receipt and the Keychain
item are removed.

**The app's requests.** The base URL is the Info.plist key
`PipitReportServiceURL`, or `https://pipit-website.vercel.app` when the key is
missing, empty, or not an http or https URL. Every request carries
`User-Agent: Pipit/<version>` and nothing the table above does not name. The
session is ephemeral, with no cookie store, cache, or credential store. A
request waits 30 seconds for an answer and a transfer at most 60. Log lines
name the report ID, the compressed size, and the status, never a body, a
secret, a note, or a contact.

**Outbox.** `outbox/<reportID>.json.gz` is written before the first attempt
and never rewritten; `<reportID>.state.json` beside it holds:

```json
{
  "reportID": "lowercase UUID",
  "kind": "user",
  "createdAt": "the report's createdAt",
  "queuedAt": "2026-10-21T03:18:16.000Z",
  "automatic": false,
  "bytes": 48213,
  "attempts": 1,
  "nextAttemptAt": "2026-10-21T03:19:01.000Z"
}
```

`automatic` marks a report automatic sharing queued; a report the person
sent, from Report a Problem or the crash prompt, is false. What an attempt
does with the report:

| Answer | The report | `report.sent` outcome |
| --- | --- | --- |
| `201`, or `200` with this report's receipt | Moves to `sent.json` | `accepted`, `replayed` |
| `409`, `400`, `413`, `415`, any other `4xx` | Dropped with its secret | `rejected` |
| `429`, `5xx`, no answer, or a `2xx` without this report's receipt | Kept for another attempt | `failed` |

A wait doubles from 60 seconds to at most 6 hours, its upper half jittered,
and is never shorter than `Retry-After` (seconds or an HTTP date, capped at 6
hours). A pass over the outbox stops at the first report that fails, since
the next would meet the same limit. A report still unconfirmed 7 days after it
was queued is dropped with its secret. A report that would break the token
rule or the limits is refused before it is sent.

`sent.json` is `{"receipts": [...]}`, newest first, each
`{reportID, kind, sentAt, receivedAt, expiresAt, bytes}`: `sentAt` is when the
Mac had the answer and the other two times are the service's.

**Server-side storage.**

```sql
create table diagnostic_reports (
  id uuid primary key,
  received_at timestamptz not null default now(),
  expires_at timestamptz not null,
  kind text not null check (kind in ('user', 'crash', 'automatic')),
  schema_version int not null,
  app_version text not null,
  app_build int not null,
  os_version text not null,
  hardware text not null,
  summary jsonb not null,
  note text,
  contact text,
  body_sha256 bytea not null,
  deletion_hash bytea not null
);
create table diagnostic_report_bodies (
  report_id uuid primary key references diagnostic_reports (id) on delete cascade,
  body bytea not null
);
```

The service stores no IP address and logs only the report ID, size, kind, and
outcome. Vercel processes request metadata (IP address, user agent, path) to
serve and protect the site and keeps runtime logs for one hour on the Hobby
plan; that is outside Pipit's control.

**Retention.** `expires_at` is 90 days after receipt. A daily Vercel Cron job
deletes expired reports, so a report is gone within about a day after 90 days.
Neon keeps 6 hours of history, so a deleted row can be restored for up to 6
hours after deletion. A report deleted by its sender is removed at once, with
the same 6-hour window.

**Abuse limits.** One Vercel WAF rate-limit rule on `/api/reports` (5 requests
per 10 minutes per IP), a global cap of 500 reports a day, and a refusal to
store new reports once the database passes 400 MB. The free plan's storage
limit has been reported as both 0.5 GB and 1 GB, so the threshold sits under
the lower one.

## Automatic sharing

Off by default, and off for a settings file written before the setting
existed (`sharesDiagnosticsAutomatically`). Turning it on first shows what is
sent and asks. When on:

- A crash summary is sent at the next launch after a confirmed crash.
- The events since the last confirmed upload are sent once a day.
- Nothing is sent while recording or processing, in Low Data Mode, or on an
  expensive network.
- A failed send retries with backoff and the same report ID; after 7 days the
  report is dropped.
- Turning it off stops sending and empties the outbox of the reports it
  queued.

In detail. The scheduler looks 2 to 10 minutes after launch, then every 15
minutes. A look first retries what is due in the outbox: reports the person
sent always, automatic ones only when nothing below holds them back. While the
setting is off nothing else happens, and nothing automatic is built.

- **Holds.** Recording, a meeting about to record or ending, or processing;
  no network; Low Data Mode (`isConstrained`); an expensive network
  (`isExpensive`, cellular or a hotspot). The look is skipped and the next one
  tries again.
- **Start.** The first look with the setting on writes
  `state/automatic-sharing.json`: events from that moment on, the first daily
  report 24 hours plus up to an hour later. Events collected before it was
  turned on are never sent.
- **Crash.** A `crash` found at launch, or by the rescan 2 minutes later, is
  noted in the state file and sent 1 to 5 minutes later as a `crash` report
  with the events and crash summaries from the crashed launch's start. Each
  incident is sent once.
- **Daily.** When due, and when no daily report is already queued, an
  `automatic` report with the events and crash summaries since
  `eventsSince`. When the service confirms it, at once or on a retry,
  `eventsSince` moves to that report's `createdAt`, which is taken before the
  log is read. The next one is due 24 hours plus up to an hour after the
  attempt, whatever its answer.
- **Off.** The state file is deleted, and every automatic report in the
  outbox is removed with its secret. One that was already attempted is also
  deleted from the service, best effort: the service may have stored it with
  its answer lost. Turning sharing on again starts from that moment.

```json
{
  "eventsSince": "2026-10-21T03:18:16.000Z",
  "nextDailyAt": "2026-10-22T03:41:02.000Z",
  "pendingCrashes": [{"incident": "lowercase UUID", "since": "…", "notedAt": "…"}],
  "sentCrashes": ["lowercase UUID, the 50 newest"]
}
```

## Crash prompt

When the previous exit is classified `crash`, at launch or by the rescan, and
automatic sharing is off, the incident is added to `state/crash-offers.json`.
If it was not there, Pipit posts one notification, "Pipit quit unexpectedly",
with **Review…**, and sets `PipitRuntime.crashReportOffer`, which marks
**Report a Problem…** in the status menu until the person opens Report a
Problem by either route. The offer is kept in memory only, so the mark ends
with the launch.

**Review…**, or a click on the notification, opens Report a Problem on a
`crash` report: the events and crash summaries from the crashed launch's
start, with no note or contact, to read before sending. **Report a
Problem…** from a menu opens the ordinary `user` report, which holds every
crash summary on this Mac and takes a note. A dismissed or ignored
notification sends nothing. `hang`, `unclean_unknown`, `system_restart`, and
`clean` are never offered. The notification follows the Show notifications
setting; the mark does not.
