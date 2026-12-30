using System.Net;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using Pipit.CloudSpeech;
using Pipit.Engine;

internal static class SummaryChecks
{
    private const string Private = "synthetic-private-content";
    private const string Token = "synthetic-test-token";
    private const string ChatReply = """{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Result"}}]}""";
    private const string LocalReply = """{"done":true,"done_reason":"stop","message":{"role":"assistant","content":"Result"}}""";
    private const string LocalInfo = """{"details":{"format":"gguf"},"model_info":{"general.architecture":"test"}}""";

    private static readonly Preferences Ollama = new() { SummaryProvider = SummaryProvider.Ollama, SummaryModel = "example:8b" };
    private static readonly Preferences Compatible = new()
    {
        SummaryProvider = SummaryProvider.Compatible, SummaryModel = "test",
        CompatibleEndpoint = "https://example.invalid/v1/chat/completions"
    };

    public static async Task Run(string root)
    {
        var profile = new Profile(root);
        Directory.CreateDirectory(root);
        var failed = new List<string>();
        async Task Check(string name, Func<Task> test)
        {
            try { await test(); }
            catch (Exception error)
            {
                // Never print payloads, credentials or provider messages.
                failed.Add($"{name} ({error.GetType().Name})");
            }
        }
        await Check("cloud providers", () => Providers(profile));
        await Check("local model", () => Local(profile));
        await Check("Ollama cloud refusal", () => RefuseOllamaCloud(profile));
        await Check("loopback policy", () => Addresses(profile));
        await Check("redirects", () => Redirects(profile));
        await Check("network failure", () => Network(profile));
        await Check("incomplete replies", () => Incomplete(profile));
        await Check("invalid Unicode", () => InvalidUnicode(profile));
        await Check("bounded replies", () => ReplyLimits(profile));
        await Check("long transcripts", () => Long(profile));
        await Check("cancellation", () => Cancel(profile));
        await Check("mid-request cancellation", () => CancelDuringRequest(profile));
        await Check("diagnostic categories", () => Report(profile));
        await Check("invalid diagnostics", () => DamagedReport(profile));
        if (!OperatingSystem.IsWindows()) await Check("linked diagnostics", () => LinkedReport(profile));
        if (failed.Count != 0) throw new InvalidOperationException("Failed summary checks for " + string.Join(", ", failed));
        Console.WriteLine("Verified summary providers, local routing, cancellation and diagnostic privacy.");
    }

    private static void Require(bool value, [CallerLineNumber] int line = 0)
    {
        if (!value) throw new InvalidOperationException($"Summary assertion failed at line {line}.");
    }

    private static async Task<Exception> Failure(Func<Task> work)
    {
        try { await work(); }
        catch (Exception error) { return error; }
        throw new InvalidOperationException("A rejected request unexpectedly succeeded.");
    }

    private sealed class Mock(Func<int, HttpRequestMessage, JsonElement, HttpResponseMessage> respond) : HttpMessageHandler
    {
        public int Count { get; private set; }
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Require(request.Method == HttpMethod.Post);
            using var payload = JsonDocument.Parse(await request.Content!.ReadAsByteArrayAsync(token));
            return respond(++Count, request, payload.RootElement);
        }
    }

    private static HttpResponseMessage Json(string body) =>
        new(HttpStatusCode.OK) { Content = new StringContent(body, Encoding.UTF8, "application/json") };

    private static async Task Providers(Profile profile)
    {
        foreach (var (provider, url) in new[]
        {
            (SummaryProvider.OpenAI, "https://api.openai.com/v1/chat/completions"),
            (SummaryProvider.OpenRouter, "https://openrouter.ai/api/v1/chat/completions"),
            (SummaryProvider.Compatible, Compatible.CompatibleEndpoint)
        })
        {
            var settings = Compatible with { SummaryProvider = provider };
            var endpoint = new Uri(url);
            Require(Summaries.Endpoint(settings) == endpoint);
            using var mock = new Mock((call, request, body) =>
            {
                Require(request.RequestUri == endpoint);
                Require(request.Headers.Authorization?.Scheme == "Bearer" && request.Headers.Authorization.Parameter == Token);
                Require(body.GetProperty("model").GetString() == "test" && !body.GetProperty("stream").GetBoolean());
                var messages = body.GetProperty("messages");
                Require(messages.GetArrayLength() == 2 && messages[0].GetProperty("role").GetString() == "system");
                Require(!messages[0].GetProperty("content").GetString()!.Contains(Private));
                Require(messages[1].GetProperty("role").GetString() == "user" && messages[1].GetProperty("content").GetString() == Private);
                return Json(call == 1 ? ChatReply : """{"choices":[{"message":{"content":"# Title\nextra"}}]}""");
            });
            using var client = new HttpClient(mock);
            var service = new Summaries(profile, client);
            if (provider != SummaryProvider.Compatible)
            {
                await Failure(() => service.GenerateAsync(settings, Private, false, default));
                Require(mock.Count == 0);
            }
            profile.SetKey(endpoint, Token);
            Require(await service.GenerateAsync(settings, Private, false, default) == "Result");
            Require(await service.GenerateAsync(settings, Private, true, default) == "Title");
            Require(profile.Key(new Uri(url + "/different")) == "");
            Require(mock.Count == 2);
            profile.SetKey(endpoint, "");
        }
        profile.Save(Compatible);
        Require(!File.ReadAllText(Path.Combine(profile.DirectoryPath, "settings.json")).Contains(Token));
    }

    private static async Task Local(Profile profile)
    {
        Require(Summaries.LocalModel("example:8b:local") == "example:8b:local");
        Require(Summaries.LocalModel("example.invalid:1234/example") == "example.invalid:1234/example:local");
        using var mock = new Mock((call, request, body) =>
        {
            Require(request.Headers.Authorization == null);
            Require(request.RequestUri!.Host == "127.0.0.1" && request.RequestUri.Port == 11434);
            Require(body.GetProperty("model").GetString() == "example:8b:local");
            if (call == 1)
            {
                Require(request.RequestUri.AbsolutePath == "/api/show");
                Require(!body.TryGetProperty("messages", out _));
                return Json(LocalInfo);
            }
            Require(request.RequestUri.AbsolutePath == "/api/chat");
            Require(!body.GetProperty("stream").GetBoolean() && body.GetProperty("options").GetProperty("num_ctx").GetInt32() > 0);
            return Json(LocalReply);
        });
        using var client = new HttpClient(mock);
        Require(await new Summaries(profile, client).GenerateAsync(Ollama, Private, false, default) == "Result");
        Require(mock.Count == 2);
    }

    private static async Task RefuseOllamaCloud(Profile profile)
    {
        foreach (var model in new[] { "example:cloud", "example:8b-cloud", "example: CLOUD", "example:cloud:local",
            "example:Cloud:LOCAL", "example:local:local" })
        {
            using var mock = new Mock((_, _, _) => Json(LocalReply));
            using var client = new HttpClient(mock);
            var failure = await Failure(() => new Summaries(profile, client).GenerateAsync(Ollama with { SummaryModel = model }, Private, false, default));
            Require(failure is LocalModelRequiredException && mock.Count == 0);
            if (model.Contains("cloud", StringComparison.OrdinalIgnoreCase)) Require(failure.Message.Contains("Ollama Cloud"));
        }
        foreach (string metadata in new[] { """{"remote_host":"https://example.invalid","details":{"format":"gguf"}}""",
            """{"remote_model":"remote","model_info":{}}""", """{"remote_model":1,"details":{"format":"gguf"}}""",
            """{"error":"failure","details":{"format":"gguf"}}""", "{}", "null", "{" })
        {
            using var mock = new Mock((_, _, body) =>
            {
                Require(!body.TryGetProperty("messages", out _));
                return Json(metadata);
            });
            using var client = new HttpClient(mock);
            var failure = await Failure(() => new Summaries(profile, client).GenerateAsync(Ollama, Private, false, default));
            Require(failure is LocalModelRequiredException && mock.Count == 1);
        }
        using var missing = new Mock((_, _, _) => new HttpResponseMessage(HttpStatusCode.NotFound) { ReasonPhrase = Private });
        using var check = new HttpClient(missing);
        var error = await Failure(() => new Summaries(profile, check).GenerateAsync(Ollama, Private, false, default));
        Require(error is LocalModelRequiredException && !error.Message.Contains(Private) &&
            !error.Message.Contains("Ollama Cloud") && missing.Count == 1);
    }

    private static async Task Addresses(Profile profile)
    {
        using var local = Summaries.CreateHandler(true);
        using var remote = Summaries.CreateHandler(false);
        Require(!local.UseProxy && !local.UseCookies && !local.AllowAutoRedirect);
        Require(remote.UseProxy && !remote.UseCookies && !remote.AllowAutoRedirect);
        Require(Summaries.IsLoopback(Summaries.Endpoint(Ollama)) && !Summaries.IsLoopback(Summaries.Endpoint(Compatible)));
        string[] valid = ["http://127.0.0.1:10000/v1/chat/completions", "http://[::1]/api", "http://localhost:8080/api",
            "https://localhost/api", "http://LOCALHOST/api"];
        foreach (string address in valid)
        {
            var prefs = Compatible with { CompatibleEndpoint = address };
            Require(Summaries.IsLoopback(Summaries.Endpoint(prefs)));
            using var mock = new Mock((_, request, _) =>
            {
                Require(request.RequestUri == new Uri(address) && request.Headers.Authorization == null);
                return Json(ChatReply);
            });
            using var client = new HttpClient(mock);
            Require(await new Summaries(profile, client).GenerateAsync(prefs, Private, false, default) == "Result");
        }
        foreach (string address in new[] { "http://example.invalid/api", "http://localhost.example.invalid", "http://loopback/api",
            "https://name:pass@example.invalid/t", "https://example.invalid/t?token=x", "https://example.invalid/t#hidden",
            "https://example.invalid/\nchat", "file:///model" })
        {
            using var mock = new Mock((_, _, _) => Json(ChatReply));
            using var client = new HttpClient(mock);
            await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible with { CompatibleEndpoint = address }, Private, false, default));
            Require(mock.Count == 0);
        }
    }

    private static async Task Redirects(Profile profile)
    {
        using var mock = new Mock((_, _, _) => new HttpResponseMessage(HttpStatusCode.TemporaryRedirect)
        {
            Headers = { Location = new Uri("https://example.invalid/redirect") },
            ReasonPhrase = Private, Content = new StringContent(Token)
        });
        using var client = new HttpClient(mock);
        var error = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, false, default));
        Require(error is HttpRequestException && !error.Message.Contains(Private) && !error.Message.Contains(Token) && mock.Count == 1);
    }

    private static async Task Incomplete(Profile profile)
    {
        foreach (string response in new[]
        {
            """{"choices":[{"finish_reason":"length","message":{"content":"partial"}}]}""",
            """{"error":{"message":"declined"},"choices":[{"message":{"content":"partial"}}]}""",
            """{"choices":[{"message":{"content":"partial","refusal":"declined"}}]}""",
            """{"choices":[{"error":{"message":"declined"},"message":{"content":"partial"}}]}""",
            """{"choices":[]}""", """{"choices":[{"message":{"content":" "}}]}""",
            """{"choices":[{"message":{"content":"#"}}]}""", "{", "[]"
        })
        {
            using var mock = new Mock((_, _, _) => Json(response));
            using var client = new HttpClient(mock);
            var error = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, true, default));
            Require(error is InvalidDataException && mock.Count == 1);
        }
        using var interrupted = new Mock((count, _, _) => Json(count == 1 ? LocalInfo :
            """{"done":false,"message":{"content":"partial"}}"""));
        using var local = new HttpClient(interrupted);
        Require(await Failure(() => new Summaries(profile, local).GenerateAsync(Ollama, Private, false, default)) is InvalidDataException);
    }

    private static async Task ReplyLimits(Profile profile)
    {
        using var oversized = new Mock((_, _, _) => Json(ChatReply.Replace("Result", new string('x', 4 * 1024 * 1024))));
        using var client = new HttpClient(oversized);
        var error = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, false, default));
        Require(error is HttpRequestException or InvalidDataException && oversized.Count == 1);
    }

    private static async Task InvalidUnicode(Profile profile)
    {
        using var mock = new Mock((_, _, _) => Json("""{"choices":[{"message":{"content":"\ud800"}}]}"""));
        using var client = new HttpClient(mock);
        var error = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, false, default));
        Require(error is InvalidDataException && mock.Count == 1);
    }

    private static async Task Network(Profile profile)
    {
        using var offline = new Mock((_, _, _) => throw new HttpRequestException(Private, new Exception(Token)));
        using var client = new HttpClient(offline);
        var failure = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, false, default));
        Require(failure is HttpRequestException && !failure.ToString().Contains(Private) && !failure.ToString().Contains(Token));
        Require(offline.Count == 1);
    }

    private static async Task Long(Profile profile)
    {
        string text = new string('a', 11999) + "🎙" + new string('b', 400);
        var parts = Summaries.Parts(text, 12000).ToArray();
        Require(parts.Length == 2 && string.Concat(parts) == text && parts.All(p => !char.IsHighSurrogate(p[^1])));
        using var mock = new Mock((_, _, _) => Json(ChatReply));
        using var client = new HttpClient(mock);
        Require(await new Summaries(profile, client).GenerateAsync(Compatible, text, false, default) == "Result");
        Require(mock.Count == 3);
        string expansion = JsonSerializer.Serialize(new { choices = new[] { new { message = new { content = new string('x', 12300) } } } });
        using var growing = new Mock((_, _, _) => Json(expansion));
        using var badClient = new HttpClient(growing);
        var error = await Failure(() => new Summaries(profile, badClient).GenerateAsync(Compatible, text, false, default));
        Require(error is InvalidDataException && growing.Count <= 2);
    }

    private static async Task Cancel(Profile profile)
    {
        using var mock = new Mock((_, _, _) => Json(ChatReply));
        using var client = new HttpClient(mock);
        var cancelled = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, false, new(true)));
        Require(cancelled is OperationCanceledException && mock.Count == 0);
    }

    private static async Task CancelDuringRequest(Profile profile)
    {
        using var source = new CancellationTokenSource();
        using var mock = new Mock((_, _, _) =>
        {
            source.Cancel();
            return Json(ChatReply);
        });
        using var client = new HttpClient(mock);
        var error = await Failure(() => new Summaries(profile, client).GenerateAsync(Compatible, Private, false, source.Token));
        Require(error is OperationCanceledException && mock.Count == 1);
    }

    private static Task Report(Profile profile)
    {
        string file = Path.Combine(profile.DirectoryPath, "events.json");
        File.WriteAllText(file, JsonSerializer.Serialize(new[] { new { Time = DateTimeOffset.UtcNow, Operation = Private, Category = Token } }));
        Diagnostics.Record(profile, Private, new HttpRequestException(Private));
        Diagnostics.Record(profile, "summary", new InvalidDataException(Token));
        try { _ = new OpenAITranscriber(""); }
        catch (OpenAISpeechException error) { Diagnostics.Record(profile, "process", error); }
        var report = Diagnostics.Report(profile, installed: true);
        foreach (string data in new[] { File.ReadAllText(file), report })
            Require(!data.Contains(Private) && !data.Contains(Token) && !data.Contains(profile.DirectoryPath));
        using var doc = JsonDocument.Parse(report);
        var events = doc.RootElement.GetProperty("failures");
        Require(events.GetArrayLength() >= 2 && events.EnumerateArray().All(e => e.EnumerateObject().Count() == 3));
        Require(events.EnumerateArray().Any(e => e.GetProperty("Operation").GetString() == "summary" &&
            e.GetProperty("Category").GetString() == "format"));
        Require(events.EnumerateArray().Any(e => e.GetProperty("Operation").GetString() == "other" &&
            e.GetProperty("Category").GetString() == "network"));
        Require(events.EnumerateArray().Any(e => e.GetProperty("Operation").GetString() == "process" &&
            e.GetProperty("Category").GetString() == "cloud_speech"));
        return Task.CompletedTask;
    }

    private static Task LinkedReport(Profile profile)
    {
        string path = Path.Combine(profile.DirectoryPath, "events.json");
        string target = Path.Combine(profile.DirectoryPath, "previous.json");
        File.Move(path, target);
        File.CreateSymbolicLink(path, target);
        Diagnostics.Record(profile, "summary", new HttpRequestException(Private));
        using var report = JsonDocument.Parse(Diagnostics.Report(profile, false));
        Require(report.RootElement.GetProperty("failures").GetArrayLength() == 0);
        Require(new FileInfo(path).LinkTarget == target && File.ReadAllText(target) == "[null,{}]");
        return Task.CompletedTask;
    }

    private static Task DamagedReport(Profile profile)
    {
        string path = Path.Combine(profile.DirectoryPath, "events.json");
        File.WriteAllText(path, "{");
        using var initial = JsonDocument.Parse(Diagnostics.Report(profile, false));
        Require(initial.RootElement.GetProperty("failures").GetArrayLength() == 0);
        var release = typeof(Pipit.Desktop.App).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()!;
        Require(initial.RootElement.GetProperty("version").GetString() == release.InformationalVersion.Split('+')[0]);
        Diagnostics.Record(profile, "summary", new HttpRequestException(Private));
        using var repaired = JsonDocument.Parse(Diagnostics.Report(profile, false));
        Require(repaired.RootElement.GetProperty("failures").GetArrayLength() == 1);
        File.WriteAllText(path, JsonSerializer.Serialize(Enumerable.Repeat(
            new { Time = DateTimeOffset.UtcNow, Operation = "summary", Category = "network" }, 235)));
        using var bounded = JsonDocument.Parse(Diagnostics.Report(profile, false));
        Require(bounded.RootElement.GetProperty("failures").GetArrayLength() == 200);
        File.WriteAllText(path, "[null,{}]");
        using var incomplete = JsonDocument.Parse(Diagnostics.Report(profile, false));
        Require(incomplete.RootElement.GetProperty("failures").GetArrayLength() == 1);
        return Task.CompletedTask;
    }
}
