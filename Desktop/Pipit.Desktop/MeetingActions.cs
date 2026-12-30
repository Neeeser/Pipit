namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private void Refresh(Meeting? selected)
    {
        if (section != Section.Meetings || !LeaveDetail()) return;
        detail.Content = null;
        Reload(selected?.MergedInto ?? selected?.Id);
    }

    private void MeetingMenu(Control button, Meeting m)
    {
        var menu = new List<(string, Action)>
        {
            ("Copy text", () => Run(CopyText)),
            ("Show meeting folder", () => Do(() =>
            {
                string folder = archive.CheckedPath(m.Directory);
                if (!Directory.Exists(folder)) throw new DirectoryNotFoundException();
                OpenPath(folder);
            }, "archive"))
        };
        if (editable) menu.Add(("Rename…", () => Run(() => RenameMeeting(m), "archive")));
        if (CanOrganize(m))
        {
            if (lines.Count > 0)
                menu.Add(("Suggest a title…", () => Run(() => Generate(m, true), "summary")));
            if (parts.Exists(p => p.Meeting.IsDesktopRecording && File.Exists(archive.CheckedPath(p.Meeting.MicrophonePath))))
            {
                menu.Add(("Transcribe offline…", () => Run(() => TranscribeAgain(m), "archive")));
                menu.Add(("Transcribe with OpenAI…", () => Run(() => TranscribeAgain(m, true), "archive")));
            }
            if (!damagedTranscript && !generating && archive.CanTrim(m))
                menu.Add(("Trim recording…", () => Run(() => Trim(m), "archive")));
            if (!m.IsArchived && m.IsDesktopRecording && m.State == "complete")
                menu.Add(("Join with another meeting…", () => Run(() => Join(m), "archive")));
            if (parts.Count > 1)
                menu.Add(("Separate a recording…", () => Run(Separate, "archive")));
            menu.Add(("Move to folder…", () => Run(() => MoveMeeting(m), "archive")));
            menu.Add((m.IsArchived ? "Unarchive" : "Archive", () => Do(() =>
            {
                if (SavePendingNotes()) Refresh(archive.SetArchived(m, !m.IsArchived));
            }, "archive")));
            if (m.IsDesktopRecording) menu.Add(("Move to Trash…", () => Run(async () =>
            {
                if (!await Confirm("Move meeting to Trash?", "You can restore this meeting in Settings under Storage.", "Move to Trash", true)
                    || !SavePendingNotes()) return;
                StopPlayer();
                archive.Trash(m);
                Refresh(null);
                Notice("Meeting moved to Trash.");
            }, "archive")));
        }
        Menu(button, [.. menu]);
    }

    private async Task RenameMeeting(Meeting m)
    {
        string? title = await Prompt("Rename meeting", "Meeting title", m.Title, "Rename");
        if (title != null && title != m.Title) ApplyTitle(m, title);
    }

    private void ApplyTitle(Meeting meeting, string title)
    {
        if (!SavePendingNotes()) return;
        StopPlayer();
        var changed = archive.Rename(meeting, title);
        if (visible?.Id == meeting.Id) Refresh(changed);
        else if (section == Section.Meetings) Reload(chosen);
    }

    private async Task MoveMeeting(Meeting meeting)
    {
        var folders = archive.Folders().ToList();
        var choice = Choice("Folder", ["No folder", .. folders], meeting.Folder == null ? 0 : folders.IndexOf(meeting.Folder) + 1);
        if (!await Dialog("Move meeting", choice, "Move") || !SavePendingNotes()) return;
        StopPlayer();
        var updated = archive.Move(meeting, choice.SelectedIndex <= 0 ? null : folders[choice.SelectedIndex - 1]);
        personFilter = sourceFilter = null;
        filter = updated.Folder;
        chosen = updated.Id;
        OpenLibrary();
    }

    private async Task Join(Meeting meeting)
    {
        var owner = archive;
        var choices = await Task.Run(() => owner.List().Where(m => owner.CanEdit(m) && m.Id != meeting.Id &&
            m.State == "complete" && (m.StartedAt > meeting.StartedAt ? m : meeting).Parts is not { Count: > 0 }).ToList());
        if (quitting || owner != archive || visible?.Id != meeting.Id) return;
        if (choices.Count == 0)
        {
            Notice("Choose two finished meetings. Separate any recordings in the later meeting first.");
            return;
        }
        var selection = Choice("Meeting", choices.Select(m => $"{m.StartedAt.LocalDateTime:g}   {m.Title}"), 0);
        if (!await Dialog("Join meetings", Stack(12, selection, Hint("The earlier meeting keeps its title. You can separate the recordings later.")),
            "Join") || !SavePendingNotes()) return;
        StopPlayer();
        var updated = archive.Merge(meeting, choices[selection.SelectedIndex]);
        chosen = updated.Id;
        personFilter = filter = sourceFilter = null;
        OpenLibrary();
    }

    private async Task Separate()
    {
        var choices = parts.Skip(1).ToList();
        var selection = Choice("Recording", choices.Select(p => $"{Timecode(p.Start)}   {p.Meeting.Title}"), 0);
        if (!await Dialog("Separate recording", Stack(12, selection, Hint("This recording will appear as its own meeting.")),
            "Separate") || !SavePendingNotes()) return;
        StopPlayer();
        var updated = archive.Separate(choices[selection.SelectedIndex].Meeting);
        chosen = updated.Id;
        personFilter = filter = sourceFilter = null;
        OpenLibrary();
    }

    private async Task TranscribeAgain(Meeting m, bool upload = false)
    {
        if (upload && profile.Key(OpenAITranscriber.Endpoint).Length == 0)
        {
            ShowSettings("Cloud transcription");
            Notice("Enter an OpenAI transcription key, then choose the recording again.");
            return;
        }
        if (!upload && !speech.IsInstalled) { ShowSettings("Transcription"); return; }
        if (parts.Count > 1)
        {
            var recordings = parts.ToArray();
            var selection = Choice("Recording", recordings.Select(p => $"{Timecode(p.Start)}   {p.Meeting.Title}"), 0);
            if (!await Dialog("Choose a recording", selection, "Continue")) return;
            m = recordings[selection.SelectedIndex].Meeting;
        }
        if (!m.IsDesktopRecording || !File.Exists(archive.CheckedPath(m.MicrophonePath)))
        {
            Notice("Pipit needs the original audio. Check the meeting folder or import the recording again.", true);
            return;
        }
        if (upload)
        {
            var model = prefs.CloudModel;
            if (await Confirm("Send this recording to OpenAI?",
                $"Pipit will send the audio from “{m.Title}” to OpenAI and replace the transcript. Get everyone’s permission first. OpenAI charges for transcription.", "Send recording"))
                Notice(processor.ConfirmUpload(m.Id, model) ? "Queued for OpenAI transcription." : "This recording is already processing.");
            return;
        }
        if (m.State == "complete" && !await Confirm("Replace the transcript?",
            "Pipit will transcribe this recording again. Speaker corrections may need updating. Your notes and summary stay as they are.",
            "Transcribe")) return;
        processor.Enqueue(m.Id);
        Notice("Queued for transcription.");
    }

    private async Task Correct(Line line, bool all)
    {
        var input = Field("Speaker name", line.Turn.Speaker);
        var body = Stack(12, input);
        var known = line.Part.Meeting.Participants.Concat(lines.Select(l => l.Turn.Speaker)).Distinct().Order().ToList();
        if (known.Count > 1)
        {
            var choices = Choice("Participants", ["Choose a participant", .. known], 0);
            choices.SelectionChanged += (_, _) => { if (choices.SelectedIndex > 0) input.Text = known[choices.SelectedIndex - 1]; };
            body.Children.Add(choices);
        }
        var remember = Check("Save this voice for future meetings", false);
        if (all && prefs.RememberVoices && speech.IsInstalled && Speakers.CanEnroll(line.Turn)) body.Children.Add(remember);
        if (!await Dialog(all ? "Name speaker in this recording" : "Change speaker for this line", body, "Save")) return;
        string name = input.Text?.Trim() ?? "";
        if (name.Length == 0) return;
        if (line.Turn.Speaker != name)
        {
            if (all) archive.RenameSpeaker(line.Part.Meeting, line.Turn.Speaker, name);
            else archive.RenameTurn(line.Part.Meeting, line.Turn, name);
            Refresh(visible);
        }
        if (remember.IsChecked == true) await SaveVoice(line with { Turn = line.Turn with { Speaker = name } });
    }

    private async Task SaveVoice(Line line)
    {
        if (!prefs.RememberVoices || busy || !speech.IsInstalled || !Speakers.CanEnroll(line.Turn)) return;
        string name = line.Turn.Speaker;
        if (!Speakers.CanSave(name))
        {
            Notice("Give this speaker a name before you save their voice.");
            return;
        }
        bool replace = speech.KnownVoices.Contains(name, StringComparer.OrdinalIgnoreCase);
        string purpose = replace ? "Replace saved voice?" : "Save this voice?";
        if (!await Confirm(purpose, $"Pipit can use speech from this recording to recognize {name} in future meetings. Get their permission first. You can forget the saved voice in People.",
            replace ? "Replace" : "Save voice")) return;
        var m = line.Part.Meeting;
        var path = archive.CheckedPath(line.Turn.Track == "mic" ? m.MicrophonePath : m.SystemPath);
        if (line.Turn.Track == "mic" && prefs.RemoveEcho && File.Exists(path))
        {
            string cleaned = archive.CheckedPath(Path.Combine(m.AudioDirectory, "mic.cleaned.wav"));
            if (File.Exists(cleaned) && AudioFiles.Duration(cleaned) == AudioFiles.Duration(path)) path = cleaned;
        }
        var intervals = Speakers.Examples(archive.ReadTranscript(m), line.Turn).ToArray();
        if (!File.Exists(path) || intervals.Sum(s => s.EndSeconds - s.StartSeconds) < 3)
        {
            Notice("Choose a recording with at least three seconds of clear speech from this person.", true);
            return;
        }
        busy = true;
        try
        {
            using var hold = archive.HoldRecording(m);
            await speech.EnrollAsync(name, path, intervals, closing.Token);
            Notice("Voice saved.");
        }
        catch (InvalidOperationException)
        {
            Notice("Pipit couldn’t save the voice. Choose a recording with three seconds of clear speech from this person.", true);
        }
        finally { busy = false; }
    }
}
