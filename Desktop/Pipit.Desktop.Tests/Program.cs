using Avalonia;
using Avalonia.Headless;
using Avalonia.Threading;
using Pipit.Archive;
using Pipit.Desktop;
using Pipit.Engine;
using Pipit.Speech;

internal static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        string path = Path.GetFullPath(".build/desktop-tests");
        string root = Directory.CreateDirectory(Path.Combine(path, Guid.NewGuid().ToString("N"))).FullName;
        try
        {
            if (args is ["--integration", var models, var fixture])
            {
                Integration(root, Path.GetFullPath(models), Path.GetFullPath(fixture)).GetAwaiter().GetResult();
                return 0;
            }
            if (args is ["--profile"])
            {
                if (!Path.IsPathFullyQualified(MeetingArchive.DefaultRoot) || !Path.IsPathFullyQualified(Profile.DefaultDirectory))
                    throw new Exception("Fresh profiles require absolute paths.");
                Console.WriteLine("Verified fresh profile paths.");
                return 0;
            }
            if (!args.Contains("--ui-only"))
            {
                BrowserChecks.Run();
                BridgeChecks.Run().GetAwaiter().GetResult();
                HostChecks.Run(Path.Join(root, "browser")).GetAwaiter().GetResult();
                SessionChecks.Run(Path.Join(root, "sessions")).GetAwaiter().GetResult();
                PipelineChecks.Assignment();
                PipelineChecks.Linking(Path.Join(root, "link"));
                PreferenceChecks.RejoinWithoutModels(Path.Join(root, "offline")).GetAwaiter().GetResult();
                PreferenceChecks.Run(Path.Join(root, "preferences")).GetAwaiter().GetResult();
                SpeakerChecks.Run(Path.Join(root, "speakers"));
                AudioChecks.Run(root).GetAwaiter().GetResult();
                PlaybackChecks.Run(root).GetAwaiter().GetResult();
                SummaryChecks.Run(Path.Join(root, "summaries")).GetAwaiter().GetResult();
                if (args.Contains("--engine-only")) return 0;
            }
            if (args.Contains("--native-ui")) App.BuildAvaloniaApp(args.Contains("--software-rendering")).SetupWithoutStarting();
            else AppBuilder.Configure<App>().UseSkia().WithInterFont().UseHeadless(
                new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false }).SetupWithoutStarting();

            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(90));
            bool passed = false;
            Dispatcher.UIThread.Post(async () =>
            {
                try
                {
                    var pictures = args.Contains("--screenshots") ? path : null;
                    await DesignChecks.Run(Path.Combine(root, "Design"), pictures);
                    if (!args.Contains("--design-only"))
                    {
                        await TrayChecks.Run(Path.Combine(root, "Tray"));
                        await SettingsChecks.Run(Path.Combine(root, "Settings"));
                        await WindowChecks.Run(Path.Combine(root, "UI"), pictures);
                    }
                    passed = true;
                }
                catch (Exception ex) { Console.Error.WriteLine(ex); }
                finally { timeout.Cancel(); }
            });
            Dispatcher.UIThread.MainLoop(timeout.Token);
            return passed ? 0 : 1;
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    private static async Task Integration(string root, string models, string fixture)
    {
        var archive = new MeetingArchive(Path.Combine(root, "Pipit"));
        var profile = new Profile(Path.Combine(root, "Profile"));
        var speech = new LocalSpeech(models, Path.Combine(root, "Voices"));
        var settings = new Preferences { SetupComplete = true };
        if (!speech.IsInstalled) throw new Exception("Install the test models first.");
        using var timeout = new CancellationTokenSource(TimeSpan.FromMinutes(4));
        await using var processor = new MeetingProcessor(archive, speech, profile, () => settings, () => false);
        var done = new TaskCompletionSource<ProcessingUpdate>(TaskCreationOptions.RunContinuationsAsynchronously);
        processor.Update += update => { if (update.Finished) done.TrySetResult(update); };
        var started = System.Diagnostics.Stopwatch.StartNew();
        var meeting = await processor.ImportAsync(fixture, timeout.Token);
        var result = await done.Task.WaitAsync(timeout.Token);
        var current = archive.Get(meeting.Id);
        var turns = archive.ReadTranscript(current);
        int count = turns.Sum(t => t.Words?.Count ?? 0);
        if (result.Problem || current.State != "complete" || count == 0 || !File.Exists(current.TranscriptPath) ||
            !File.Exists(current.RecordingPath) || !File.ReadAllBytes(fixture).SequenceEqual(
                File.ReadAllBytes(Path.Combine(meeting.Directory, "raw", "original", Path.GetFileName(fixture)))))
            throw new Exception($"Pipeline {current.State} with {count} timed words. {result.Message}");
        if (archive.List(turns[0].Text).Count != 1) throw new Exception("Transcript did not appear in search.");
        Console.WriteLine($"Import, mix, offline transcription, Markdown, search and original verified in {started.Elapsed.TotalSeconds:F2} s. {count} timed words.");
    }
}
