using System.Diagnostics;
using System.Runtime.Versioning;
using System.Text.Json;

namespace Pipit.Capture;

/// Application recording pairs the selected stream with the monitor of its own
/// output device. Only a manual all-app recording can use an unfiltered monitor.
[SupportedOSPlatform("linux")]
internal sealed class LinuxAudioInputFactory(CaptureRequest request) : IAudioInputFactory
{
    private const string Control = "/usr/bin/pactl";
    private const string Record = "/usr/bin/parec";
    private readonly DateTime? started = request.ProcessStartedUtc ??
        (request.ProcessId is int id ? StartedUtc(id) : null);
    public bool TargetClosed => CallDetector.TargetClosed(request.ProcessId, started);

    private static DateTime StartedUtc(int processId)
    {
        using var app = Process.GetProcessById(processId);
        return app.StartTime.ToUniversalTime();
    }

    private readonly record struct Monitor(int Stream, string Source);

    private async Task<Monitor> TargetStreamAsync(int target, CancellationToken token)
    {
        Dictionary<int, int> sinks = [];
        var streams = await StreamsAsync("sink-inputs", token, sinks).ConfigureAwait(false);
        if (CallDetector.OutputStream(Snapshot(), streams, target) is not int stream ||
            !sinks.TryGetValue(stream, out int sink))
            throw new InvalidOperationException(
                "Pipit couldn’t identify a single call. Play the call audio and close other audio in the same app.");
        string source = await ReadListAsync("sinks", items =>
        {
            foreach (var item in items.EnumerateArray())
            {
                if (item.TryGetProperty("index", out var index) && index.TryGetInt32(out int id) && id == sink &&
                    item.TryGetProperty("monitor_source", out var monitor) && monitor.ValueKind == JsonValueKind.String &&
                    monitor.GetString() is { Length: > 0 } name && !name.StartsWith('@') && !name.Any(char.IsControl))
                    return name;
            }
            throw new IOException("Pipit couldn’t find the call’s audio device. Check the output device and try again.");
        }, token).ConfigureAwait(false);
        if (StartedUtc(target) != started)
            throw new InvalidOperationException("The call app closed. Start a new recording when it reopens.");
        return new Monitor(stream, source);
    }

    internal static Dictionary<int, AppProcess> Snapshot()
    {
        Dictionary<int, AppProcess> result = [];
        foreach (var directory in Directory.EnumerateDirectories("/proc"))
        {
            if (!int.TryParse(Path.GetFileName(directory), out var id)) continue;
            try
            {
                var line = File.ReadAllText(Path.Combine(directory, "stat"));
                int start = line.IndexOf('('), end = line.LastIndexOf(')');
                if (start < 0 || end <= start || end + 4 >= line.Length) continue;
                var parent = line.AsSpan(end + 4);
                int space = parent.IndexOf(' ');
                if (space > 0 && int.TryParse(parent[..space], out int parentId))
                    result[id] = new(id, parentId, line[(start + 1)..end]);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                // A process may have exited or belong to another user.
            }
        }
        return result;
    }

    internal static async Task<IReadOnlyList<AudioApplication>> OutputApplicationsAsync(CancellationToken token)
    {
        if (!File.Exists(Control)) return [];
        var outputs = await StreamsAsync("sink-inputs", token).ConfigureAwait(false);
        return CallDetector.OutputApplications(Snapshot(), outputs.Values);
    }

    internal static async Task<IReadOnlyList<ActiveCall>> ScanAsync(CancellationToken token)
    {
        if (!File.Exists(Control)) return [];
        var inputs = await StreamsAsync("source-outputs", token).ConfigureAwait(false);
        if (inputs.Count == 0) return [];
        var outputs = await StreamsAsync("sink-inputs", token).ConfigureAwait(false);
        return CallDetector.Resolve(Snapshot(), inputs.Values, outputs.Values);
    }

    private static async Task<T> ReadListAsync<T>(string group, Func<JsonElement, T> parse, CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(3));
        using var process = Launch(Control, ["--format=json", "list", group]);
        try
        {
            using var json = await JsonDocument.ParseAsync(process.StandardOutput.BaseStream,
                cancellationToken: timeout.Token).ConfigureAwait(false);
            await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false);
            if (process.ExitCode != 0) throw new IOException("Check that PipeWire is running and try again.");
            return parse(json.RootElement);
        }
        finally { Stop(process); }
    }

    private static Task<Dictionary<int, int>> StreamsAsync(string group, CancellationToken token,
        Dictionary<int, int>? sinks = null) =>
        ReadListAsync(group, items =>
        {
            Dictionary<int, int> result = [];
            foreach (var stream in items.EnumerateArray())
            {
                if (stream.TryGetProperty("corked", out var paused) && paused.ValueKind == JsonValueKind.True) continue;
                if (stream.TryGetProperty("index", out var index) && index.TryGetInt32(out var item) &&
                    stream.TryGetProperty("properties", out var properties) &&
                    properties.TryGetProperty("application.process.id", out var id) &&
                    int.TryParse(id.ToString(), out int pid) && pid > 0 && pid != Environment.ProcessId)
                {
                    result[item] = pid;
                    if (sinks != null && stream.TryGetProperty("sink", out var sink) && sink.TryGetInt32(out int idNumber))
                        sinks[item] = idNumber;
                }
            }
            return result;
        }, token);

    private static Process Launch(string command, string[] arguments)
    {
        var start = new ProcessStartInfo(command)
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        foreach (string argument in arguments) start.ArgumentList.Add(argument);
        var process = Process.Start(start) ?? throw new IOException("Pipit couldn't start the audio service.");
        process.BeginErrorReadLine();
        return process;
    }

    private static void Stop(Process process)
    {
        try { if (!process.HasExited) process.Kill(); }
        catch (InvalidOperationException) { /* Already stopped. */ }
    }

    public async Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken cancellationToken)
    {
        if (TargetClosed) throw new InvalidOperationException("The selected app closed. Choose an app again.");
        if (!File.Exists(Control) || !File.Exists(Record))
            throw new PlatformNotSupportedException("Install the PulseAudio utilities pactl and parec to record with PipeWire.");
        string[] args = ["--raw", "--format=s16le", "--channels=1", "--rate=16000", "--latency-msec=40",
            "--client-name=Pipit", "--stream-name=Pipit"];
        Monitor? stream = null;
        if (kind == InputKind.System)
        {
            if (request.ProcessId is int target)
            {
                stream = await TargetStreamAsync(target, cancellationToken).ConfigureAwait(false);
                args = [.. args, $"--device={stream.Value.Source}", $"--monitor-stream={stream.Value.Stream}",
                    "--property=node.dont-fallback=true",
                    "--property=node.dont-reconnect=true"];
            }
            else args = [.. args, "--device=@DEFAULT_MONITOR@"];
        }
        var process = Launch(Record, args);
        try
        {
            await Task.Delay(100, cancellationToken).ConfigureAwait(false);
            if (process.HasExited) throw new IOException("Pipit couldn't open audio. Check PipeWire and try again.");
            // Stream numbers can change while parec is starting. Verify ownership again
            // before passing even the first buffer to the recorder.
            if (stream != null && request.ProcessId is int id &&
                await TargetStreamAsync(id, cancellationToken).ConfigureAwait(false) != stream)
                throw new IOException("The call app changed audio devices. Try recording again.");
            return new LinuxAudioInput(process, kind, receive);
        }
        catch
        {
            Stop(process);
            process.Dispose();
            throw;
        }
    }

    private sealed class LinuxAudioInput : IAudioInput
    {
        private readonly Process process;
        private readonly Task reader;
        public bool Running => !process.HasExited && !reader.IsCompleted;

        public LinuxAudioInput(Process process, InputKind kind, Action<AudioPacket> receive)
        {
            this.process = process;
            reader = ReadAsync(kind, receive);
        }

        private async Task ReadAsync(InputKind kind, Action<AudioPacket> receive)
        {
            var buffer = new byte[640];
            long next = 0;
            const long window = 20 * TimeSpan.TicksPerMillisecond;
            try
            {
                while (true)
                {
                    await process.StandardOutput.BaseStream.ReadExactlyAsync(buffer).ConfigureAwait(false);
                    long stamp = RecordingClock.Now - window;
                    bool gap = next > 0 && Math.Abs(stamp - next) > window * 4;
                    if (next == 0 || gap) next = stamp;
                    receive(AudioPacket.Copy(kind, next, buffer, gap));
                    next += window;
                }
            }
            catch (IOException) { /* EOF or a disconnected device. The recorder will retry. */ }
        }

        public async ValueTask DisposeAsync()
        {
            try
            {
                Stop(process);
                await reader.ConfigureAwait(false);
                await process.WaitForExitAsync().ConfigureAwait(false);
            }
            finally { process.Dispose(); }
        }
    }
}
