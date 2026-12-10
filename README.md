![Pipit meeting recorder](Assets/Pipit/README/pipit-readme-hero.png)

# Pipit

[![CI](https://github.com/Neeeser/Pipit/actions/workflows/ci.yml/badge.svg)](https://github.com/Neeeser/Pipit/actions/workflows/ci.yml)
![macOS 15+ on Apple Silicon](https://img.shields.io/badge/macOS_15%2B-Apple_Silicon-000000?logo=apple&logoColor=white)
[![MIT License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Pipit is an open-source meeting recorder for macOS. It detects calls as they
start, records your microphone and meeting audio separately, then creates an
editable transcript with speaker labels.

Transcription and speaker recognition run on your Mac by default. Pipit stores
recordings, transcripts, and notes as ordinary files on disk.

## Install

Pipit requires macOS 15 or later on a Mac with Apple Silicon.

Download the newest disk image from [GitHub Releases](https://github.com/Neeeser/Pipit/releases)
and drag Pipit into Applications.

Open Pipit and grant the permissions shown during setup. Pipit then runs from
the menu bar.

Pipit checks for a new version once a day and installs it in place when you
accept the update.

## Features

```text
detect the call -> record separate tracks -> transcribe and identify speakers -> save the meeting
```

- Detects calls in any app that uses your microphone, and reads meeting names
  and attendees from [common meeting apps](#meeting-app-integrations)
- Starts recording before it confirms a call, so the recording includes the
  opening
- Records the microphone and meeting application as separate audio tracks
- Transcribes locally with Apple SpeechAnalyzer, Parakeet, or Cohere Transcribe 2,
  word for word or without ums and repeated words, or with OpenAI if you choose it
- Separates speakers and recognizes voices across meetings
- Writes titles, summaries, and notes with Apple Intelligence on your Mac
  (macOS 27 and later), OpenAI, OpenRouter, Ollama on your Mac, or any server
  with a chat completions API
- Imports WAV, M4A, MP3, CAF, AIFF, and MP4 recordings, filed under the date the
  recorder wrote
- Opens every past meeting in one window, searched by title, speaker, and transcript
- Saves editable transcripts, summaries, notes, and source audio to disk
- Lets [coding agents](#use-with-coding-agents) find and read your meetings
  through the `pipit` command and an agent skill

## Meeting app integrations

Pipit records calls in any app that uses your microphone. In these apps it also
reads the meeting's name, when you join and leave, and who is in the call, which
it uses as hints for speaker names.

| App | Integration | Notes |
|---|:---:|---|
| Google Meet | ✅ | In the browser |
| Zoom | ✅ | App and browser. In the browser, names from the call need the Participants panel open |
| Microsoft Teams | ✅ | App and browser |
| Slack huddles | ✅ | App and browser |
| Discord | ✅ | App and browser |
| FaceTime | ✅ | FaceTime app |
| WhatsApp | ❌ | [Planned](https://github.com/Neeeser/Pipit/issues/204) |
| Telegram | ❌ | [Planned](https://github.com/Neeeser/Pipit/issues/205) |
| Signal | ❌ | [Planned](https://github.com/Neeeser/Pipit/issues/206) |

In the browser, these integrations need the Pipit add-on in Chrome, Firefox, or
Safari. To ask for another app, [open a feature request](https://github.com/Neeeser/Pipit/issues/new?template=feature_request.md).

## Privacy

Local transcription, speaker separation, and voice recognition keep meeting
audio on your Mac. Pipit uploads audio only when you select a cloud speech
model. Optional titles, summaries, and notes send transcript text to the model
you configure.

Pipit has no account or hosted meeting database. Voice profiles stay under
Application Support and are excluded from meeting folders and exports.

## Use with coding agents

Pipit includes a `pipit` command and an agent skill that let Claude Code, Codex,
and other agents list your meetings and read their transcripts. Install both
from the Agents page in Settings, or with:

```sh
/Applications/Pipit.app/Contents/MacOS/pipit-cli install
```

`pipit-cli uninstall` removes them. `pipit meetings list --json` lists meetings
and `pipit meetings show ID --json` names the files of one. The command only
reads. The skill is also in [`skills/pipit`](skills/pipit) for skill installers.

## Documentation

- [Website](https://pipit-website.vercel.app/)
- [Contributing](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)
- [Releases](https://github.com/Neeeser/Pipit/releases)
- [Security policy](SECURITY.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Benchmarks](Benchmarks/README.md)
- [Verification](docs/VERIFICATION.md)
- [Releasing](docs/RELEASING.md)

## License

Pipit is available under the [MIT License](LICENSE).
