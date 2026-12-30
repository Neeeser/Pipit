using System.Buffers.Binary;
using System.Text.Json;
using Pipit.Capture;
using Pipit.Engine;

internal static class BridgeChecks
{
    public static async Task Run()
    {
        var now = DateTimeOffset.UtcNow;
        var browser = new ActiveCall("browser", "Chrome", 13, true) { ProcessStartedUtc = now.UtcDateTime };
        long at = now.ToUnixTimeMilliseconds();
        var hello = new { type = "hello", protocol = 2, extensionVersion = "1.0.0", sentAt = at };
        var state = new
        {
            type = "state", provider = "meet", state = "in_call", tabId = 24, title = "Résumé 🎙", sentAt = at,
            meetingId = "abc-defg-hij", url = "https://meet.google.com/abc-defg-hij", muted = false,
            people = new[] { new { id = "self", name = "Local", isSelf = true }, new { id = "x", name = "Guest", isSelf = false } },
            activeSpeaker = "x", otherAudibleTabs = 1
        };
        List<string> failed = [];
        void Check(bool condition, string name)
        {
            if (!condition) failed.Add(name);
        }

        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(6));
        var signals = new BrowserSignals();
        async Task<int> Relay(byte[] frames, bool handshake = true)
        {
            using var input = new MemoryStream(frames);
            using var output = new MemoryStream();
            var result = await BrowserHost.RelayAsync(input, output, (bytes, _) =>
            {
                var message = JsonSerializer.Deserialize<SensorEvent>(bytes, JsonSerializerOptions.Web)!;
                return Task.FromResult(signals.Observe(browser, message, now));
            }, TimeSpan.FromMinutes(1), timeout.Token);
            if (handshake)
            {
                output.Position = 0;
                using var reply = JsonDocument.Parse(await BrowserHost.ReadFrame(output, timeout.Token));
                Check(reply.RootElement.GetProperty("connected").GetBoolean() && output.Position == output.Length,
                    "one acknowledgement per native port");
            }
            return result;
        }

        Check(await Relay(Frame(state), handshake: false) != 0 && signals.Current(now).Count == 0,
            "meeting sent before protocol negotiation");
        signals.Clear();
        Check(await Relay([.. Frame(hello with { protocol = 1 }), .. Frame(state)], handshake: false) != 0 &&
            !signals.Connected && signals.Current(now).Count == 0, "unsupported extension protocol");
        foreach (var (provider, host) in new[]
        {
            ("meet", "meet.google.com"), ("zoom", "zoom.us"), ("zoom", "us02web.zoom.us"),
            ("teams", "teams.microsoft.com"), ("teams", "teams.live.com"), ("teams", "teams.cloud.microsoft"),
            ("discord", "discord.com"), ("slack", "app.slack.com"), ("facetime", "facetime.apple.com")
        })
        {
            Check(BrowserSignals.IsSite(provider, $"https://{host}/") &&
                !BrowserSignals.IsSite(provider, $"http://{host}/") &&
                !BrowserSignals.IsSite(provider, $"https://{host}.example.invalid/"), "meeting site validation");
        }
        Check(await Relay([.. Frame(hello), .. Frame(state)]) == 0 && signals.Connected, "initial connection");
        var call = signals.Current(now).Single();
        Check(call.Title == state.title && call.Source == "google_meet" && call.App.ProcessId == browser.ProcessId &&
            call.Names.SequenceEqual(["Guest"]) && call.ActiveSpeaker == "Guest" && call.OtherAudio, "meeting details");

        // The native port can reconnect before the content script refreshes the roster.
        var message = JsonSerializer.Deserialize<SensorEvent>(JsonSerializer.SerializeToUtf8Bytes(state), JsonSerializerOptions.Web)!;
        var sparse = message with { SentAt = ++at, Title = null, People = null, ActiveSpeaker = null };
        await Relay([.. Frame(hello), .. Frame(sparse)]);
        var restored = signals.Current(now).Single();
        Check(restored.Key == call.Key && restored.Title == state.title && restored.Names.SequenceEqual(["Guest"]),
            "sparse update on a new port");
        Check(signals.Current(now.AddSeconds(15)).Count == 0, "silent port expiry");
        foreach (var invalid in new[]
        {
            message with { State = "ended", Url = "https://meet.google.com.example.invalid" },
            message with { State = "unknown" },
            message with { State = "in_call", LeftCall = true, Provider = "teams" }
        })
        {
            signals.Observe(browser, message with { SentAt = ++at }, now);
            Check(!signals.Observe(browser, invalid with { SentAt = ++at }, now) && signals.Current(now).Count == 1,
                "untrusted stop signal");
        }
        signals.Observe(browser, message with { SentAt = ++at }, now);
        signals.Observe(browser, message with { SentAt = ++at, People = [new("self", "Local", true)], ActiveSpeaker = "self" }, now);
        var alone = signals.Current(now).Single();
        Check(alone.Names.Length == 0 && alone.ActiveSpeaker == null, "last remote participant leaving");

        signals.Observe(browser, message with { SentAt = ++at }, now);
        var removed = new { type = "tab_removed", tabId = state.tabId, sentAt = ++at };
        await Relay([.. Frame(hello), .. Frame(removed), .. Frame(state with { sentAt = at })]);
        Check(signals.Current(now).Count == 0, "delayed state after a tab closes in the same millisecond");

        signals.Observe(browser, message with { SentAt = ++at }, now);
        var fresh = browser with { ProcessStartedUtc = now.UtcDateTime.AddSeconds(1) };
        signals.Observe(fresh, sparse with { SentAt = ++at }, now);
        var next = signals.Current(now).Single();
        Check(next.Names.Length == 0 && next.Title == null && next.Key != call.Key, "reused browser process ID");

        if (failed.Count > 0) throw new InvalidOperationException("Browser bridge checks failed for " + string.Join(", ", failed.Distinct()));
        Console.WriteLine("Verified browser handshake, meeting details, reconnection, tab closure and process isolation.");
    }

    private static byte[] Frame<T>(T message)
    {
        byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(message, JsonSerializerOptions.Web);
        byte[] length = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(length, bytes.Length);
        return [.. length, .. bytes];
    }
}
