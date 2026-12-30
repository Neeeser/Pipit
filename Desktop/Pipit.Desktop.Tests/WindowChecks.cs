using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Media.Imaging;
using Avalonia.VisualTree;
using Pipit.Archive;
using Pipit.Desktop;
using Pipit.Engine;

internal static class WindowChecks
{
    private static async Task Until(Func<bool> ready, string check)
    {
        for (int i = 0; i < 120; i++)
        {
            if (ready()) return;
            await Task.Delay(25);
        }
        throw new Exception($"Could not find {check}.");
    }

    private static bool TestPlayback() => Environment.GetEnvironmentVariable("PIPIT_TEST_PLAYBACK") == "1";

    public static async Task Run(string dir, string? screenshots)
    {
        var profile = new Profile(dir);
        var archive = new MeetingArchive(Path.Combine(dir, "Archive"));
        var devices = new SyntheticDevices();
        var window = new MainWindow(profile, isolated: true, devices);
        IEnumerable<T> Children<T>() where T : Control => window.GetVisualDescendants().OfType<T>().Where(c => c.IsEffectivelyVisible);
        T? Named<T>(string name) where T : Control => Children<T>().FirstOrDefault(c => AutomationProperties.GetName(c) == name);
        bool Text(string text) => Children<TextBlock>().Any(t => t.Text == text);
        async Task Click(string label)
        {
            await Until(() => Named<Button>(label)?.IsEffectivelyEnabled == true, label);
            Named<Button>(label)!.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(115);
        }
        async Task Submit(string label, string? value = null)
        {
            await Until(() => window.OwnedWindows.Any(w => w.IsVisible), "dialog");
            var modal = window.OwnedWindows.Single(w => w.IsVisible);
            if (value != null) modal.GetVisualDescendants().OfType<TextBox>().First().Text = value;
            var accept = modal.GetVisualDescendants().OfType<Button>().Single(b => AutomationProperties.GetName(b) == label);
            accept.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(120);
        }
        async Task Capture(string key)
        {
            if (screenshots == null) return;
            await Task.Delay(140);
            using var image = new RenderTargetBitmap(new PixelSize((int)window.Bounds.Width, (int)window.Bounds.Height));
            image.Render(window);
            image.Save(Path.Combine(screenshots, $"{key}.png"));
        }

        window.Show();
        await Until(() => Text("Welcome to Pipit"), "welcome");
        await Capture("welcome");
        await Click("Continue");
        await Capture("permissions");
        var heading = Children<TextBlock>().Single(t => t.Text == "Choose when to record");
        if (heading.TranslatePoint(default, window)?.Y < 16)
            throw new Exception("The second setup heading touches the top of the window.");
        var owner = Named<TextBox>("Your speaker label")!;
        owner.Text = "Local speaker";
        await Click("Back");
        await Click("Continue");
        if (Named<TextBox>("Your speaker label")?.Text != owner.Text) throw new Exception("Setup lost the name on Back.");
        await Click("Open Pipit");
        await Until(() => Text("Your first meeting"), "empty library");
        if (profile.Load() is not { Automatic: false, BrowserDetection: false, StartAtLogin: false, SetupComplete: true })
            throw new Exception("Setup enabled capture or registration.");
        await Capture("empty");

        var old = archive.Create("Community garden", startedAt: DateTimeOffset.Now.AddDays(-1));
        archive.SetState(old, "complete", 140);
        var meeting = archive.Create("Winter planting schedule", "google_meet", participants: ["Host", "Guest"]);
        AudioChecks.Tone(meeting.MicrophonePath, 90, 0);
        await AudioFiles.MixAsync(meeting.MicrophonePath, null, meeting.RecordingPath, default);
        meeting = archive.SetState(meeting, "audio_safe", 90);
        archive.SaveTranscript(meeting, [
            new(0, 7, "Host", "Which seedlings need to go into the greenhouse this week?", "mic", "local",
                [new(0, 1, "Which"), new(1, 2, "seedlings"), new(2, 3, "need")]),
            new(9, 16, "Guest", "The first tray of herbs is ready. We can leave the rest in the shed until the weekend."),
            new(17, 21, "Host", "Let’s start with the basil and thyme.", "mic", "local"),
            new(24, 31, "Guest", "I can make labels for each tray. Are the new pots here yet?"),
            new(33, 37, "Host", "They arrived yesterday, along with a few bags of compost.", "mic", "local")
        ]);
        meeting = archive.SetState(meeting, "complete", 90);
        await Click("Meetings");
        await Until(() => Text("Let’s start with the basil and thyme."), "transcript");
        await Capture("meeting");
        await PlaybackChecks.Lanes(window);
        if (TestPlayback())
        {
            var list = Children<ListBox>().Single(c => c.Classes.Contains("transcript"));
            list.SelectedIndex = 1;
            await Task.Delay(200);
            if (Named<Button>("Pause playback") != null) throw new Exception("Selecting a line started playback.");
            await Click("Play");
            await Until(() => Named<Button>("Pause playback") != null, "playing");
            await Click("Forward 15 seconds");
            await Click("Pause playback");
            if (Named<Slider>("Recording position")?.Value < 15) throw new Exception("Seek did not advance.");
        }
        await Click("Find in transcript");
        var find = Named<TextBox>("Find in transcript")!;
        find.Text = "thyme";
        await Until(() => !Text("I can make labels for each tray. Are the new pots here yet?"), "transcript filter");
        await Click("Close find");
        await Click("Notes");
        var input = Named<TextBox>("Write notes for this meeting")!;
        input.Text = "Order a new watering can.";
        await Click("Summary");
        if (archive.ReadNotes(meeting) != input.Text) throw new Exception("Notes lost when switching tabs.");
        var summary = Named<TextBox>("Add a summary")!;
        summary.Text = "The herbs are ready to move.";
        await Click("Transcript");
        if (archive.ReadSummary(meeting) != summary.Text) throw new Exception("Summary lost on navigation.");
        var search = Named<TextBox>("Search meetings")!;
        search.Text = "community";
        await Until(() => Text("No speech detected"), "search match");
        search.Text = "nonexistent";
        await Until(() => Text("No results"), "no matches");
        await Click("All meetings");
        await Click("People");
        await Until(() => Text("1 meeting"), "speaker list");
        await Capture("people");
        await Click("Settings");
        foreach (var section in new[] { "Recording", "Transcription", "Cloud transcription", "Summaries", "Storage", "Diagnostics", "About", "Appearance" })
        {
            await Click(section);
            await Capture(section.ToLowerInvariant());
        }
        Named<ComboBox>("Theme")!.SelectedIndex = 2;
        await Click("Save changes");
        if (profile.Load().Appearance != Appearance.Dark) throw new Exception("Theme did not persist.");
        await Click("Meetings");
        await Until(() => Text("Let’s start with the basil and thyme."), "dark transcript");
        window.Width = window.MinWidth;
        window.Height = window.MinHeight;
        await Capture("dark");
        await window.ExitAsync();
        window = new MainWindow(profile, isolated: true, devices);
        window.Show();
        await Until(() => Text("Let’s start with the basil and thyme."), "restart");
        await Click("Notes");
        if (Named<TextBox>("Write notes for this meeting")?.Text != input.Text) throw new Exception("Notes changed after restart.");
        await Click("Transcript");
        await Click("Rename meeting");
        await Submit("Rename", "Spring planting");
        await Until(() => Text("Spring planting"), "renamed meeting");
        await Click("Guest");
        await Submit("Save", "Visitor");
        await Until(() => Text("Visitor"), "renamed speaker");
        await Click("Record");
        await Submit("Start recording", "Practice call");
        devices.Advance(1100);
        await Until(() => Text("Recording in progress"), "recording");
        await Capture("recording-now");
        await Click("Pause");
        if (devices.Active != 0) throw new Exception("Pause kept the device open.");
        devices.Advance(1000);
        await Until(() => Text("Paused"), "paused");
        await Click("Resume");
        devices.Advance(1000);
        await Click("Add bookmark");
        await Click("Stop");
        await Until(() => Text("Recording saved") && Named<Button>("Play") != null, "player after save without models");
        var manual = archive.List("Practice call").Single();
        if (devices.Active != 0 || Math.Abs(manual.DurationSeconds - 2.1) > .05 ||
            Named<Button>("Bookmarks and recordings") == null) throw new Exception("Missing bookmark or recording.");
        await window.ExitAsync();
        if (File.Exists(Path.Combine(dir, "events.json"))) throw new Exception(Diagnostics.Report(profile, false));
        Console.WriteLine("Verified onboarding, library, transcript, search, notes, summary, people, settings, dark mode and restart.");
    }
}
