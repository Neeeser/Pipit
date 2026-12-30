using System.ComponentModel;
using System.Diagnostics;

namespace Pipit.Capture;

internal readonly record struct AppProcess(int Id, int Parent, string Name);

public static partial class CallDetector
{
    private sealed record App(string Provider, string Name);
    private static App? Identify(string executable) => executable.ToLowerInvariant() switch
    {
        "teams" or "ms-teams" or "msteams" or "teams-for-linux" => new("teams", "Microsoft Teams"),
        "zoom" or "zoom.us" => new("zoom", "Zoom"),
        "slack" => new("slack", "Slack"),
        "discord" or "discordptb" or "discordcanary" => new("discord", "Discord"),
        "chrome" or "google-chrome" or "google-chrome-stable" => new("browser", "Chrome"),
        "chromium" or "chromium-browser" => new("browser", "Chromium"),
        "firefox" or "firefox-bin" => new("browser", "Firefox"),
        "msedge" or "microsoft-edge" => new("browser", "Microsoft Edge"),
        "brave" or "brave-browser" => new("browser", "Brave"),
        "vivaldi" or "vivaldi-bin" => new("browser", "Vivaldi"),
        "opera" => new("browser", "Opera"),
        "arc" => new("browser", "Arc"),
        _ => null
    };

    public static partial Task<IReadOnlyList<ActiveCall>> ScanAsync(CancellationToken cancellationToken) =>
        Task.Run(async () =>
        {
            if (OperatingSystem.IsWindows())
            {
                var processes = WindowsProcesses.Snapshot();
                var inputs = WindowsProcesses.ActiveSessions(InputKind.Microphone, cancellationToken);
                if (inputs.Count == 0) return Array.Empty<ActiveCall>() as IReadOnlyList<ActiveCall>;
                var outputs = WindowsProcesses.ActiveSessions(InputKind.System, cancellationToken);
                return Resolve(processes, inputs.Keys, outputs.Keys).Select(WithMeetingTitle).ToArray();
            }
            if (OperatingSystem.IsLinux())
                return await LinuxAudioInputFactory.ScanAsync(cancellationToken).ConfigureAwait(false);
            return Array.Empty<ActiveCall>();
        }, cancellationToken);

    public static partial Task<IReadOnlyList<AudioApplication>> OutputApplicationsAsync(CancellationToken cancellationToken) =>
        Task.Run(async () =>
        {
            if (OperatingSystem.IsWindows())
            {
                var apps = WindowsProcesses.Snapshot();
                var outputs = WindowsProcesses.ActiveSessions(InputKind.System, cancellationToken);
                return OutputApplications(apps, outputs.Keys);
            }
            if (OperatingSystem.IsLinux())
                return await LinuxAudioInputFactory.OutputApplicationsAsync(cancellationToken).ConfigureAwait(false);
            return Array.Empty<AudioApplication>();
        }, cancellationToken);

    internal static IReadOnlyList<AudioApplication> OutputApplications(IReadOnlyDictionary<int, AppProcess> processes,
        IEnumerable<int> outputIds, Func<int, DateTime?>? started = null)
    {
        started ??= id => StartedUtc(id, processes[id].Name);
        Dictionary<int, AudioApplication> apps = [];
        foreach (int source in outputIds)
        {
            if (!processes.TryGetValue(source, out var app)) continue;
            var owner = Owner(processes, source);
            int id = owner?.ProcessId ?? source;
            if (id <= 0 || apps.ContainsKey(id)) continue;
            string label = owner?.AppName ?? app.Name.Trim();
            if (label.Length == 0 || label.Any(char.IsControl) || started(id) is not { } created) continue;
            apps.Add(id, new AudioApplication(label, id, created));
        }
        return apps.Values.OrderBy(app => app.Name, StringComparer.OrdinalIgnoreCase).ThenBy(app => app.ProcessId).ToArray();
    }

    internal static DateTime? StartedUtc(int id, string? expectedName = null)
    {
        try
        {
            using var process = Process.GetProcessById(id);
            if (expectedName != null && !string.Equals(expectedName, process.ProcessName,
                OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal))
            {
                // Linux can truncate a long executable name in /proc/<pid>/stat.
                if (!OperatingSystem.IsLinux() || expectedName.Length != 15 ||
                    !process.ProcessName.StartsWith(expectedName, StringComparison.Ordinal)) return null;
            }
            return process.HasExited ? null : process.StartTime.ToUniversalTime();
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception
            or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            return null;
        }
    }

    internal static bool TargetClosed(int? processId, DateTime? started)
    {
        if (processId is not int id || started == null) return false;
        try
        {
            using var process = Process.GetProcessById(id);
            return process.HasExited || process.StartTime.ToUniversalTime() != started;
        }
        catch (ArgumentException) { return true; }
        catch (Exception ex) when (ex is InvalidOperationException or Win32Exception
            or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            // A temporary inability to inspect a running app is not proof that it exited.
            return false;
        }
    }

    public static partial ActiveCall? BrowserForHost(int hostProcessId)
    {
        if (hostProcessId <= 0) return null;
        var browser = OperatingSystem.IsWindows() ? BrowserParent(WindowsProcesses.Snapshot(), hostProcessId)
            : OperatingSystem.IsLinux() ? BrowserParent(LinuxAudioInputFactory.Snapshot(), hostProcessId) : null;
        if (browser == null || AppStart(browser) is not { } started) return null;
        return browser with { ProcessStartedUtc = started };
    }

    public static partial bool IsCurrentBrowser(ActiveCall app) =>
        app.IsBrowser && app.ProcessStartedUtc is { } started && AppStart(app) == started;

    private static DateTime? AppStart(ActiveCall app)
    {
        try
        {
            using var process = Process.GetProcessById(app.ProcessId);
            if (Identify(process.ProcessName) is not { } identity || identity.Name != app.AppName ||
                identity.Provider != (app.IsBrowser ? "browser" : app.Provider) || process.HasExited) return null;
            return process.StartTime.ToUniversalTime();
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception
            or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            return null;
        }
    }

    // Never copy the current browser tab or a private chat title into a meeting.
    private static ActiveCall WithMeetingTitle(ActiveCall call)
    {
        if (call.Provider is not ("teams" or "zoom")) return call;
        try
        {
            using var process = Process.GetProcessById(call.ProcessId);
            if (process.StartTime.ToUniversalTime() != call.ProcessStartedUtc || process.HasExited) return call;
            return call with { WindowTitle = MeetingTitle(call.Provider, process.MainWindowTitle.Trim()) };
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception)
        {
            // An app can disappear between polling the audio session and reading its window.
        }
        return call;
    }

    internal static string? MeetingTitle(string provider, string title)
    {
        if (title.Length is 0 or > 300 || title.Any(char.IsControl)) return null;
        // Other windows in the same app can contain private chat or account details.
        var parts = title.Split(" | ", StringSplitOptions.TrimEntries);
        string? name = (provider, parts) switch
        {
            ("teams", ["Meet" or "Meeting" or "Call", var topic, "Microsoft Teams"]) => topic,
            ("zoom", [var topic, "Zoom Meeting"]) => topic,
            _ => null
        };
        return string.IsNullOrWhiteSpace(name) || name.Contains('@') ? null : name;
    }

    internal static int? OutputStream(IReadOnlyDictionary<int, AppProcess> processes,
        IReadOnlyDictionary<int, int> streams, int target)
    {
        var matches = streams.Where(pair => pair.Value == target || Owner(processes, pair.Value)?.ProcessId == target)
            .Take(2).ToArray();
        return matches.Length == 1 ? matches[0].Key : null;
    }

    internal static string? MicrophoneDevice(IReadOnlyDictionary<int, AppProcess> processes,
        IReadOnlyDictionary<int, string?> inputs, int target)
    {
        var devices = inputs.Where(pair => pair.Key == target || Owner(processes, pair.Key)?.ProcessId == target)
            .Select(pair => pair.Value).Distinct().ToArray();
        return devices.Length == 1 ? devices[0] : null;
    }

    internal static ActiveCall? BrowserParent(IReadOnlyDictionary<int, AppProcess> processes, int hostId,
        Func<AppProcess, int, bool>? verify = null)
    {
        if (!processes.TryGetValue(hostId, out var host) ||
            !processes.TryGetValue(host.Parent, out var parent)) return null;
        verify ??= VerifyParent;
        int child = hostId;
        // Some managed Chromium installs launch native messaging via the command interpreter.
        if (parent.Name.Equals("cmd", StringComparison.OrdinalIgnoreCase))
        {
            if (!verify(parent, child)) return null;
            child = parent.Id;
            if (!processes.TryGetValue(parent.Parent, out parent)) return null;
        }
        if (Identify(parent.Name)?.Provider != "browser" || !verify(parent, child)) return null;
        var owner = Owner(processes, parent.Id);
        if (owner != null && owner.ProcessId != parent.Id && !verify(processes[owner.ProcessId], parent.Id))
            return null;
        return owner;
    }

    private static bool VerifyParent(AppProcess parent, int childId)
    {
        // The browser host receives meeting names, so reject reused PIDs and
        // unrelated programs with browser-like names before accepting a message.
        try
        {
            using var browser = Process.GetProcessById(parent.Id);
            using var child = Process.GetProcessById(childId);
            if (browser.StartTime > child.StartTime) return false;
            if (OperatingSystem.IsWindows() && browser.MainModule?.FileName is { } path)
            {
                if (!Path.GetFileName(path).Equals(parent.Name + ".exe", StringComparison.OrdinalIgnoreCase))
                    return false;
                if (parent.Name.Equals("cmd", StringComparison.OrdinalIgnoreCase))
                    return From(path, Environment.SpecialFolder.System) || From(path, Environment.SpecialFolder.SystemX86);
                if (From(path, Environment.SpecialFolder.ProgramFiles) || From(path, Environment.SpecialFolder.ProgramFilesX86))
                    return true;
                // Per-user installations live under a vendor-specific folder.
                string? vendor = parent.Name.ToLowerInvariant() switch
                {
                    "chrome" => "Google",
                    "msedge" => "Microsoft",
                    "firefox" => "Mozilla Firefox",
                    "brave" => "BraveSoftware",
                    "vivaldi" => "Vivaldi",
                    "chromium" => "Chromium",
                    "opera" => @"Programs\Opera",
                    _ => null
                };
                return vendor != null && From(path, Environment.SpecialFolder.LocalApplicationData, vendor);
            }
            if (OperatingSystem.IsLinux() && File.ResolveLinkTarget($"/proc/{parent.Id}/exe", true) is { } binary)
            {
                var pathName = binary.FullName;
                return Identify(binary.Name) == Identify(parent.Name) &&
                    (pathName.StartsWith("/usr/", StringComparison.Ordinal) ||
                     pathName.StartsWith("/opt/", StringComparison.Ordinal) ||
                     pathName.StartsWith("/snap/", StringComparison.Ordinal) ||
                     pathName.StartsWith("/app/", StringComparison.Ordinal));
            }
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception
            or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            // The browser may have exited or be running in a different sandbox.
        }
        return false;

        static bool From(string path, Environment.SpecialFolder directory, string vendor = "")
        {
            string root = Environment.GetFolderPath(directory);
            return root.Length != 0 && path.StartsWith(Path.Combine(root, vendor) + Path.DirectorySeparatorChar,
                StringComparison.OrdinalIgnoreCase);
        }
    }

    internal static IReadOnlyList<ActiveCall> Resolve(IReadOnlyDictionary<int, AppProcess> processes,
        IEnumerable<int> inputIds, IEnumerable<int> outputIds, Func<ActiveCall, DateTime?>? started = null)
    {
        started ??= AppStart;
        var playing = outputIds.Select(id => Owner(processes, id)?.ProcessId).OfType<int>().ToHashSet();
        return inputIds.Select(id => Owner(processes, id)).OfType<ActiveCall>()
            .Where(call => call.IsBrowser || playing.Contains(call.ProcessId))
            .DistinctBy(call => call.ProcessId)
            .Select(call => call with { ProcessStartedUtc = started(call) })
            .Where(call => call.ProcessStartedUtc.HasValue)
            .OrderBy(call => call.IsBrowser).ThenBy(call => call.ProcessId).ToArray();
    }

    internal static ActiveCall? Owner(IReadOnlyDictionary<int, AppProcess> processes, int id)
    {
        // Teams may use WebView2, and Electron apps may use different helpers for
        // input and output. Match their common app, never the entire WebView runtime.
        App? app = null;
        int root = 0;
        for (int depth = 0; depth < 32 && id > 0 && processes.TryGetValue(id, out var process); depth++)
        {
            var identified = Identify(process.Name);
            if (identified is null)
            {
                if (app is not null ||
                    process.Name.ToLowerInvariant() is not ("msedgewebview2" or "cpthost" or "ztscoder" or "zoomhost"
                        or "utility process" or "web content" or "isolated web co" or "audioipc server"))
                    break;
            }
            else
            {
                if (app is not null && app != identified) break;
                app = identified;
                root = id;
            }
            if (id == process.Parent) break;
            id = process.Parent;
        }
        return app is null ? null : new ActiveCall(app.Provider, app.Name, root, app.Provider == "browser");
    }
}
