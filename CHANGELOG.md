# Changelog

What changed in each release, written for the person updating Pipit. Each
section becomes the top of its GitHub release and the notes in the app's
update window. The [releases page](https://github.com/Neeeser/Pipit/releases)
adds a thanks line for contributors and a link to the full comparison below it,
and holds the notes for releases before 0.1.9. See [docs/RELEASING.md](docs/RELEASING.md) for
how a section gets written.

## 0.1.15

Pipit can now record calls automatically in more apps. The live transcript keeps more short replies and does a better job of telling speakers apart when they talk over each other.

### New
- Pipit recognizes calls in the Zoom, Microsoft Teams and Discord apps. It can also detect Teams and Discord calls in your browser.
- Pipit recognizes FaceTime calls on your Mac and Slack huddles in your browser.
- When you leave a call, a countdown shows how long you have to rejoin the same recording.
- The live transcript shows each speaker’s words as a chat in a window you can resize.
- You can download Cohere Transcribe 2 or the smaller Cohere Transcribe 2 Nano to transcribe on your Mac. Choose whether to keep filler words like “um.”
- You can download, choose and remove transcription models from one list in Settings.
- You can play the recording and read the transcript while Pipit writes the summary.

### Fixes
- Pipit picks up more one-word replies after long pauses.
- The live transcript is less likely to add words during silence or miss the last reply.
- When two people speak for the same amount of time on a live transcript line, Pipit leaves the name blank.
- Google Meet microphone controls no longer show up as speaker names.
- Pipit can remove echo even when it receives your microphone audio slightly ahead of the call audio.
- Both sides of a call stay in sync if the microphone starts late or the audio cuts out briefly.
- Pipit waits until you’re admitted to a Google Meet call to start recording.
- In a browser call, Pipit is less likely to switch to the microphone built into your headphones when the call is using a different one.
- Pipit no longer turns the microphone back on after you stop recording a browser call.
- If Apple Intelligence cuts a summary short, Pipit retries just that part.
- Command-F puts the cursor in the transcript search field. Option-Command-F searches your meetings.

### If you used a retired model
- If you used Whisper or Cohere Transcribe 03-2026 on your Mac, Pipit switches to Apple Speech on macOS 26 or later and Parakeet on earlier versions.
- If you used gpt-transcribe in the cloud, Pipit switches to gpt-4o-transcribe-diarize.

## 0.1.14

Pipit records you and the call correctly with any headphones or microphone, and the meetings list can be grouped by day, week or meeting name.

### New
- Pipit records the microphone your meeting app is using, and follows it when you switch devices during a call.
- You can group the meetings list by day, week or meeting name from one filter menu.

### Fixes
- Your voice is no longer missing from meetings recorded with Bluetooth headphones.
- The other side of a call is no longer saved too fast when you wear Bluetooth headphones.
- Pipit no longer switches Bluetooth headphones into their lower-quality call mode before you join a meeting.
- A meeting where your microphone stopped recording now finishes with the other side's transcript instead of failing.
- Pipit no longer keeps using CPU after a call where the live transcript was open.
- The meetings window shows your meetings as soon as it opens and stays quick with thousands of them.
- Pipit no longer warns that a call isn't being recorded while you wait for others to speak.
- Trim finishes as soon as the meeting is cut, without waiting for the new summary.
- Trim shows on a meeting you open from its ready notification.
- A sidebar comes back after you drag it shut, and the summary panel slides in and out.
- Folder tags stay lined up beside the faces when you resize the sidebar.

## 0.1.13

Pipit tells speakers apart more accurately and shows its progress while it processes a meeting.

### New
- Pipit separates speakers more accurately once you install the new speaker model from Settings.
- Unnamed speakers are numbered in the order they first talk.
- Pipit shows each step and a progress bar while it processes a meeting.

### Fixes
- The browser add-on cards no longer say an installed add-on is missing.
- A Google Meet participant no longer shows up as two speakers.
- Pipit now names Google Meet speakers when people talk over each other.
- Your words are no longer dropped when you repeat what the other side just said.
- Settings no longer asks you to re-download models that are already current.
- Settings no longer shows a disk as full when it has free space.

## 0.1.12

Pipit can now use Apple Intelligence to write meeting summaries, and it uses much less CPU and memory.

### New
- Pipit can now use Apple Intelligence to write meeting summaries.

### Fixes
- Pipit uses far less CPU and memory while it sits idle.
- Separating speakers uses far less memory.
- Your own voice is no longer filed under another speaker's name.
- Pipit keeps the speaker names you gave when you re-analyze a meeting.
- Browser calls keep recording when you switch tabs.
- Call audio comes back within a few seconds after a silence, instead of about 20.
- Merged meetings stay in one folder with one transcript.
- The arrow on a speaker's chip steps through that speaker's lines in merged meetings.
- Meetings filter labels no longer get cut off in a narrow sidebar.

## 0.1.11

Pipit has a new look, shows a live transcript during calls, and can now trim and merge recordings.

### New
- Pipit's windows have a new Mac look, and a wide Meetings window shows the summary beside the transcript.
- Pipit can now show a live transcript during a call.
- Summaries are now one page: an overview, a topic timeline with your notes, and action items that jump to their moment.
- You can now trim the start or end of a meeting.
- You can now merge a meeting recorded in pieces into one.
- The player can show speaker lanes with a time ruler and each person's talk time.

### Fixes
- Slack huddles now start recording on their own.
- A Slack huddle keeps its name when you switch conversations.
- A Slack huddle is named after the person you talked to.
- Browser calls keep recording while you work in another tab.
- The browser extension reconnects after an update.
- A meeting that keeps failing is no longer retried at every launch.

## 0.1.10

The Firefox add-on no longer keeps disconnecting, and About Pipit has a new look.

### New
- About Pipit now shows the version and build, with links to the website, source code and privacy page.

### Fixes
- The Firefox add-on no longer disconnects and reconnects every few seconds.

## 0.1.9

Pipit can now play back meetings with the transcript following along, and you can choose which AI writes your summaries.

### New
- You can now play a meeting's recording while the transcript follows along.
- You can now choose which AI writes your summaries and notes, including local models through Ollama.
- Meetings in Safari, Chrome, Edge, Brave and Arc now get their name and length automatically.
- You can now report a problem from inside Pipit and see what it sends first.
