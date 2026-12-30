using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Media.Imaging;
using Avalonia.VisualTree;
using Pipit.Archive;
using Pipit.Desktop;
using Pipit.Engine;

internal static class DesignChecks
{
    // Same synthetic call, speaker order and meeting list as MeetingsWindowRenderTests on macOS.
    private static async Task Seed(MeetingArchive archive)
    {
        var start = new DateTimeOffset(2026, 8, 18, 11, 20, 0, TimeZoneInfo.Local.GetUtcOffset(new DateTime(2026, 8, 18)));
        foreach (var (name, source, offset) in new[]
        {
            ("Design review", "google_meet", -3600), ("Hiring sync", "zoom", -86400),
            ("Roadmap planning", "google_meet", -90000), ("Customer call", "slack_huddle", -200000)
        })
            archive.SetState(archive.Create(name, source, start.AddSeconds(offset)), "complete", 600);
        var meeting = archive.Create("Beta check-in", "slack_huddle", start);
        AudioChecks.Tone(meeting.MicrophonePath, 100, 0);
        await AudioFiles.MixAsync(meeting.MicrophonePath, null, meeting.RecordingPath, default);
        meeting = archive.SetState(meeting, "audio_safe", 100);
        meeting = archive.SaveTranscript(meeting, [
            new(0, 10, "Me", "Hey", "mic", "local"),
            new(12, 22, "Priya Shah", "Hi, can you hear me all right? I just switched headsets."),
            new(24, 34, "Me", "Loud and clear. Shall we start with the sync bug?", "mic", "local"),
            new(36, 46, "Marcus Lee", "Sure. The short version is that edits made offline on two devices get lost when both of them reconnect, because the merge step replaces the whole record instead of merging fields."),
            new(48, 58, "Priya Shah", "Do we have a fix in review yet, or is that still being written?"),
            new(60, 70, "Marcus Lee", "It is in review now. I expect to ship it on Wednesday if the tests on the web app pass."),
            new(72, 82, "Speaker 3", "Then the waitlist invites can go out Thursday as planned."),
            new(84, 94, "Me", "Good. Let's send the first five hundred and watch support email.", "mic", "local")
        ]);
        archive.SetState(meeting, "complete", 100);
        archive.SaveSummary(meeting, "The fix for lost offline edits is in review. If the tests pass, it can ship on Wednesday.\n\nNext steps\n\n• Check the web app tests on Wednesday.\n• Send the first 500 invitations on Thursday.");
    }

    private static async Task CheckTrim(Window window, MeetingArchive archive, string? screenshots, Func<string, Task> click)
    {
        var meeting = archive.List().First();
        var summary = archive.ReadSummary(meeting);
        long size = new FileInfo(meeting.RecordingPath).Length;
        await click("Trim recording");
        var dialog = window.OwnedWindows.Single(w => w.IsVisible);
        T ControlNamed<T>(Window owner, string name) where T : Control => owner.GetVisualDescendants().OfType<T>()
            .Single(control => AutomationProperties.GetName(control) == name);
        var start = ControlNamed<Slider>(dialog, "Start");
        var end = ControlNamed<Slider>(dialog, "End");
        var preview = ControlNamed<Button>(dialog, "Preview range");
        var accept = ControlNamed<Button>(dialog, "Continue");
        if (start.Value != 12 || end.Value != 100)
            throw new Exception("Trim did not start at the current position.");
        end.Value = 7;
        if (preview.IsEnabled || accept.IsEnabled) throw new Exception("A reversed range was accepted.");
        end.Value = 48;
        ControlNamed<TextBox>(dialog, "Start in seconds").Text = "18";
        if (!preview.IsEnabled || !accept.IsEnabled || start.Value != 18)
            throw new Exception("Editing the range did not update the preview.");
        await Task.Delay(120);
        if (screenshots != null)
        {
            using var image = new RenderTargetBitmap(new PixelSize((int)dialog.Bounds.Width, (int)dialog.Bounds.Height));
            image.Render(dialog);
            image.Save(Path.Combine(screenshots, "trim.png"));
        }
        if (Environment.GetEnvironmentVariable("PIPIT_TEST_PLAYBACK") == "1")
        {
            preview.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(180);
            ControlNamed<Button>(dialog, "Stop preview").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        }
        accept.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(140);
        var confirm = window.OwnedWindows.Single(w => w.IsVisible);
        if (ControlNamed<Button>(confirm, "Trim").IsDefault) throw new Exception("Enter can discard audio by accident.");
        ControlNamed<Button>(confirm, "Cancel").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(100);
        if (archive.Get(meeting.Id).DurationSeconds != 100 || archive.ReadSummary(meeting) != summary ||
            new FileInfo(meeting.RecordingPath).Length != size)
            throw new Exception("Cancelling a trim changed a recording.");
    }

    private sealed class DelayedResponse : HttpMessageHandler
    {
        public readonly TaskCompletionSource Sent = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Finish = new(TaskCreationOptions.RunContinuationsAsynchronously);

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Sent.TrySetResult();
            await Finish.Task.WaitAsync(ct);
            return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
            {
                Content = new StringContent("""{"choices":[{"finish_reason":"stop","message":{"content":"A suggestion."}}]}""")
            };
        }
    }

    public static async Task Run(string dir, string? screenshots)
    {
        var profile = new Profile(dir);
        var delayed = new DelayedResponse();
        using var client = new HttpClient(delayed);
        profile.Save(new Preferences
        {
            SetupComplete = true, Appearance = Appearance.Light,
            SummaryModel = "test", SummaryProvider = SummaryProvider.Compatible,
            CompatibleEndpoint = "https://example.invalid/v1/chat/completions"
        });
        var archive = new MeetingArchive(Path.Join(dir, "Archive"));
        await Seed(archive);
        var window = new MainWindow(profile, isolated: true, summaries: new Summaries(profile, client)) { Width = 1024, Height = 702 };
        IEnumerable<T> All<T>() where T : Control => window.GetVisualDescendants().OfType<T>().Where(c => c.IsEffectivelyVisible);
        T? Named<T>(string name) where T : Control => All<T>().FirstOrDefault(c => AutomationProperties.GetName(c) == name);
        async Task Click(string label)
        {
            var button = Named<Button>(label) ?? throw new Exception($"Missing control: {label}.");
            if (!button.IsEffectivelyEnabled) throw new Exception($"Disabled control: {label}.");
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(105);
        }
        async Task Picture(string name)
        {
            await Task.Delay(100);
            if (screenshots == null) return;
            using var image = new RenderTargetBitmap(new PixelSize((int)window.Bounds.Width, (int)window.Bounds.Height));
            image.Render(window);
            image.Save(Path.Combine(screenshots, $"{name}.png"));
        }
        void Position(double seconds)
        {
            if (Named<Slider>("Recording position")?.Value != seconds || Named<Button>("Pause playback") != null)
                throw new Exception($"Speaker jump must seek to {seconds} seconds without starting audio.");
        }
        try
        {
            window.Show();
            for (int i = 0; i < 100 && Named<Button>("Play") == null; ++i) await Task.Delay(30);
            if (Named<Button>("Play") == null) throw new Exception("No player for a completed recording.");
            await Click("Next turn by Priya Shah");
            Position(12);
            await Picture("meetings-light");
            await CheckTrim(window, archive, screenshots, Click);
            Position(12);
            await Click("Next turn by Me");
            Position(24);
            await Click("Next turn by Priya Shah");
            Position(48);
            await Click("Next turn by Priya Shah");
            Position(12);
            await Click("Speaker timelines");
            await Picture("speaker-timelines");
            await Click("Speaker timelines");
            await Click("Playback speed");
            if (!All<TextBlock>().Any(t => t.Text == "1.25×")) throw new Exception("Playback speed did not update.");
            await Click("Forward 15 seconds");
            Position(27);
            await Click("Back 15 seconds");
            Position(12);
            await Click("Summary");
            await Picture("meeting-summary");
            await Click("Generate summary");
            window.OwnedWindows.Single(w => w.IsVisible).Close(true);
            await delayed.Sent.Task.WaitAsync(TimeSpan.FromSeconds(5));
            await Click("Trim recording");
            if (window.OwnedWindows.Any(w => w.IsVisible)) throw new Exception("Trim opened during a pending summary.");
            var typed = "My edited summary.";
            Named<TextBox>("Add a summary")!.Text = typed;
            delayed.Finish.SetResult();
            for (int i = 0; i < 60 && !window.OwnedWindows.Any(w => w.IsVisible) &&
                !All<TextBlock>().Any(t => t.Text?.Contains("summary changed") == true); ++i) await Task.Delay(25);
            if (window.OwnedWindows.Any(w => w.IsVisible) || Named<TextBox>("Add a summary")?.Text != typed ||
                archive.ReadSummary(archive.List().First()) != typed)
                throw new Exception("A late suggestion was offered over a newer edit.");
            await Click("Dismiss");
            await Click("Next turn by Marcus Lee");
            Position(36);
            if (Named<Button>("Speaker options") == null) throw new Exception("Missing transcript after speaker jump.");
            await Click("Hide meetings");
            if (Named<TextBox>("Search meetings") != null) throw new Exception("Sidebar did not close.");
            await Click("Show meetings");
            await Click("Folders");
            await Click("Meetings");
            await Task.Delay(180);
            window.Width = 900;
            window.Height = 640;
            await Picture("meetings-compact");
            if (Application.Current is { } app) app.RequestedThemeVariant = Avalonia.Styling.ThemeVariant.Dark;
            await Picture("meetings-dark");
            var start = new DateTimeOffset(2026, 9, 2, 10, 0, 0, TimeSpan.Zero);
            var first = archive.Create("Overlapping turns", startedAt: start, participants: ["Silent guest"]);
            AudioChecks.Tone(first.MicrophonePath, 12, 0);
            await AudioFiles.MixAsync(first.MicrophonePath, null, first.RecordingPath, default);
            first = archive.SaveTranscript(archive.SetState(first, "audio_safe", 12), [
                new(0, 10, "Speaker 1", "A longer sentence."),
                new(3, 4, "Speaker 2", "Right."),
                new(7, 8, "Organizer", "Thanks.")
            ]);
            first = archive.SetState(first, "complete", 12);
            var second = archive.Create("Continuation", startedAt: start.AddMinutes(2));
            second = archive.SaveTranscript(archive.SetState(second, "audio_safe", 7), [
                new(1, 5, "Speaker 1", "A different person."),
                new(5, 6, "Facilitator", "Go ahead.")
            ]);
            second = archive.SetState(second, "complete", 7);
            archive.Merge(first, second);
            await Click("Meetings");
            Named<TextBox>("Search meetings")!.Text = "overlapping";
            for (int i = 0; i < 80 && !All<TextBlock>().Any(t => t.Text == "A longer sentence."); ++i) await Task.Delay(35);
            var recording = Named<Slider>("Recording position") ?? throw new Exception("Missing recording with one playable part.");
            recording.Value = 5;
            await Task.Delay(70);
            if (All<ListBox>().Single(c => c.Classes.Contains("transcript")).SelectedIndex != 0)
                throw new Exception("An interruption hid the speaker who kept talking.");
            if (Named<Button>("Next turn by Speaker 1, part 2") == null)
                throw new Exception("Anonymous voices from two recordings appeared as one person.");
            var more = Named<Button>("More participants") ?? throw new Exception("Missing participant list.");
            var items = more.ContextMenu?.Items.OfType<MenuItem>().ToArray() ?? [];
            if (!items.Any(item => item.IsEnabled && item.Header as string == "Facilitator") ||
                !items.Any(item => !item.IsEnabled && item.Header as string == "Silent guest"))
                throw new Exception("The participant list should include people who did not speak.");
            if (File.Exists(Path.Combine(dir, "events.json"))) throw new Exception(Diagnostics.Report(profile, false));
            var broken = archive.Create("Damaged transcript", startedAt: start.AddDays(1));
            AudioChecks.Tone(broken.MicrophonePath, 1, 0);
            await AudioFiles.MixAsync(broken.MicrophonePath, null, broken.RecordingPath, default);
            archive.SaveTranscript(broken, [new(0, 1, "Guest", "Test")]);
            archive.SetState(broken, "complete", 1);
            File.WriteAllText(Path.Join(broken.Directory, "raw", "transcript.json"), "{");
            Named<TextBox>("Search meetings")!.Text = "Damaged transcript";
            for (int i = 0; i < 80 && !All<TextBlock>().Any(t => t.Text == "Damaged transcript"); ++i) await Task.Delay(35);
            await Task.Delay(160);
            if (Named<Button>("Play") == null || Named<Button>("Notes") == null)
                throw new Exception("Damage to a transcript hid the recording and notes.");
            await Click("Notes");
            var badMap = archive.Create("Incomplete speaker list", startedAt: start.AddDays(2));
            AudioChecks.Tone(badMap.MicrophonePath, 1, 0);
            await AudioFiles.MixAsync(badMap.MicrophonePath, null, badMap.RecordingPath, default);
            archive.SaveTranscript(badMap, [new(0, 1, "Host", "Test", "mic", "local")]);
            archive.SetState(badMap, "complete", 1);
            File.WriteAllText(Path.Join(badMap.Directory, "raw", "speakers.map.json"), """{"entries":{"local":true}}""");
            Named<TextBox>("Search meetings")!.Text = "Incomplete speaker list";
            for (int i = 0; i < 60 && !All<TextBlock>().Any(t => t.Text == "Incomplete speaker list"); ++i) await Task.Delay(30);
            await Task.Delay(150);
            if (Named<Button>("Play") == null || Named<Button>("Notes") == null ||
                !All<TextBlock>().Any(t => t.Text == "Transcript unavailable"))
                throw new Exception("A malformed speaker name hid the recording and notes.");
            Console.WriteLine("Verified speaker jumps, sidebar, timeline, speed and 15-second skips with the Mac sample meeting.");
        }
        finally
        {
            foreach (var dialog in window.OwnedWindows.ToList()) dialog.Close(false);
            await window.ExitAsync();
        }
    }
}
