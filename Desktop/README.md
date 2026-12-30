# Pipit for Windows and Linux

Record a call or import audio, follow the transcript, and jump to the part where a person spoke. This preview runs on Windows 11 x64 and Linux x64 or ARM64. It includes the .NET runtime. Offline transcription needs a separate download of about 680 MB.

![The Meetings window showing a sample call, speakers, transcript and playback timeline](Meetings.png)

## Open the preview

On **Windows**, extract the whole ZIP, open the `Pipit` folder and run `Pipit.exe`. If the microphone is unavailable, open Windows Settings → Privacy & security → Microphone and allow desktop apps to use it. See [Start Here](Start%20Here.txt) for the optional per-user installation, updates and removal.

On **Linux**, extract the archive, open a terminal in the `Pipit` folder and run `./check.sh`, then `./Pipit`. You need X11 or XWayland, PulseAudio or PipeWire with PulseAudio support, and FFmpeg. The [Linux guide](Linux.md) covers the required tools and desktop shortcut.

For macOS, use [Pipit for Mac](../README.md). The released Mac app still uses SwiftUI and the Mac audio and speech integrations.

## Try a meeting

1. Choose **Download** during setup or open **Settings → Transcription** later. You can record while the models download. Pipit checks the files before it starts transcribing.
2. Choose **Import** to try a file. To record a call, tell everyone first, then choose **Record**. Choose the microphone alone for a room, a named app for a call, or all computer audio to include everything playing on the output. Other tabs in a selected browser can be audible. Pipit records audio without capturing screen images.
3. Choose **Live transcript** during recording to follow the conversation. Press **Stop** to save. If the speech models are missing, the recording waits for them.
4. Open the meeting and select a speaker to jump to their next turn. Click a word to play from there. Use **Notes** for your own text. The scissors let you preview a range before confirming a permanent cut on a single recording made here.

Automatic recording starts off. Choose the apps in **Settings → Recording**. Pipit looks for microphone and playback activity in supported desktop call apps. Keep Pipit running. The Windows preview can start at sign-in and stay in the system tray.

For browser calls, enable **Settings → Browsers** and follow the instructions there. The package contains the unpacked extension for Chrome, Edge and Brave. It can report call status, titles, participants and the active speaker on supported sites. The browser and the meeting site determine which details are available. Connecting the extension and enabling automatic recording are separate choices.

## Files and services

**Settings → Storage** shows the meeting folder. Each meeting can contain a playable recording, Markdown transcript, notes, summary, original audio and speaker information. Choose a private folder. The desktop app reads Mac meeting folders, including the older `raw` layout and the newer `.pipit` layout. Open those meetings on a Mac to edit them. Desktop recordings use their own `raw` folder.

The [speech models](Pipit.Speech/NOTICES.md) download from GitHub and Hugging Face. Transcription, speaker separation and saved voice matching run locally by default. Saved voices live outside the meeting folders. To remove one, open **People** and choose **Forget saved voice**.

- **Cloud transcription** sends audio to OpenAI when you choose it. Automatic uploads need separate confirmation.
- **Summaries** can use a model installed in Ollama on this computer or send transcript text to a provider you select. Cloud services may charge for use. Windows protects saved keys for the signed-in account. Linux keeps keys for the current session.
- **Diagnostics** shows the version, platform, model installation status and recent error categories. You can preview and save the report yourself.

The command-line tool reads the meeting files. From the extracted folder, try `.\cli\pipit.exe meetings list --limit 5 --json` on Windows or `./cli/pipit meetings list --limit 5 --json` on Linux. Run it with `--help` for filters and the meeting details command.

## Build from source

Use Bash on macOS or Linux with the .NET 10 SDK, Node.js and Python 3. The first build downloads NuGet dependencies and license files. From the repository root, choose a target.

```sh
./Desktop/build-windows.sh
./Desktop/build-linux.sh linux-x64
./Desktop/build-linux.sh linux-arm64
```

The portable ZIP and its SHA-256 checksum are in `.build/desktop/windows`. The Linux archives are in `.build/desktop/linux-x64` and `.build/desktop/linux-arm64`. These preview builds are unsigned. The scripts leave the system installation alone.

Both platforms use the same Avalonia windows and controls in `Pipit.Desktop`. Capture, media playback, browser registration and credential storage have platform-specific code. On a Mac with Xcode, `./Desktop/build-mac.sh` builds a separate development app with the shared interface and a Swift capture bridge. It uses a separate meeting folder. Use the native Mac app for automatic detection and Apple services.

## Test

Install FFmpeg on macOS or Linux. Run `./Desktop/test.sh` to check the archive, capture, speech, cloud transcription, CLI and window. The default tests use generated audio, temporary files and simulated provider responses. Run `./Desktop/test.sh --native-ui --screenshots` in a desktop session to open the actual windows and save images and logs in `.build/desktop-tests`.

On macOS, `./Desktop/build-mac.sh --test` also checks the Swift audio bridge and passes a synthetic archive between both readers. On Windows, run `.\Desktop\Test-WindowsPackage.ps1 -Package path\to\Pipit` from the source checkout with an extracted package. It tests installation and removal inside a temporary folder.
