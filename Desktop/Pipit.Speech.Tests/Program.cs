using System.Diagnostics;
using Pipit.Speech;

try
{
    using var cancellation = new CancellationTokenSource();
    Console.CancelKeyPress += (_, e) => { e.Cancel = true; cancellation.Cancel(); };
    switch (args)
    {
        case []:
            await SpeechTests.Run();
            break;
        case ["--install", var models]:
            var speech = new LocalSpeech(models);
            int last = -1;
            await speech.InstallAsync(new TestProgress<SpeechProgress>(p =>
            {
                int bucket = (int)(p.Fraction * 10);
                if (bucket <= last) return;
                last = bucket;
                Console.WriteLine($"{p.Message} ({p.Fraction:P0})");
            }), cancellation.Token);
            Console.WriteLine($"Verified {speech.DownloadBytes:N0} bytes.");
            break;
        case ["--native" or "--smoke", var assets, var microphone]:
            await Smoke.Run(assets, microphone, null, cancellation.Token);
            break;
        case ["--smoke", var directory, var mic, var system]:
            await Smoke.Run(directory, mic, system, cancellation.Token);
            break;
        case ["--exercise", var path, var recording, ..] when args.Length is 3 or 4:
            await Smoke.Exercise(path, recording, args.ElementAtOrDefault(3), cancellation.Token);
            break;
        case ["--echo", var raw, var reference, var destination]:
            var watch = Stopwatch.StartNew();
            bool cleaned = await EchoCleaner.CleanAsync(raw, reference, destination, cancellation.Token);
            Console.WriteLine($"Echo cleanup {(cleaned ? "accepted" : "bypassed")} in {watch.Elapsed.TotalSeconds:F2} s.");
            if (cleaned)
            {
                using var original = new WaveTrack(raw);
                using var filtered = new WaveTrack(destination);
                SpeechTests.Require(original.Frames == filtered.Frames);
                Console.WriteLine($"Verified {original.Frames} aligned frames.");
            }
            break;
        default:
            Console.Error.WriteLine("Use --install <models>, --smoke <models> <mic.wav> [system.wav], --exercise <models> <synthetic.wav> [other-voice.wav], or --echo <mic.wav> <system.wav> <output.wav>.");
            return 2;
    }
    return 0;
}
catch (Exception error)
{
    // Do not print input paths, labels, model output or meeting content.
    Console.Error.WriteLine($"Speech test failed ({error.GetType().Name}).");
    Console.Error.WriteLine(error.StackTrace);
    return 1;
}

internal sealed class TestProgress<T>(Action<T> action) : IProgress<T>
{
    public void Report(T value) => action(value);
}

internal static class Smoke
{
    public static async Task Run(string directory, string microphone, string? system, CancellationToken token)
    {
        var timer = Stopwatch.StartNew();
        var local = new LocalSpeech(directory);
        double previous = 0;
        var result = await local.TranscribeAsync(new(microphone, system, RecognizeVoices: false),
            new TestProgress<SpeechProgress>(p =>
            {
                SpeechTests.Require(p.Fraction >= previous && p.Fraction <= 1);
                previous = p.Fraction;
            }), token);
        SpeechTests.Require(Native.AllowedBackends() == 1);
        var words = result.Turns.SelectMany(t => t.Words).ToArray();
        SpeechTests.Require(previous == 1 && words.Length > 0);
        SpeechTests.Require(words.All(w => w.StartSeconds >= 0 && w.StartSeconds <= w.EndSeconds &&
            w.EndSeconds <= result.DurationSeconds + 0.001 && !string.IsNullOrWhiteSpace(w.Text)));
        SpeechTests.Require(words.Select(w => w.StartSeconds).SequenceEqual(words.Select(w => w.StartSeconds).Order()));
        Console.WriteLine($"Processed {result.DurationSeconds:F2} s of audio in {timer.Elapsed.TotalSeconds:F2} s. " +
            $"{words.Length} words, {result.Turns.Count} turns, {result.Turns.Select(t => t.SpeakerId).Distinct().Count()} speakers.");
    }

    public static async Task Exercise(string directory, string file, string? otherVoice, CancellationToken token)
    {
        using var scratch = new Scratch();
        var local = new LocalSpeech(directory, scratch.PathFor("voices"));
        using var wave = new WaveTrack(file);
        await local.EnrollAsync("Test voice", file, [new(0, WaveTrack.Seconds(wave.Frames))], token);
        SpeechTests.Require(local.KnownVoices.SequenceEqual(["Test voice"]));
        local.RenameVoice("Test voice", "Saved voice");
        var result = await local.TranscribeAsync(new(file), cancellationToken: token);
        SpeechTests.Require(result.Turns.Any(t => t.Speaker == "Saved voice"));
        if (otherVoice != null)
        {
            var other = await local.TranscribeAsync(new(otherVoice), cancellationToken: token);
            SpeechTests.Require(other.Turns.Count > 0 && other.Turns.All(t => t.Speaker != "Saved voice"));
            var disabled = await local.TranscribeAsync(new(file, RecognizeVoices: false), cancellationToken: token);
            SpeechTests.Require(disabled.Turns.Count > 0 && disabled.Turns.All(t => t.Speaker != "Saved voice"));
            Console.WriteLine("A different voice remained unnamed. Turning off recognition hid the saved match.");
        }
        local.ForgetVoice("Saved voice");
        SpeechTests.Require(local.KnownVoices.Count == 0);
        Console.WriteLine("Saved, recognized, renamed, and removed a synthetic voice.");

        string live = scratch.PathFor("live.wav");
        // Open the view late, just as speech begins after 7.6 seconds of quiet.
        SpeechTests.WriteWave(live, [.. new float[121600], .. wave.Read(0, wave.Frames), .. new float[WaveTrack.Rate]]);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token);
        linked.CancelAfter(TimeSpan.FromSeconds(60));
        int count = 0;
        try
        {
            await local.ListenAsync(new(live), new TestProgress<SpeechTurn>(turn =>
            {
                SpeechTests.Require(turn.StartSeconds >= 7);
                count += turn.Words.Count;
                linked.Cancel();
            }), linked.Token);
        }
        catch (OperationCanceledException) when (linked.IsCancellationRequested) { }
        token.ThrowIfCancellationRequested();
        SpeechTests.Require(count > 0);
        Console.WriteLine($"Received {count} timed live words and cancelled the session.");
    }
}
