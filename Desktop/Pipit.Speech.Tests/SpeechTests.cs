using System.Formats.Tar;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using Pipit.Speech;

internal sealed class Scratch : IDisposable
{
    private readonly string directory = Path.Combine(AppContext.BaseDirectory, "scratch", Guid.NewGuid().ToString("N"));
    public Scratch() => Directory.CreateDirectory(directory);
    public string PathFor(string name) => Path.Combine(directory, name);
    public void Dispose() => Directory.Delete(directory, recursive: true);
}

internal static class SpeechTests
{
    public static void Require(bool ok)
    {
        if (!ok) throw new InvalidOperationException("Speech test failed.");
    }

    private static async Task Throws<T>(Func<Task> f) where T : Exception
    {
        try { await f(); }
        catch (T) { return; }
        throw new InvalidOperationException($"Expected {typeof(T).Name}.");
    }

    public static async Task Run()
    {
        using var scratch = new Scratch();
        ReadWave(scratch);
        LabelWords();
        LiveBacklog();
        VoiceMatching();
        VoiceSafety(scratch);
        await Throws<InvalidDataException>(() =>
        {
            using var absent = VoiceProfiles.Open(new SpeechAssets(scratch.PathFor("missing-voice-model")));
            return Task.CompletedTask;
        });
        await Download(scratch);
        Runtime(scratch);
        await Throws<DllNotFoundException>(() => Task.FromResult(
            Native.LoadLibrary(scratch.PathFor("missing-engine.dll"), windows: true)));
        await EchoTests.Run(scratch);
        Console.WriteLine("Passed speech tests for WAV input, word timing, speaker labels, voice matching, echo cleanup, downloads, and runtime integrity.");
    }

    internal static void WriteWave(string path, float[] samples, int channels = 1, int rate = 16000, int? writtenCount = null)
    {
        using var writer = new BinaryWriter(File.Create(path));
        int bytes = (writtenCount ?? samples.Length) * 2;
        writer.Write("RIFF"u8);
        writer.Write(36 + bytes);
        writer.Write("WAVEfmt "u8);
        writer.Write(16);
        writer.Write((short)1);
        writer.Write((short)channels);
        writer.Write(rate);
        writer.Write(rate * 2 * channels);
        writer.Write((short)(2 * channels));
        writer.Write((short)16);
        writer.Write("data"u8);
        writer.Write(bytes);
        foreach (float sample in samples) writer.Write((short)Math.Clamp(Math.Round(sample * 32768), -32768, 32767));
    }

    private static void ReadWave(Scratch scratch)
    {
        string path = scratch.PathFor("sample.wav");
        WriteWave(path, [0, 0.25f, -0.25f, 0.5f], channels: 2);
        using (var wave = new WaveTrack(path))
        {
            Require(wave.Frames == 2 && wave.Read(0, 2).SequenceEqual([0.125f, 0.125f]));
        }
        WriteWave(path, [0.5f, 0, 0], writtenCount: 0);
        using (var wave = new WaveTrack(path, recording: true))
        {
            Require(wave.Frames == 3);
            using (var append = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite))
                append.Write([0, 64]);
            Require(wave.Frames == 4 && wave.Read(3, 1)[0] == 0.5f);
        }
        WriteWave(path, [0], rate: 8000);
        try { using var invalid = new WaveTrack(path); }
        catch (InvalidDataException) { return; }
        throw new InvalidOperationException("Accepted an unsupported sample rate.");
    }

    private static void LabelWords()
    {
        var remote = SpeechTimeline.Label([new("Hello", 0, 0.5), new("yes", 1.5, 1.9), new(".", 1.9, 2)],
            SpeechTrack.System, 1, null,
            [new(0, 16000, 1), new(16000, 32000, 2)], new Dictionary<int, string> { [2] = "Guest" });
        var mic = SpeechTimeline.Label([new("Right.", 1.3, 1.7)], SpeechTrack.Microphone, 0, "You",
            [], new Dictionary<int, string>());
        var result = SpeechTimeline.Assemble(remote.Concat(mic));
        Require(result.Select(turn => turn.Speaker).SequenceEqual(["Speaker 1", "You", "Guest"]));
        Require(result[0].StartSeconds == 1 && result[2].EndSeconds == 3 && result[2].Text == "yes.");
        Require(result[2].Words.Count == 2 && result[1].SpeakerId == "local");
        foreach (var (track, id) in new[] { (SpeechTrack.Microphone, "mic-0"), (SpeechTrack.System, "remote-0") })
        {
            var unassigned = SpeechTimeline.Label([new("Test", 0, 0.5)], track, 0, null, [],
                new Dictionary<int, string>()).Single();
            Require(unassigned.Id == id && unassigned.Speaker == "Unattributed");
        }
        var spans = SpeechTimeline.Passages([new(100, 5000), new(8000, 12000), new(60000, 75000)], 75000).ToArray();
        Require(spans.Length == 2 && spans[0].First == 0 && spans[1].End == 75000);
        var audio = Enumerable.Repeat(0.1f, 96000).ToArray();
        Array.Clear(audio, 48000, 500);
        Require(SpeechTimeline.QuietSplit(audio) is >= 48000 and < 48500);
    }

    private static void LiveBacklog()
    {
        const int second = WaveTrack.Rate;
        var audio = new float[8 * second];
        var late = SpeechTimeline.LivePassage(audio, [new(121600, audio.Length)]);
        Require(late == (118400, 118400));
        var speaking = SpeechTimeline.LivePassage(audio, [new(0, audio.Length)]);
        Require(speaking.First == 0 && speaking.End is >= 6 * second and <= 7 * second);
        var paused = SpeechTimeline.LivePassage(audio, [new(second, 3 * second), new(121600, audio.Length)]);
        Require(paused == (12800, 49600));
        Require(SpeechTimeline.LivePassage(audio.AsSpan(0, second), [new(0, second)]) == default);
    }

    private static void VoiceMatching()
    {
        var profiles = new Dictionary<string, float[]> { ["A"] = [1, 0], ["B"] = [0, 1] };
        Require(VoiceProfiles.BestMatch([0.94f, 0.1f], profiles)?.Name == "A");
        Require(VoiceProfiles.BestMatch([0.7f, 0.71f], profiles) == null);
        Require(VoiceProfiles.BestMatch([0.5f, 0.3f], profiles) == null);
        var solo = VoiceProfiles.Solo([new(100, 350, 1), new(200, 400, 2)]);
        Require(solo.SequenceEqual([new SpanOfSpeech(100, 200, 1), new SpanOfSpeech(350, 400, 2)]));
    }

    private static void VoiceSafety(Scratch scratch)
    {
        var failures = new List<string>();
        var solo = VoiceProfiles.Solo([new(0, 10, 1), new(5, 20, 1), new(11, 16, 2)]);
        if (!solo.SequenceEqual([new SpanOfSpeech(0, 11, 1), new SpanOfSpeech(16, 20, 1)]))
            failures.Add("overlapping intervals from one speaker");

        string directory = scratch.PathFor("restored");
        Directory.CreateDirectory(directory);
        string database = Path.Combine(directory, "wespeaker-resnet34-lm-ce2c5db3.json");
        var profiles = new VoiceProfiles(directory);
        void CheckInvalid(string description, string name, float first)
        {
            var vector = new float[256];
            vector[0] = first;
            File.WriteAllText(database, System.Text.Json.JsonSerializer.Serialize(new[] { new { Name = name, Vector = vector } }));
            try { profiles.Snapshot(); }
            catch (InvalidDataException) { return; }
            failures.Add(description);
        }
        CheckInvalid("huge profile", "Voice", 1e25f);
        CheckInvalid("zero profile", "Voice", 0);
        CheckInvalid("invalid name", "Voice\nname", 1);
        File.WriteAllText(database, "not JSON");
        try { profiles.Snapshot(); failures.Add("invalid database"); }
        catch (System.Text.Json.JsonException) { failures.Add("unhandled JSON error"); }
        catch (InvalidDataException) { }
        if (!OperatingSystem.IsWindows())
        {
            string target = scratch.PathFor("another-file.json");
            File.WriteAllText(target, "[]");
            File.Delete(database);
            File.CreateSymbolicLink(database, target);
            try { profiles.Snapshot(); failures.Add("linked database"); }
            catch (InvalidDataException) { }
        }
        if (failures.Count > 0)
            throw new InvalidOperationException("Voice tests failed for " + string.Join(", ", failures));
    }

    private sealed class Reply(byte[] body) : HttpMessageHandler
    {
        public int Calls { get; private set; }
        public long Previous { get; private set; }
        public byte[] Data { get; set; } = body;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Calls++;
            Previous = request.Headers.Range?.Ranges.Single().From ?? 0;
            var response = new HttpResponseMessage(Previous == 0 ? HttpStatusCode.OK : HttpStatusCode.PartialContent)
            {
                Content = new ByteArrayContent(Data.AsSpan((int)Previous).ToArray())
            };
            if (Previous != 0)
                response.Content.Headers.ContentRange = new ContentRangeHeaderValue(Previous, Data.Length - 1, Data.Length);
            return Task.FromResult(response);
        }
    }

    private static Asset TestAsset(byte[] bytes) =>
        new("model", "https://example.invalid/fixture", bytes.Length, Convert.ToHexStringLower(SHA256.HashData(bytes)), "test");

    private static async Task Download(Scratch scratch)
    {
        byte[] bytes = [9, 3, 4, 5, 6, 7, 8];
        using var replies = new Reply(bytes);
        using var http = new HttpClient(replies);
        var assets = new SpeechAssets(scratch.PathFor("download"), http, [TestAsset(bytes)]);
        Require(!assets.IsInstalled);
        await Throws<InvalidDataException>(() => assets.VerifyAsync(default));
        await Throws<OperationCanceledException>(() => assets.InstallAsync(null, new CancellationToken(true)));
        Require(replies.Calls == 0);
        Directory.CreateDirectory(scratch.PathFor("download"));
        string target = assets.FilePath("model");
        File.WriteAllBytes(target + ".partial", bytes[..2]);
        await assets.InstallAsync(null, default);
        Require(replies.Calls == 1 && replies.Previous == 2 && assets.IsInstalled);
        Require(File.ReadAllBytes(target).SequenceEqual(bytes) && !File.Exists(target + ".partial"));
        await assets.InstallAsync(null, default);
        Require(replies.Calls == 1);
        File.WriteAllBytes(target, new byte[bytes.Length]);
        File.SetLastWriteTimeUtc(target, DateTime.UtcNow.AddSeconds(-2));
        await Throws<InvalidDataException>(() => assets.VerifyAsync(default));
        Require(!assets.IsInstalled);
        replies.Data = new byte[bytes.Length];
        await Throws<InvalidDataException>(() => assets.InstallAsync(null, default));
        Require(!File.Exists(target + ".partial"));
        replies.Data = bytes;
        await assets.InstallAsync(null, default);
        await assets.VerifyAsync(default);
        Require(assets.IsInstalled && File.ReadAllBytes(target).SequenceEqual(bytes));
        string unrelated = assets.FilePath("unrelated.bin");
        File.WriteAllBytes(unrelated, [42]);
        File.WriteAllBytes(target + ".partial", [1]);
        using var locked = new FileStream(unrelated, FileMode.Open, FileAccess.Read, FileShare.None);
        await Throws<OperationCanceledException>(() => assets.RemoveModelsAsync(new CancellationToken(true)));
        Require(assets.IsInstalled);
        await assets.RemoveModelsAsync(default);
        Require(!assets.IsInstalled && !File.Exists(target + ".partial") && File.Exists(unrelated));
    }

    private static void Runtime(Scratch scratch)
    {
        using var memory = new MemoryStream();
        using (var gzip = new GZipStream(memory, CompressionMode.Compress, leaveOpen: true))
        using (var tar = new TarWriter(gzip))
        {
            var entry = new PaxTarEntry(TarEntryType.RegularFile, "package/test.dll")
            {
                DataStream = new MemoryStream([1, 2, 3])
            };
            tar.WriteEntry(entry);
        }
        byte[] bytes = memory.ToArray();
        var assets = new SpeechAssets(scratch.PathFor("package"), manifest: [TestAsset(bytes)]);
        Directory.CreateDirectory(scratch.PathFor("package"));
        File.WriteAllBytes(assets.FilePath("model"), bytes);
        string first = assets.ExtractRuntime();
        Require(File.ReadAllBytes(Path.Combine(first, "test.dll")).SequenceEqual(new byte[] { 1, 2, 3 }));
        Require(assets.ExtractRuntime() == first);
        File.WriteAllBytes(Path.Combine(first, "test.dll"), [4, 5, 6]);
        string repaired = assets.ExtractRuntime();
        Require(File.ReadAllBytes(Path.Combine(repaired, "test.dll")).SequenceEqual(new byte[] { 1, 2, 3 }));
        File.WriteAllBytes(Path.Combine(repaired, "ggml-cpu-unknown.dll"), [7]);
        string clean = assets.ExtractRuntime();
        Require(!File.Exists(Path.Combine(clean, "ggml-cpu-unknown.dll")));
    }
}
