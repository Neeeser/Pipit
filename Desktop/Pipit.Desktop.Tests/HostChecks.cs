using System.Buffers.Binary;
using System.Text.Json;
using Pipit.Engine;

internal static class HostChecks
{
    private const string Origin = "chrome-extension://lcgklngllaakialhbekpihnjlciiijoc/";
    private const string Firefox = "sensor@pipit.app";
    private const string FileName = "com.pipit.sensor.json";

    private static void Require(bool success, string message)
    {
        if (!success) throw new InvalidOperationException(message);
    }

    public static async Task Run(string root)
    {
        var firefox = Path.Combine(root, "profile with spaces", FileName);
        Require(BrowserHost.IsNativeInvocation([Origin, "--parent-window=0"]) &&
                BrowserHost.IsNativeInvocation([Origin.TrimEnd('/'), "--parent-window=123"]) &&
                BrowserHost.IsNativeInvocation([firefox, Firefox]), "Missed a browser launch.");
        Require(!BrowserHost.IsNativeInvocation([]) && !BrowserHost.IsNativeInvocation([Origin + "other"]) &&
                !BrowserHost.IsNativeInvocation([firefox + ".old", Firefox]) &&
                !BrowserHost.IsNativeInvocation([firefox, Firefox + ".other"]),
            "An unknown extension was accepted.");
        foreach (int count in new[] { -1, 0, 1048577 })
        {
            var header = new byte[4];
            BinaryPrimitives.WriteInt32LittleEndian(header, count);
            try
            {
                await BrowserHost.ReadFrame(new MemoryStream(header), default);
                throw new InvalidOperationException("Accepted a frame with an invalid length.");
            }
            catch (InvalidDataException) { }
        }
        List<string> problems = [];
        Registration(root, problems);
        await IdleRelay(problems);
        Require(problems.Count == 0, string.Join(" ", problems));
        Console.WriteLine("Verified browser launch arguments, registrations, binary frames and relay lifetime.");
    }

    private static void Registration(string root, List<string> problems)
    {
        Dictionary<string, string> keys = [];
        var profile = new Profile(Path.Combine(root, "synthetic browser profile"));
        void Change(string key, string manifest, bool enable)
        {
            if (enable) keys[key] = manifest;
            else keys.Remove(key);
        }
        BrowserHost.RegisterWindows(profile, true, Change);
        const string suffix = @"\NativeMessagingHosts\com.pipit.sensor";
        string chrome = keys[@"Software\Google\Chrome" + suffix];
        string firefox = keys[@"Software\Mozilla" + suffix];
        Require(keys[@"Software\Microsoft\Edge" + suffix] == chrome && chrome != firefox,
            "Edge must use the Chromium extension ID.");
        foreach (string file in new[] { chrome, firefox })
        {
            using var manifest = JsonDocument.Parse(File.ReadAllBytes(file));
            var data = manifest.RootElement;
            var allowed = data.GetProperty(file == chrome ? "allowed_origins" : "allowed_extensions");
            Require(data.GetProperty("name").GetString() == "com.pipit.sensor" &&
                    data.GetProperty("type").GetString() == "stdio" &&
                    data.GetProperty("path").GetString() == Environment.ProcessPath &&
                    allowed.EnumerateArray().Single().GetString() == (file == chrome ? Origin : Firefox),
                "The browser manifest points to the wrong program or extension.");
        }
        File.WriteAllText(firefox, JsonSerializer.Serialize(new { name = "com.pipit.sensor", path = Path.Join(root, "another copy") }));
        BrowserHost.RegisterWindows(profile, false, Change);
        if (keys.Count != 1 || !keys.ContainsValue(firefox) || !File.Exists(firefox))
            problems.Add("Turning detection off unregistered a different copy of Pipit.");
        if (File.Exists(chrome)) problems.Add("The previous browser manifest was left behind.");
    }

    private sealed class IdleBrowser(byte[] frames, CancellationToken timeout) : MemoryStream(frames)
    {
        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
        {
            if (Position < Length) return await base.ReadAsync(buffer, ct);
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, timeout);
            await Task.Delay(Timeout.InfiniteTimeSpan, linked.Token);
            return 0;
        }
    }

    private static byte[] Frame(byte[] bytes)
    {
        var header = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(header, bytes.Length);
        return [.. header, .. bytes];
    }

    private static async Task IdleRelay(List<string> problems)
    {
        long sentAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var hello = JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", protocol = 2, sentAt });
        var state = JsonSerializer.SerializeToUtf8Bytes(new { type = "state", title = "Résumé", tabId = 1, sentAt });
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        using var stopped = new CancellationTokenSource();
        using var input = new IdleBrowser([.. Frame(hello), .. Frame(state)], timeout.Token);
        using var output = new MemoryStream();
        List<byte[]> received = [];
        Task<bool> Forward(byte[] bytes, CancellationToken ct)
        {
            received.Add(bytes);
            if (received.Count == 3) stopped.Cancel();
            return Task.FromResult(true);
        }
        await BrowserHost.RelayAsync(input, output, Forward, TimeSpan.FromMilliseconds(40), stopped.Token);
        if (timeout.IsCancellationRequested || received.Count != 3)
        {
            problems.Add("The idle browser lost contact with Pipit or kept the app open after quitting.");
            return;
        }
        Require(received[0].SequenceEqual(hello) && received[1].SequenceEqual(state), "Browser frames changed in transit.");
        using var ping = JsonDocument.Parse(received[2]);
        Require(ping.RootElement.GetProperty("type").GetString() == "hello" &&
                ping.RootElement.GetProperty("protocol").GetInt32() == 2 &&
                ping.RootElement.GetProperty("sentAt").GetInt64() >= sentAt &&
                !ping.RootElement.TryGetProperty("title", out _), "An idle relay replayed a previous meeting.");
        output.Position = 0;
        using var reply = JsonDocument.Parse(await BrowserHost.ReadFrame(output, timeout.Token));
        Require(reply.RootElement.GetProperty("type").GetString() == "ack" &&
                reply.RootElement.GetProperty("connected").GetBoolean() && output.Position == output.Length,
            "Expected just one acknowledgement for the extension.");
    }
}
