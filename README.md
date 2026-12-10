![Pipit meeting recorder](Assets/Pipit/README/pipit-readme-hero.png)

# Pipit

[![CI](https://github.com/Neeeser/Pipit/actions/workflows/ci.yml/badge.svg)](https://github.com/Neeeser/Pipit/actions/workflows/ci.yml)
![macOS 15+ on Apple Silicon](https://img.shields.io/badge/macOS_15%2B-Apple_Silicon-000000?logo=apple&logoColor=white)
[![MIT License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Pipit is a meeting recorder for macOS. It sits in the background, records and
transcribes your meetings in any app, writes notes on them, and keeps them
organized. It works offline, runs entirely on your Mac by default, and is
private by design.

## Install

Pipit requires macOS 15 or later on a Mac with Apple Silicon.

Download the newest disk image from [GitHub Releases](https://github.com/Neeeser/Pipit/releases)
and drag Pipit into Applications.

## Features

- 🎙️ **Records on its own**: Pipit notices when a call starts in Zoom, Meet,
  Teams, Slack, or any other app and starts recording. No bot joins the meeting.
- 🧠 **Transcribes on your Mac**: speech models on your Mac turn each call into a
  transcript you can edit.
- 🗣️ **Knows who's talking**: Pipit tells speakers apart and learns their voices,
  so people you meet again are named for you.
- 📝 **Writes your notes**: Pipit can write a title, summary, and notes for each
  meeting, on your Mac with Apple Intelligence or Ollama, or with a cloud model
  you set up.
- 🗂️ **Keeps meetings organized**: every meeting is in one searchable window, and
  Pipit suggests a folder for each one.
- 📂 **Plain files in your Documents folder**: Pipit saves each meeting to
  `~/Documents/Pipit` as Markdown files, with the audio next to them.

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
| WhatsApp | 🕒 | [Planned](https://github.com/Neeeser/Pipit/issues/204) |
| Telegram | 🕒 | [Planned](https://github.com/Neeeser/Pipit/issues/205) |
| Signal | 🕒 | [Planned](https://github.com/Neeeser/Pipit/issues/206) |

In the browser, these integrations need the Pipit add-on in Chrome, Firefox, or
Safari. To ask for another app, [open a feature request](https://github.com/Neeeser/Pipit/issues/new?template=feature_request.md).

## Privacy

Local transcription, speaker separation, and voice recognition keep meeting
audio on your Mac. You choose where anything else goes: Pipit sends audio or
transcript text only to a cloud provider you set up, and titles, summaries, and
notes can stay on your Mac with Apple Intelligence or Ollama.

Pipit has no account or hosted meeting database. Voice profiles stay under
Application Support and are excluded from meeting folders and exports.

## Command line and agent skill

Pipit includes a `pipit` command for reading your meetings from the terminal, and
a skill that lets Claude Code, Codex, and other coding agents use it. Install
both from the Agents page in Settings, or with:

```sh
/Applications/Pipit.app/Contents/MacOS/pipit-cli install
```

`pipit meetings list --json` lists meetings and `pipit meetings show ID --json`
names the files of one. The command only reads. `pipit-cli uninstall` removes
both.

The skill also installs with a skill installer:

```sh
npx skills add Neeeser/Pipit
```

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
