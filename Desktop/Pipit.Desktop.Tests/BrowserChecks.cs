using System.Text.Json;
using Pipit.Capture;
using Pipit.Engine;

internal static class BrowserChecks
{
    public static void Run()
    {
        var browser = new ActiveCall("browser", "Chrome", 11, true);
        var adapter = new BrowserSignals();
        var now = DateTimeOffset.FromUnixTimeSeconds(1800000000);
        var message = JsonSerializer.Deserialize<SensorEvent>("""
            {"type":"state","provider":"meet","tabId":24,"sentAt":1800000000000,"state":"in_call",
             "url":"https://meet.google.com/abc-abcd-abc","otherAudibleTabs":1,
             "people":[{"id":"x","isSelf":true,"name":"Local"},{"id":"y","name":"Remote","isSelf":false}],
             "activeSpeaker":"y"}
            """, JsonSerializerOptions.Web)!;
        if (!adapter.Observe(browser, message, now)) throw new Exception("Missed the call.");
        var call = adapter.Current(now).Single();
        if (!call.Names.SequenceEqual(["Remote"]) || call.ActiveSpeaker != "Remote" || !call.OtherAudio)
            throw new Exception("Lost the speaker or second-tab warning.");
        var consecutive = new BrowserSignals();
        consecutive.Observe(browser, message with { MeetingId = "one" }, now);
        var first = consecutive.Current(now).Single();
        consecutive.Observe(browser, message with { MeetingId = "two", People = [] }, now);
        var second = consecutive.Current(now).Single();
        if (first.Key == second.Key || second.Names.Length != 0) throw new Exception("Different calls share tab identity.");
        var ambiguous = new BrowserSignals();
        ambiguous.Observe(browser, message with { People = [new("y","First",false), new("y","Second",false)] }, now);
        if (ambiguous.Current(now).Single().ActiveSpeaker != null) throw new Exception("Ambiguous identity.");
        if (adapter.Observe(browser, message with { Url = "https://meet.google.com.example.org" }, now))
            throw new Exception("Accepted the wrong site.");
        adapter.Observe(browser, message with { State = "ended", SentAt = message.SentAt - 1 }, now);
        adapter.Observe(browser, message with { State = "browsing", TabId = 90 }, now);
        if (adapter.Current(now).Count != 1) throw new Exception("Stale or unrelated event stopped a call.");
        adapter.Observe(browser, message with { Type = "tab_removed" }, now);
        if (adapter.Current(now).Count > 0) throw new Exception("Missed tab close.");
        var policy = new CallPolicy();
        policy.Suppress(call.Key);
        if (policy.Candidate([call], now) != null) throw new Exception("Manual stop didn't stick.");
        policy.Candidate([], now);
        policy.Candidate([], now.AddSeconds(12));
        if (policy.Candidate([call], now.AddSeconds(15)) == null) throw new Exception("Ignored the next call.");
        if (policy.ShouldEnd(false, now) || policy.ShouldEnd(true, now.AddSeconds(7)) ||
            policy.ShouldEnd(false, now.AddSeconds(10)) || !policy.ShouldEnd(false, now.AddSeconds(20)))
            throw new Exception("Reconnect grace period is wrong.");
        Console.WriteLine("Verified browser events, call isolation, manual stop and reconnect grace.");
    }
}
