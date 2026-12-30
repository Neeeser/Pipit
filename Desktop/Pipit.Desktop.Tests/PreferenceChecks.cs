using Pipit.Archive;
using Pipit.Engine;
using Pipit.Speech;

internal sealed class PreferenceChecks : ILocalSpeech
{
    private bool? recognized;
    public bool IsInstalled => true;
    public long DownloadBytes => 0;
    public Task InstallAsync(IProgress<SpeechProgress>? progress = null, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    public Task<SpeechResult> TranscribeAsync(SpeechRequest request, IProgress<SpeechProgress>? progress = null,
        CancellationToken cancellationToken = default)
    {
        recognized = request.RecognizeVoices;
        return Task.FromResult(new SpeechResult([], 1, "test"));
    }

    public static async Task RejoinWithoutModels(string root)
    {
        var archive = new MeetingArchive(root);
        var first = archive.SetState(archive.Create("One"), "complete", 1);
        var second = archive.Create("Two", startedAt: first.StartedAt.AddMinutes(1));
        AudioChecks.Tone(second.MicrophonePath, 1, 0);
        second = archive.SetState(second, "audio_safe", 1);
        await AudioFiles.MixAsync(second.MicrophonePath, null, second.RecordingPath, default);
        string marker = Path.Combine(second.Directory, "raw", "desktop.rejoin");
        File.WriteAllText(marker, first.Id);
        var profile = new Profile(root);
        await using var processor = new MeetingProcessor(archive, new LocalSpeech(profile.Models), profile, () => new(), () => false);
        processor.Resume();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
        while (processor.Busy) await Task.Delay(10, timeout.Token);
        if (archive.Recordings(first).Count != 2 || File.Exists(marker))
            throw new Exception("A saved call stayed split after recovery without speech models.");
    }

    private static async Task BusyRecording(string dir)
    {
        var archive = new MeetingArchive(dir);
        var item = archive.SetState(archive.Create("Still in use"), "complete", 5);
        using var hold = archive.HoldRecording(item);
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        await using var processor = new MeetingProcessor(archive, new PreferenceChecks(), new Profile(dir), () => new(), () => false);
        processor.Update += result => { if (result.Finished) finished.TrySetResult(); };
        processor.Enqueue(item.Id);
        await finished.Task.WaitAsync(TimeSpan.FromSeconds(5));
        if (archive.Get(item.Id).State != "complete")
            throw new Exception("A rejected processing request marked another task’s recording as failed.");
    }

    public static async Task Run(string root)
    {
        var archive = new MeetingArchive(root);
        var prefsProfile = new Profile(Path.Join(root, "config"));
        prefsProfile.Save(new Preferences { StorageRoot = "relative", SetupComplete = true });
        try { prefsProfile.Load(); throw new Exception("A relative storage location silently changed the archive."); }
        catch (InvalidDataException) { }
        var cloud = new Preferences { AutoSummarize = true, SummaryProvider = SummaryProvider.OpenAI };
        if (new ProcessingPlan("old").Summarize(cloud))
            throw new Exception("Recovery would send earlier recordings to a new service.");
        var automatic = cloud with { AutoCloudTranscription = true };
        var scheduled = new ProcessingPlan("new", automatic);
        if (new ProcessingPlan("old").Upload(automatic) != null || scheduled.Upload(cloud) != null ||
            scheduled.Upload(automatic) != automatic.CloudModel || !scheduled.Summarize(automatic) ||
            scheduled.Summarize(automatic with { SummaryProvider = SummaryProvider.OpenRouter }) ||
            scheduled.Summarize(automatic with { AutoSummarize = false }) ||
            new ProcessingPlan("prior", new Preferences()).Upload(automatic) != null)
            throw new Exception("An automatic send ignored a change of consent.");
        await BusyRecording(Path.Combine(root, "active"));
        var item = archive.Create("Queued");
        AudioChecks.Tone(item.MicrophonePath, 1, 0);
        item = archive.SetState(item, "audio_safe", 1);
        var settings = new Preferences { RememberVoices = true };
        var stub = new PreferenceChecks();
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int calls = 0;
        bool IsRecording()
        {
            if (++calls == 2) settings = settings with { RememberVoices = false };
            return false;
        }
        await using var processor = new MeetingProcessor(archive, stub, new Profile(root), () => settings, IsRecording);
        processor.Update += update => { if (update.Finished) done.TrySetResult(); };
        processor.Enqueue(item.Id);
        await done.Task.WaitAsync(TimeSpan.FromSeconds(20));
        if (stub.recognized is not false) throw new Exception($"Voice setting at processing should be off, got {stub.recognized}.");
    }
}
