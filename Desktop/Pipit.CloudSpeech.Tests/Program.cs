using System.Buffers.Binary;
using System.Net;
using System.Runtime.CompilerServices;
using System.Text;
using Pipit.CloudSpeech;
using Pipit.Speech;

try
{
    await CloudChecks.Run();
    Console.WriteLine("Passed offline tests for upload privacy, all three response formats, timing, speaker labels, failures and cancellation.");
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine($"Cloud speech test failed ({error.GetType().Name}).");
    Console.Error.WriteLine(error.StackTrace);
    return 1;
}

internal static class CloudChecks
{
    private const string TestToken = "synthetic-test-only";
    private const string PrivateLabel = "Private-test-label";
    private const string ServerText = "must-never-appear-in-errors";
    private const int Rate = 16000;
    private static readonly string Folder = Path.Combine(AppContext.BaseDirectory, "scratch", Guid.NewGuid().ToString("N"));
    private static readonly string Mic = Path.Combine(Folder, PrivateLabel + "-mic.wav");
    private static readonly string SystemAudio = Path.Combine(Folder, PrivateLabel + "-system.wav");

    public static async Task Run()
    {
        Directory.CreateDirectory(Folder);
        try
        {
            using var policy = OpenAITranscriber.CreateHandler();
            Require(!policy.AllowAutoRedirect && !policy.UseCookies);
            Require(OpenAITranscriber.Endpoint == new Uri("https://api.openai.com/v1/audio/transcriptions"));
            Write(Mic, Rate * 3, channels: 2);
            Write(SystemAudio, Rate * 2);
            await Diarized();
            await Whisper();
            await TextOnly();
            await RejectInvalidInputs();
            await RejectInvalidReplies();
            await NoRetryOrFallback();
            await Cancel();
            await Chunks();
        }
        finally { Directory.Delete(Folder, recursive: true); }
    }

    private static void Require(bool value, [CallerLineNumber] int line = 0)
    {
        if (!value) throw new InvalidOperationException($"Cloud assertion failed at line {line}.");
    }

    private static async Task<T> Throws<T>(Func<Task> action) where T : Exception
    {
        try { await action(); }
        catch (T ex) { return ex; }
        throw new InvalidOperationException("Expected an exception.");
    }

    private static async Task Refused(Func<Task> action)
    {
        var error = await Throws<OpenAISpeechException>(action);
        Require(error.InnerException == null && !error.Message.Contains(TestToken)
            && !error.Message.Contains(PrivateLabel) && !error.Message.Contains(ServerText));
    }

    private sealed class ProgressLog : IProgress<SpeechProgress>
    {
        public List<SpeechProgress> Items { get; } = [];
        public void Report(SpeechProgress value) => Items.Add(value);
    }

    private sealed class Mock(Func<int, HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> reply)
        : HttpMessageHandler
    {
        public int Count { get; private set; }
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Require(request.RequestUri == OpenAITranscriber.Endpoint && request.Method == HttpMethod.Post);
            Require(request.Headers.Authorization?.Scheme == "Bearer" && request.Headers.Authorization.Parameter == TestToken);
            Require(request.Headers.Count() == 1);
            return reply(++Count, request, token);
        }
    }

    private static HttpResponseMessage Json(string content, HttpStatusCode status = HttpStatusCode.OK) =>
        new(status) { Content = new StringContent(content, Encoding.UTF8, "application/json") };

    private static async Task<int> CheckUpload(HttpRequestMessage request, params (string Key, string Value)[] fields)
    {
        var form = (MultipartFormDataContent)request.Content!;
        Require(form.Headers.ContentLength is > 44 and < 25_000_000);
        var found = new List<(string, string)>();
        int frames = 0, files = 0;
        foreach (var item in form)
        {
            var disposition = item.Headers.ContentDisposition!;
            var name = disposition.Name!.Trim('"');
            if (name != "file")
            {
                found.Add((name, await item.ReadAsStringAsync()));
                continue;
            }
            files++;
            Require(disposition.FileName?.Trim('"') == "audio.wav");
            Require(item.Headers.ContentType?.MediaType == "audio/wav");
            var bytes = await item.ReadAsByteArrayAsync();
            Require(bytes.AsSpan(0, 4).SequenceEqual("RIFF"u8) && bytes.AsSpan(8, 8).SequenceEqual("WAVEfmt "u8));
            Require(BinaryPrimitives.ReadInt16LittleEndian(bytes.AsSpan(22)) == 1);
            Require(BinaryPrimitives.ReadInt32LittleEndian(bytes.AsSpan(24)) == Rate);
            Require(BinaryPrimitives.ReadInt32LittleEndian(bytes.AsSpan(40)) == bytes.Length - 44);
            Require(bytes.AsSpan().IndexOf(Encoding.UTF8.GetBytes(PrivateLabel)) < 0);
            frames = (bytes.Length - 44) / 2;
        }
        Require(files == 1 && found.SequenceEqual(fields));
        return frames;
    }

    private static async Task Diarized()
    {
        using var mock = new Mock(async (call, message, _) =>
        {
            int frames = await CheckUpload(message, ("model", "gpt-4o-transcribe-diarize"), ("language", "fr"),
                ("response_format", "diarized_json"), ("chunking_strategy", "auto"));
            Require(frames == Rate * (call == 1 ? 3 : 2));
            return Json(call == 1
                ? """{"segments":[{"start":0,"end":2,"text":"Test","speaker":"A"}]}"""
                : """{"segments":[{"start":0,"end":0.2,"text":"Hi","speaker":"B"},{"start":0.3,"end":0.8,"text":"Hello","speaker":"A"},{"start":1.2,"end":1.8,"text":"Bye","speaker":"B"}]}""");
        });
        using var client = new HttpClient(mock);
        var progress = new ProgressLog();
        var api = new OpenAITranscriber(TestToken, OpenAISpeechModel.Diarize, client);
        var result = await api.TranscribeAsync(new(Mic, SystemAudio, PrivateLabel, "FR",
            MicrophoneOffsetSeconds: 0.5, SystemOffsetSeconds: 0.1), progress);
        Require(result.Engine == "gpt-4o-transcribe-diarize" && result.DurationSeconds == 3.5 && mock.Count == 2);
        Require(result.Turns.Select(t => t.SpeakerId).SequenceEqual(["remote-1", "remote-2", "local", "remote-1"]));
        Require(result.Turns[2].Speaker == PrivateLabel && result.Turns[2].Track == SpeechTrack.Microphone);
        Require(result.Turns[0].Speaker == "Speaker 1" && result.Turns[1].Speaker == "Speaker 2");
        Require(result.Turns.All(t => t.Words.Count == 0));
        var fractions = progress.Items.Select(p => p.Fraction).ToArray();
        Require(fractions.First() == 0 && fractions.Last() == 1 && fractions.SequenceEqual(fractions.Order()));
        Require(progress.Items.All(p => !p.Message.Contains(PrivateLabel)));
    }

    private static async Task Whisper()
    {
        using var mock = new Mock(async (_, request, _) =>
        {
            await CheckUpload(request, ("model", "whisper-1"), ("response_format", "verbose_json"),
                ("timestamp_granularities[]", "segment"), ("timestamp_granularities[]", "word"));
            return Json("""
                {"text":"One two. Three.","segments":[{"start":0,"end":1,"text":"One two."},{"start":1,"end":3,"text":" Three."}],
                 "words":[{"start":0.1,"end":0.4,"word":"One"},{"start":0.6,"end":0.9,"word":"two"},{"start":1.0,"end":2,"word":"Three"}]}
                """);
        });
        using var client = new HttpClient(mock);
        var result = await new OpenAITranscriber(TestToken, OpenAISpeechModel.Whisper, client)
            .TranscribeAsync(new(Mic, Language: "auto", MicrophoneOffsetSeconds: 2));
        Require(result.Engine == "whisper-1" && result.Turns.Count == 2);
        Require(result.Turns[0].Words.Count == 2 && result.Turns[1].Words.Single().StartSeconds == 3);
        Require(result.Turns[1].Text == "Three." && result.Turns.All(t => t.SpeakerId == "mic-0"));
    }

    private static async Task TextOnly()
    {
        string input = Path.Combine(Folder, "text.wav");
        Write(input, 61 * Rate + 88);
        int uploaded = 0;
        using var mock = new Mock(async (_, request, _) =>
        {
            int frames = await CheckUpload(request, ("model", "gpt-transcribe"), ("languages[]", "es"), ("response_format", "json"));
            Require(frames <= 60 * Rate);
            uploaded += frames;
            return Json("""{"text":"Test","languages":[{"code":"es"}]}""");
        });
        using var client = new HttpClient(mock);
        var result = await new OpenAITranscriber(TestToken, OpenAISpeechModel.Transcribe, client)
            .TranscribeAsync(new(input, Language: "es", SeparateMicrophoneSpeakers: false));
        Require(result.Engine == "gpt-transcribe" && result.Turns.Count == 2 && uploaded == 61 * Rate + 88);
        Require(result.Turns.All(t => t.Words.Count == 0 && t.SpeakerId == "local"));
        Require(result.Turns[0].StartSeconds == 0 && result.Turns[0].EndSeconds == result.Turns[1].StartSeconds);
        Require(Math.Abs(result.Turns[^1].EndSeconds - result.DurationSeconds) < 1e-9);
    }

    private static async Task RejectInvalidInputs()
    {
        using var mock = new Mock((_, _, _) => throw new InvalidOperationException("Unexpected upload."));
        using var client = new HttpClient(mock);
        var api = new OpenAITranscriber(TestToken, OpenAISpeechModel.Diarize, client);
        foreach (string invalid in new[] { "", " ", "bad-key\nvalue" })
            await Refused(() => new OpenAITranscriber(invalid, OpenAISpeechModel.Diarize, client).TranscribeAsync(new(Mic)));
        await Refused(() => api.TranscribeAsync(new(Mic, Path.Combine(Folder, "missing.wav"))));
        await Refused(() => api.TranscribeAsync(new(Mic, Language: "fr\nprivate")));
        await Refused(() => api.TranscribeAsync(new(Mic, SystemOffsetSeconds: double.NaN)));
        await Throws<OperationCanceledException>(() => api.TranscribeAsync(new(Mic), cancellationToken: new(true)));
        string silent = Path.Combine(Folder, "silent.wav");
        Write(silent, Rate, silent: true);
        var empty = await api.TranscribeAsync(new(silent));
        Require(empty.DurationSeconds == 1 && empty.Turns.Count == 0);
        if (!OperatingSystem.IsWindows())
        {
            string link = Path.Combine(Folder, "link.wav");
            File.CreateSymbolicLink(link, Mic);
            await Refused(() => api.TranscribeAsync(new(link)));
        }
        Require(mock.Count == 0);
    }

    private static async Task RejectInvalidReplies()
    {
        foreach (var (model, body) in new[]
        {
            (OpenAISpeechModel.Transcribe, """{"text":"partial","error":{"message":"must-never-appear-in-errors"}}"""),
            (OpenAISpeechModel.Whisper, """{"segments":[{"start":0,"end":1,"text":"Test"}],"words":[]}""")
        })
        {
            using var mock = new Mock((_, _, _) => Task.FromResult(Json(body)));
            using var client = new HttpClient(mock);
            await Refused(() => new OpenAITranscriber(TestToken, model, client).TranscribeAsync(new(Mic)));
            Require(mock.Count == 1);
        }
        foreach (string body in new[]
        {
            """{"text":"must-never-appear-in-errors"}""",
            """{"segments":[{"start":1,"end":0,"text":"Test","speaker":"A"}]}""",
            """{"segments":[{"start":0,"end":999999,"text":"Test","speaker":"A"}]}""",
            """{"segments":[{"start":0,"end":1,"text":"Test"}]}""",
            """{"segments":[null]}""", """{"segments":{},"text":"Test"}""",
            """{"segments":[],"text":"Test"}""", "{", "null"
        })
        {
            using var mock = new Mock((_, _, _) => Task.FromResult(Json(body)));
            using var client = new HttpClient(mock);
            await Refused(() => new OpenAITranscriber(TestToken, OpenAISpeechModel.Diarize, client).TranscribeAsync(new(Mic)));
            Require(mock.Count == 1);
        }
    }

    private static async Task NoRetryOrFallback()
    {
        foreach (var status in new[] { 301, 307, 308, 400, 401, 403, 404, 413, 429, 500, 503 })
        {
            using var mock = new Mock((call, _, _) =>
            {
                var response = Json(ServerText, (HttpStatusCode)status);
                response.Headers.Location = new Uri("https://example.invalid/redirect");
                return Task.FromResult(response);
            });
            using var client = new HttpClient(mock);
            await Refused(() => new OpenAITranscriber(TestToken, OpenAISpeechModel.Whisper, client)
                .TranscribeAsync(new(Mic, SystemAudio)));
            Require(mock.Count == 1);
        }
        using var failure = new Mock((call, _, _) => call == 1
            ? Task.FromResult(Json("""{"text":"Test"}"""))
            : throw new HttpRequestException(ServerText));
        using var failedClient = new HttpClient(failure);
        await Refused(() => new OpenAITranscriber(TestToken, OpenAISpeechModel.Transcribe, failedClient)
            .TranscribeAsync(new(Mic, SystemAudio)));
        Require(failure.Count == 2);
    }

    private static async Task Cancel()
    {
        using var source = new CancellationTokenSource();
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var mock = new Mock(async (_, _, token) =>
        {
            started.SetResult();
            await Task.Delay(Timeout.Infinite, token);
            throw new InvalidOperationException("Missed cancellation.");
        });
        using var client = new HttpClient(mock);
        var api = new OpenAITranscriber(TestToken, OpenAISpeechModel.Diarize, client);
        var run = api.TranscribeAsync(new(Mic, SystemAudio), cancellationToken: source.Token);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
        source.Cancel();
        await Throws<OperationCanceledException>(() => run.WaitAsync(TimeSpan.FromSeconds(5)));
        Require(mock.Count == 1);
    }

    private static async Task Chunks()
    {
        string file = Path.Combine(Folder, "long.wav");
        int frames = 12 * 60 * Rate + 1;
        Write(file, frames);
        int uploaded = 0;
        using var mock = new Mock(async (_, request, _) =>
        {
            uploaded += await CheckUpload(request, ("model", "gpt-4o-transcribe-diarize"),
                ("response_format", "diarized_json"), ("chunking_strategy", "auto"));
            return Json("""{"segments":[{"start":0,"end":1,"speaker":"A","text":"Test"}]}""");
        });
        using var client = new HttpClient(mock);
        var result = await new OpenAITranscriber(TestToken, OpenAISpeechModel.Diarize, client).TranscribeAsync(new(file));
        Require(uploaded == frames && mock.Count == 2);
        Require(result.Turns[0].SpeakerId == "mic-1" && result.Turns[1].SpeakerId == "mic-2");
        Require(result.Turns[1].StartSeconds is > 710 and < 720);
    }

    private static void Write(string path, int frames, int channels = 1, bool silent = false)
    {
        using var writer = new BinaryWriter(File.Create(path));
        int bytes = 2 * frames * channels;
        writer.Write("RIFF"u8);
        writer.Write(36 + bytes);
        writer.Write("WAVEfmt "u8);
        writer.Write(16);
        writer.Write((short)1);
        writer.Write((short)channels);
        writer.Write(Rate);
        writer.Write(2 * Rate * channels);
        writer.Write((short)(2 * channels));
        writer.Write((short)16);
        writer.Write("data"u8);
        writer.Write(bytes);
        var block = new byte[8192];
        if (!silent) for (int i = 0; i < block.Length; i += 2) block[i] = 17;
        for (int i = 0; i < bytes; i += block.Length) writer.Write(block.AsSpan(0, Math.Min(block.Length, bytes - i)));
        writer.Write(PrivateLabel);
    }
}
