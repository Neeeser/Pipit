# Pipit for Linux

This preview records meetings, transcribes them locally after you download the speech models, and lets you search your recordings. Choose `linux-x64` for a PC with an Intel or AMD processor or `linux-arm64` for a 64-bit ARM computer.

Use a glibc desktop distribution with [the system libraries required by .NET 10](https://learn.microsoft.com/en-us/dotnet/core/install/linux-ubuntu-install#dependencies). The package includes the .NET runtime. The window uses [X11, including XWayland on Wayland desktops](https://docs.avaloniaui.net/docs/platform-specific-guides/linux/).

## Open Pipit

Extract the archive where you want to keep the app. Open a terminal in the extracted `Pipit` folder and run the checks below. They inspect the display and audio services without starting a recording.

```sh
./check.sh
./Pipit
```

Recording uses [PipeWire’s PulseAudio service](https://docs.pipewire.org/page_man_pipewire-pulse_1.html) or PulseAudio, plus the utilities `/usr/bin/pactl` and `/usr/bin/parec`. Imports, converting recordings and playback need FFmpeg with `ffmpeg` and `ffplay` on your PATH. On Ubuntu, look for `pipewire-pulse`, `pulseaudio-utils` and `ffmpeg` in your package manager. If your audio service is already working, keep it running.

To open Pipit from your applications menu, run these commands inside that same folder. They create a shortcut for your account. Repeat them if you move the app.

```sh
./make-launcher.sh
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/applications"
cp Pipit.desktop "${XDG_DATA_HOME:-$HOME/.local/share}/applications/"
```

## Record a meeting

Choose **Record** and tell everyone before you start. Your desktop’s audio service may allow recording without displaying a permission prompt. Check the recording indicator in Pipit. Recording audio does not capture the screen.

| Recording option | What Pipit saves |
| --- | --- |
| **Microphone only** | The default microphone, including sounds picked up in the room. |
| **Microphone and all computer audio** | The microphone and everything playing on the default output. This can include notifications and other apps. |
| **Microphone and a named app** | The microphone and one audio stream belonging to the app. Several browser tabs can share a stream. If Pipit cannot identify one stream, close other audio in the same app and try again. |

For a browser call, enable the extension in **Settings → Browsers** and follow the instructions there. The package includes the unpacked Chrome extension in `browser/Chrome`. Browser packages installed through Flatpak or Snap may block communication with Pipit. If the extension stays disconnected, you can still record manually. Reconnect the extension after moving the app.

Automatic recording is optional. You can enable it in **Settings → Recording**. Keep Pipit open while you want it to detect calls. Download the speech models in **Settings → Transcription** whenever you’re ready. Recordings wait on disk until the models are available.

## Find your files

Open **Settings → Storage** to see your meeting folder. A meeting contains audio, transcripts, notes and identifying details in ordinary files. Choose a private folder.

If you choose **Transcribe with OpenAI**, Pipit sends the recording to OpenAI. **Settings → Cloud transcription** also lets you enable this for new recordings. A cloud summary provider receives transcript text for summaries and suggested titles. On Linux, enter your API keys each time you open Pipit.

To browse meetings from Pipit for Mac, copy the whole `Meetings` folder into a separate folder. Include hidden files and preserve links as links. In **Settings → Storage → Change folder**, choose the folder that contains the copy of `Meetings`. The Mac recordings open read-only. Pipit reads the transcript and speaker names from `.pipit` or `raw` and plays `recording.m4a`. It does not need the temporary tracks on the Mac.

Use `./cli/pipit --help` to see the read-only commands. For example, `./cli/pipit meetings list --limit 5` lists your five most recent meetings. Add `--root /path/to/Meetings` to read another archive without changing your settings.

## Build from source

Install the .NET 10 SDK, Node.js and Python 3 on the build machine. From the repository root, run one of the following commands.

```sh
Desktop/build-linux.sh linux-x64
Desktop/build-linux.sh linux-arm64
```

The first command creates `.build/desktop/linux-x64/Pipit-linux-x64.tar.gz`. The second writes the ARM build under `.build/desktop/linux-arm64`. Build logs sit next to the archives.
