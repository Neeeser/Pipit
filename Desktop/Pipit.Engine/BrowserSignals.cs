using System.Text.Json;
using Pipit.Capture;

namespace Pipit.Engine;

public sealed record Participant(string Id, string? Name, bool IsSelf);
public sealed record SensorEvent(string Type, long SentAt, int? TabId = null, string? State = null,
    string? Provider = null, string? Title = null, string? MeetingId = null, string? Url = null,
    string? ActiveSpeaker = null, Participant[]? People = null, string[]? Participants = null,
    int OtherAudibleTabs = 0, bool LeftCall = false, int Protocol = 0);

public sealed record Detected(string Key, string Source, ActiveCall App, string? Title, string[] Names,
    string? ActiveSpeaker = null, bool OtherAudio = false, bool Reconnecting = false)
{
    public static Detected Native(ActiveCall app) =>
        new($"app/{app.Provider}/{app.ProcessId}", SourceFor(app.Provider), app, app.WindowTitle, []);

    public static string SourceFor(string provider) => provider switch
    {
        "meet" => "google_meet", "slack" => "slack_huddle", "facetime" => "facetime",
        "teams" or "zoom" or "discord" => provider, _ => "generic_call"
    };
}

public sealed class BrowserSignals
{
    private sealed record Entry(long Sent, DateTimeOffset At, DateTime? Started, Detected? Call);
    private readonly Dictionary<(int Process, int Tab), Entry> entries = [];
    private readonly Lock gate = new();
    private DateTimeOffset lastReceived;
    public bool Connected { get { lock (gate) return DateTimeOffset.UtcNow - lastReceived < TimeSpan.FromMinutes(3); } }

    public void Clear()
    {
        lock (gate) { entries.Clear(); lastReceived = default; }
    }

    public bool Observe(ActiveCall app, SensorEvent message, DateTimeOffset now)
    {
        if (!app.IsBrowser || message.SentAt < now.ToUnixTimeMilliseconds() - 30000 ||
            message.SentAt > now.ToUnixTimeMilliseconds() + 5000) return false;
        lock (gate)
        {
            if (message.Type == "hello" && message.Protocol == 2)
            {
                lastReceived = now;
                return true;
            }
            if (message.TabId is not int tab || tab < 0 || message.Type is not ("state" or "tab_removed")) return false;
            // A page reporting that a call ended must match its provider just like a page starting one.
            // The browser itself sends tab_removed without a URL.
            string provider = message.Provider ?? "";
            if (message.Type == "state" && (!IsSite(provider, message.Url) ||
                message.State is not ("in_call" or "reconnecting" or "waiting" or "prejoin" or "ended" or "browsing")))
                return false;
            Prune(now);
            var key = (app.ProcessId, tab);
            entries.TryGetValue(key, out var old);
            if (old?.Started != app.ProcessStartedUtc) old = null;
            // Counting audible tabs delays state messages. A tab close wins a timestamp tie.
            if (old != null && (message.SentAt < old.Sent ||
                message.SentAt == old.Sent && old.Call == null && message.Type == "state")) return false;
            Detected? call = null;
            if (message.Type == "state" && !message.LeftCall && message.State is "in_call" or "reconnecting")
            {
                var meetingId = message.MeetingId is { Length: > 0 and <= 64 } id && !id.Any(char.IsControl) ? id : "";
                string identity = $"{app.ProcessId}/{app.ProcessStartedUtc?.Ticks}/{tab}/{provider}/{meetingId}";
                if (old?.Call?.Key != identity) old = null;
                bool reconnecting = message.State == "reconnecting";
                if (reconnecting && old?.Call == null) return false;
                var people = message.People ?? [];
                var names = people.Where(p => p is { IsSelf: false }).Select(p => p.Name)
                    .Concat(message.Participants ?? []).Where(n => !string.IsNullOrWhiteSpace(n))
                    .Select(n => n!.Trim()).Where(n => n.Length <= 160 && !n.Any(char.IsControl)).Distinct().Take(256).ToArray();
                var matches = people.Where(p => p != null && p.Id == message.ActiveSpeaker).Take(2).ToArray();
                string? speaker = !string.IsNullOrWhiteSpace(message.ActiveSpeaker) &&
                    matches is [{ IsSelf: false, Name: { } name }] && names.Contains(name.Trim()) ? name.Trim() : null;
                string? title = message.Title is { Length: > 0 and <= 512 } ? message.Title.Trim() : null;
                if (message.People == null && message.Participants == null) names = old?.Call?.Names ?? [];
                call = new Detected(identity, Detected.SourceFor(provider), app with { Provider = provider },
                    title ?? old?.Call?.Title, names,
                    speaker, message.OtherAudibleTabs > 0, reconnecting);
            }
            entries[key] = new(message.SentAt, now, app.ProcessStartedUtc, call);
            lastReceived = now;
            return true;
        }
    }

    public IReadOnlyList<Detected> Current(DateTimeOffset now)
    {
        lock (gate)
        {
            Prune(now);
            return entries.Values.Where(e => e.Call != null && now - e.At < TimeSpan.FromSeconds(14))
                .Select(e => e.Call!).ToArray();
        }
    }

    private void Prune(DateTimeOffset now)
    {
        foreach (var key in entries.Where(kv => now - kv.Value.At > TimeSpan.FromMinutes(1)).Select(kv => kv.Key).ToList())
            entries.Remove(key);
    }

    private sealed record Site(string Provider, string[] Matches);
    private static readonly Site[] Sites = LoadSites();
    private static Site[] LoadSites()
    {
        using var stream = typeof(BrowserSignals).Assembly.GetManifestResourceStream("Pipit.MeetingSites")!;
        return JsonSerializer.Deserialize<Site[]>(stream, JsonSerializerOptions.Web)!;
    }

    public static bool IsSite(string provider, string? url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != "https") return false;
        var site = Sites.FirstOrDefault(s => s.Provider == provider);
        return site != null && site.Matches.Any(pattern =>
        {
            string name = pattern["https://".Length..^2];
            return name.StartsWith("*.", StringComparison.Ordinal)
                ? uri.Host == name[2..] || uri.Host.EndsWith(name[1..], StringComparison.OrdinalIgnoreCase)
                : uri.Host.Equals(name, StringComparison.OrdinalIgnoreCase);
        });
    }
}

// A manual stop suppresses that call until it has actually gone away. Repeated browser
// heartbeats otherwise cause Pipit to restart it as soon as the stop button is pressed.
public sealed class CallPolicy
{
    private readonly Dictionary<string, DateTimeOffset?> ignored = [];
    private DateTimeOffset? stoppedManually;
    private DateTimeOffset? missing;
    public void Suppress(string key) => ignored[key] = null;
    public void SuppressCurrent(DateTimeOffset now) => stoppedManually = now;
    public void Reset() => missing = null;

    public Detected? Candidate(IReadOnlyList<Detected> signals, DateTimeOffset now)
    {
        if (stoppedManually is { } stopped)
        {
            // A manually chosen input may have several active calls. Take one fresh
            // snapshot rather than restarting any of them after an explicit stop.
            if (now - stopped < TimeSpan.FromSeconds(8))
                foreach (var call in signals) Suppress(call.Key);
            stoppedManually = null;
        }
        foreach (var key in ignored.Keys.ToArray())
        {
            if (signals.Any(c => c.Key == key)) ignored[key] = null;
            else
            {
                var absent = ignored[key] ?? now;
                if (now - absent >= TimeSpan.FromSeconds(8)) ignored.Remove(key);
                else ignored[key] = absent;
            }
        }
        return signals.FirstOrDefault(c => !ignored.ContainsKey(c.Key) && !c.Reconnecting);
    }

    public bool ShouldEnd(bool stillPresent, DateTimeOffset now)
    {
        if (stillPresent) missing = null;
        else missing ??= now;
        return missing.HasValue && now - missing >= TimeSpan.FromSeconds(8);
    }
}
