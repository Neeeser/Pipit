using System.Collections.Concurrent;
using System.Text.Json;
using System.Threading.Channels;
using Pipit.Archive;
using Pipit.Capture;
using Pipit.CloudSpeech;
using Pipit.Speech;

namespace Pipit.Engine;

public sealed record ProcessingUpdate(string Id, string Message, double? Progress = null, bool Finished = false, bool Problem = false);
public sealed record SpeakerObservation(double Seconds, string? Speaker);

public sealed class MeetingProcessor(MeetingArchive archive, ILocalSpeech speech, Profile profile,
    Func<Preferences> preferences, Func<bool> capturing) : IAsyncDisposable
{
    private readonly Channel<ProcessingPlan> queue = Channel.CreateUnbounded<ProcessingPlan>(new() { SingleReader = true });
    private readonly ConcurrentDictionary<string, byte> pending = new();
    private readonly CancellationTokenSource stopping = new();
    private readonly Lock sync = new();
    private Task? worker;
    public bool Busy => !pending.IsEmpty;
    public event Action<ProcessingUpdate>? Update;

    public void Enqueue(string id) => Schedule(new ProcessingPlan(id));
    public void NewRecording(string id, Preferences initial) => Schedule(new ProcessingPlan(id, initial));
    public bool ConfirmUpload(string id, OpenAISpeechModel model) => Schedule(new ProcessingPlan(id, Confirmed: model));

    private bool Schedule(ProcessingPlan plan)
    {
        lock (sync)
        {
            if (stopping.IsCancellationRequested || !pending.TryAdd(plan.Id, 0)) return false;
            worker ??= Task.Run(Drain);
            return queue.Writer.TryWrite(plan);
        }
    }

    public async Task<Meeting> ImportAsync(string source, CancellationToken ct)
    {
        if (!File.Exists(source)) throw new FileNotFoundException();
        var file = new FileInfo(source);
        if (file.Length == 0) throw new InvalidDataException("The audio file is empty.");
        var (meeting, hold) = archive.BeginRecording(Path.GetFileNameWithoutExtension(file.Name), "imported", file.LastWriteTime,
            originalFilename: file.Name);
        try
        {
            var dir = archive.CheckedPath(Path.Combine(meeting.Directory, "raw", "original"));
            Directory.CreateDirectory(dir);
            string copy = archive.CheckedPath(Path.Combine(dir, file.Name));
            string temporary = Path.Combine(dir, $".{Guid.NewGuid():N}.partial");
            try
            {
                await using (var input = file.OpenRead())
                await using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    await input.CopyToAsync(output, ct);
                    output.Flush(true);
                }
                File.Move(temporary, copy);
            }
            finally { File.Delete(temporary); }
            await AudioFiles.ImportAsync(copy, archive.CheckedPath(meeting.MicrophonePath), ct);
            meeting = archive.SetState(meeting, "audio_safe", AudioFiles.Duration(meeting.MicrophonePath));
            hold.Dispose();
            Enqueue(meeting.Id);
            return meeting;
        }
        catch
        {
            archive.SetState(meeting, "failed", error: "Import stopped. Check the original file and try again.");
            throw;
        }
        finally { hold.Dispose(); }
    }

    public void Resume()
    {
        foreach (var meeting in archive.Interrupted())
            if (meeting.State != "audio_safe" || speech.IsInstalled || !File.Exists(meeting.RecordingPath) ||
                File.Exists(Path.Combine(meeting.Directory, "raw", Rejoin))) Enqueue(meeting.Id);
    }

    private async Task Drain()
    {
        var ct = stopping.Token;
        try
        {
            await foreach (var plan in queue.Reader.ReadAllAsync(ct))
            {
                var id = plan.Id;
                ProcessingUpdate outcome;
                try
                {
                    while (capturing()) await Task.Delay(250, ct);
                    outcome = await ProcessAsync(archive.Get(id), plan, ct);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
                catch (Exception ex)
                {
                    var message = ex switch
                    {
                        OpenAISpeechException failure => failure.Message,
                        FileNotFoundException => "The source audio is missing. Restore it to the meeting folder and try again.",
                        UnauthorizedAccessException => "Check that Pipit can write to this meeting’s folder, then retry.",
                        InvalidDataException => "Pipit couldn’t read the audio or speech models. Check the files and retry.",
                        DllNotFoundException => "Install the Microsoft Visual C++ x64 runtime and retry.",
                        _ => "Pipit couldn’t finish processing this meeting. Check the audio and retry."
                    };
                    try { archive.SetState(archive.Get(id), "failed", error: message); }
                    catch (Exception failure) { Diagnostics.Record(profile, "save_failure", failure); }
                    Diagnostics.Record(profile, "process", ex);
                    outcome = new(id, message, Finished: true, Problem: true);
                }
                finally { pending.TryRemove(id, out _); }
                Update?.Invoke(outcome);
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
    }

    private async Task<ProcessingUpdate> ProcessAsync(Meeting meeting, ProcessingPlan plan, CancellationToken ct)
    {
        string id = meeting.Id;
        IDisposable lease;
        try { lease = archive.HoldRecording(meeting); }
        catch (InvalidOperationException)
        {
            return new(id, "This recording is in use. Wait for it to finish, then try again.", Finished: true, Problem: true);
        }
        using var hold = lease;
        archive.CheckedPath(meeting.MicrophonePath);
        archive.CheckedPath(meeting.SystemPath);
        archive.CheckedPath(meeting.RecordingPath);
        if (meeting.State is "recording" or "finalizing")
        {
            Update?.Invoke(new(id, "Recovering recording…"));
            if (meeting.Source == "imported" && !File.Exists(meeting.MicrophonePath))
            {
                string dir = archive.CheckedPath(Path.Combine(meeting.Directory, "raw", "original"));
                var original = Directory.EnumerateFiles(dir).Single(p => !p.EndsWith(".partial", StringComparison.Ordinal));
                await AudioFiles.ImportAsync(archive.CheckedPath(original), meeting.MicrophonePath, ct);
            }
            else if (meeting.Source != "imported") AudioRecorder.Recover(meeting.AudioDirectory);
        }
        var request = Request(meeting, preferences());
        var length = AudioFiles.Duration(request.MicrophonePath);
        if (request.SystemPath != null) length = Math.Max(length, AudioFiles.Duration(request.SystemPath));
        if (length <= 0) throw new InvalidDataException();
        meeting = archive.SetState(meeting, "audio_safe", length);
        string microphone = request.MicrophonePath;
        if (preferences().RemoveEcho && request.SystemPath != null)
        {
            var cleaned = archive.CheckedPath(Path.Combine(meeting.AudioDirectory, "mic.cleaned.wav"));
            Update?.Invoke(new(id, "Checking for echo…"));
            try
            {
                if (await EchoCleaner.CleanAsync(microphone, request.SystemPath, cleaned, ct)) microphone = cleaned;
            }
            catch (Exception error) when (!ct.IsCancellationRequested)
            {
                // A failed cleanup must not prevent the original audio from reaching the player.
                Diagnostics.Record(profile, "echo", error);
            }
        }
        if (!File.Exists(meeting.RecordingPath))
        {
            Update?.Invoke(new(id, "Saving recording…"));
            await AudioFiles.MixAsync(microphone, request.SystemPath, meeting.RecordingPath, ct);
        }
        while (capturing()) await Task.Delay(250, ct);
        var settings = preferences();
        var upload = plan.Upload(settings);
        if (upload == null && !speech.IsInstalled)
        {
            hold.Dispose();
            TryLink(meeting);
            return new(id, "Recording saved. Download speech models in Settings to transcribe it.", Finished: true);
        }
        meeting = archive.SetState(meeting, "transcribing", length);
        Update?.Invoke(new(id, "Transcribing…", 0));
        var progress = new InlineProgress<SpeechProgress>(p => Update?.Invoke(new(id, p.Message, p.Fraction)));
        request = Request(meeting, settings) with { MicrophonePath = settings.RemoveEcho ? microphone : meeting.MicrophonePath };
        SpeechResult result;
        if (upload is OpenAISpeechModel model)
        {
            string key = profile.Key(OpenAITranscriber.Endpoint);
            if (string.IsNullOrWhiteSpace(key))
            {
                const string message = "Enter your OpenAI transcription key in Settings, then choose Transcribe with OpenAI.";
                archive.SetState(meeting, "failed", error: message);
                return new(id, message, Finished: true, Problem: true);
            }
            result = await new OpenAITranscriber(key, model).TranscribeAsync(request, progress, ct);
        }
        else result = await speech.TranscribeAsync(request, progress, ct);
        ct.ThrowIfCancellationRequested();
        var evidencePath = archive.CheckedPath(Path.Combine(meeting.Directory, "raw", "desktop.speakers.json"));
        SpeakerObservation[] evidence = [];
        if (File.Exists(evidencePath))
        {
            try { evidence = JsonSerializer.Deserialize<SpeakerObservation[]>(File.ReadAllBytes(evidencePath)) ?? []; }
            catch (JsonException ex) { Diagnostics.Record(profile, "speaker_events", ex); }
        }
        meeting = archive.SaveTranscript(meeting, Assemble(result.Turns, evidence), result.Engine);
        bool summaryFailed = false;
        if (plan.Summarize(settings) && plan.Summarize(preferences()) && result.Turns.Count > 0 && !File.Exists(meeting.SummaryPath))
        {
            meeting = archive.SetState(meeting, "enriching");
            Update?.Invoke(new(id, "Writing summary…"));
            try
            {
                string text = TranscriptText(archive.ReadTranscript(meeting));
                string summary = await new Summaries(profile).GenerateAsync(settings, text, false, ct);
                archive.TrySaveSummaryIfMissing(meeting, summary);
            }
            catch (Exception ex) when (!ct.IsCancellationRequested)
            {
                Diagnostics.Record(profile, "summary", ex);
                summaryFailed = true;
            }
        }
        meeting = archive.SetState(meeting, "complete");
        hold.Dispose();
        TryLink(meeting);
        return new(id, summaryFailed ? "Transcript saved. Check your summary provider and retry the summary." :
            result.Turns.Count == 0 ? "Recording saved. Pipit didn’t detect speech." : "Transcript ready.",
            Finished: true, Problem: summaryFailed);
    }

    internal const string Rejoin = "desktop.rejoin";
    private void TryLink(Meeting meeting)
    {
        string path = archive.CheckedPath(Path.Combine(meeting.Directory, "raw", Rejoin));
        if (!File.Exists(path)) return;
        try
        {
            var previous = archive.Get(File.ReadAllText(path));
            archive.AppendRecording(previous, meeting);
            File.Delete(archive.CheckedPath(Path.Combine(archive.Get(meeting.Id).Directory, "raw", Rejoin)));
        }
        catch (Exception ex)
        {
            // A previous part may still be processing. Both recordings remain usable on their own.
            Diagnostics.Record(profile, "rejoin", ex);
        }
    }

    public static string TranscriptText(IEnumerable<TranscriptTurn> turns) =>
        string.Join('\n', turns.Select(t => $"{t.Speaker}: {t.Text}"));

    public static SpeechRequest Request(Meeting meeting, Preferences settings) =>
        new(meeting.MicrophonePath, File.Exists(meeting.SystemPath) ? meeting.SystemPath : null,
            settings.LocalName, settings.Language.Length == 0 ? null : settings.Language,
            settings.RememberVoices, SeparateMicrophoneSpeakers: meeting.Source is "in_person" or "imported");

    public static IReadOnlyList<TranscriptTurn> Assemble(IReadOnlyList<SpeechTurn> turns, SpeakerObservation[] evidence)
    {
        // Only accept a name when independent stretches agree. A single speaking indicator can lag a speaker change.
        static bool CanName(SpeechTurn t) => t.Track == SpeechTrack.System && t.SpeakerId != "remote-0" &&
            t.Speaker.StartsWith("Speaker ", StringComparison.Ordinal) && int.TryParse(t.Speaker[8..], out int n) && n > 0;
        var known = turns.Where(t => !CanName(t)).Select(t => t.Speaker).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var votes = new Dictionary<(string Label, string Name), (double Seconds, int Count)>();
        var samples = evidence.Where(e => e != null && double.IsFinite(e.Seconds) && e.Seconds >= 0)
            .OrderBy(e => e.Seconds).DistinctBy(e => e.Seconds).ToArray();
        int first = 0;
        for (int i = 0; i < samples.Length; i++)
        {
            var e = samples[i];
            if (string.IsNullOrWhiteSpace(e.Speaker) || e.Speaker.Length > 160 || e.Speaker.Any(char.IsControl)) continue;
            double end = Math.Min(e.Seconds + 5, i + 1 == samples.Length ? double.MaxValue : samples[i + 1].Seconds);
            while (first < turns.Count && turns[first].EndSeconds <= e.Seconds) first++;
            var seen = new HashSet<string>();
            for (int j = first; j < turns.Count && turns[j].StartSeconds < end; j++)
            {
                var t = turns[j];
                if (!CanName(t)) continue;
                double overlap = Math.Min(t.EndSeconds, end) - Math.Max(t.StartSeconds, e.Seconds);
                if (overlap <= 0) continue;
                var key = (t.SpeakerId, e.Speaker);
                var v = votes.GetValueOrDefault(key);
                votes[key] = (v.Seconds + overlap, v.Count + (seen.Add(t.SpeakerId) ? 1 : 0));
            }
        }
        var names = votes.GroupBy(v => v.Key.Label)
            .Select(g => (Top: g.MaxBy(v => v.Value.Seconds), Total: g.Sum(v => v.Value.Seconds)))
            .Where(v => v.Top.Value is { Seconds: >= 3, Count: >= 2 } &&
                v.Top.Value.Seconds >= 0.8 * v.Total && !known.Contains(v.Top.Key.Name))
            .GroupBy(v => v.Top.Key.Name, StringComparer.OrdinalIgnoreCase).Where(g => g.Count() == 1)
            .ToDictionary(g => g.Single().Top.Key.Label, g => g.Key);
        return turns.Select(t => new TranscriptTurn(t.StartSeconds, t.EndSeconds,
            t.Track == SpeechTrack.System ? names.GetValueOrDefault(t.SpeakerId, t.Speaker) : t.Speaker,
            t.Text, t.Track == SpeechTrack.System ? "remote" : "mic", t.SpeakerId,
            t.Words.Select(w => new TimedWord(w.StartSeconds, w.EndSeconds, w.Text)).ToArray())).ToArray();
    }

    public async ValueTask DisposeAsync()
    {
        stopping.Cancel();
        queue.Writer.TryComplete();
        if (worker != null) await worker;
        stopping.Dispose();
    }
}

internal sealed class InlineProgress<T>(Action<T> report) : IProgress<T>
{
    public void Report(T value) => report(value);
}
