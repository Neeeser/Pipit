using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.Json;

namespace Pipit.Capture.Tests;

/// A private PulseAudio server with no hardware modules. One monitor
/// substitutes for the microphone, the others simulate two output devices.
[SupportedOSPlatform("linux")]
internal static class LinuxProbe
{
    private const int Room = 430;
    private const int Call = 740;
    private const int Other = 1210;
    private const int Headset = 1910;

    private static Process Launch(string command, params string[] arguments)
    {
        var start = new ProcessStartInfo(command) { UseShellExecute = false, RedirectStandardOutput = true };
        foreach (string argument in arguments) start.ArgumentList.Add(argument);
        return Process.Start(start) ?? throw new InvalidOperationException($"Could not run {command}.");
    }

    private static Process Tone(string directory, string sink, int frequency)
    {
        var path = Path.Combine(directory, $"{frequency}.pcm");
        var block = new short[WaveTrack.Rate / 10];
        for (int i = 0; i < block.Length; i++)
            block[i] = (short)(5000 * Math.Sin(2 * Math.PI * frequency * i / WaveTrack.Rate));
        using (var output = File.Create(path))
            for (int i = 0; i < 400; i++) output.Write(MemoryMarshal.AsBytes(block.AsSpan()));
        return Launch("/usr/bin/pacat", "--playback", "--raw", "--format=s16le", "--rate=16000", "--channels=1",
            "--latency-msec=50", $"--device={sink}", path);
    }

    public static async Task RunAsync(string directory)
    {
        if (Directory.Exists("/dev/snd") || !OperatingSystem.IsLinux())
            throw new InvalidOperationException("Run the synthetic check in a disposable Linux guest without audio devices.");
        File.SetUnixFileMode(directory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        var socket = Path.Combine(directory, "native");
        Environment.SetEnvironmentVariable("HOME", directory);
        Environment.SetEnvironmentVariable("XDG_RUNTIME_DIR", directory);
        Environment.SetEnvironmentVariable("PULSE_RUNTIME_PATH", directory);
        Environment.SetEnvironmentVariable("PULSE_STATE_PATH", directory);
        Environment.SetEnvironmentVariable("PULSE_COOKIE", Path.Combine(directory, "cookie"));
        Environment.SetEnvironmentVariable("PULSE_SERVER", "unix:" + socket);
        Environment.SetEnvironmentVariable("PULSE_SINK", "call");
        Environment.SetEnvironmentVariable("PULSE_SOURCE", "room.monitor");
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var token = timeout.Token;
        var server = Launch("/usr/bin/pulseaudio", "-n", "--daemonize=no", "--use-pid-file=no", "--exit-idle-time=-1",
            "--disable-shm=yes", "--log-level=error", "--load=module-null-sink sink_name=call channels=1 rate=16000",
            "--load=module-null-sink sink_name=room channels=1 rate=16000",
            "--load=module-null-sink sink_name=headset channels=1 rate=16000", "--load=module-native-protocol-unix");
        List<Process> processes = [server];
        try
        {
            while (!File.Exists(socket))
            {
                if (server.HasExited) throw new InvalidOperationException("The isolated PulseAudio server exited.");
                await Task.Delay(50, token);
            }
            using (var inspect = Launch("/usr/bin/pactl", "--format=json", "list", "sources"))
            {
                using var json = await JsonDocument.ParseAsync(inspect.StandardOutput.BaseStream, cancellationToken: token);
                var sources = json.RootElement.EnumerateArray().Select(s => s.GetProperty("name").GetString()).Order();
                await inspect.WaitForExitAsync(token);
                if (inspect.ExitCode != 0 || !sources.SequenceEqual(["call.monitor", "headset.monitor", "room.monitor"]))
                    throw new InvalidOperationException("Expected only the synthetic monitors. Stopping before capture.");
            }
            var target = Tone(directory, "call", Call);
            processes.Add(target);
            processes.Add(Tone(directory, "call", Other));
            processes.Add(Tone(directory, "room", Room));
            var headset = Tone(directory, "headset", Headset);
            processes.Add(headset);
            await Task.Delay(600, token);
            var apps = await CallDetector.OutputApplicationsAsync(token);
            var selected = apps.SingleOrDefault(app => app.ProcessId == target.Id)
                ?? throw new InvalidOperationException("The output picker missed the test process.");
            var alternate = apps.Single(app => app.ProcessId == headset.Id);
            if (apps.Count != 4 || (await CallDetector.ScanAsync(token)).Count != 0)
                throw new InvalidOperationException("Unexpected call detection with only the four test tones.");
            Console.WriteLine("Found four synthetic output processes and no calls.");
            var stale = new CaptureRequest(Path.Combine(directory, "stale"), CaptureMode.Application,
                selected.ProcessId, selected.StartedUtc.AddSeconds(-1));
            try
            {
                await using var invalid = await AudioRecorder.StartAsync(stale, token);
                throw new InvalidDataException("A reused process ID passed the identity check.");
            }
            catch (InvalidOperationException) when (!Directory.Exists(stale.Directory)) { }
            CaptureRequest[] requests =
            [
                new(Path.Combine(directory, "AllApplications"), CaptureMode.AllApplications),
                new(Path.Combine(directory, "MicrophoneOnly"), CaptureMode.MicrophoneOnly),
                new(Path.Combine(directory, "Application"), CaptureMode.Application, selected.ProcessId, selected.StartedUtc),
                new(Path.Combine(directory, "Headset"), CaptureMode.Application, alternate.ProcessId, alternate.StartedUtc)
            ];
            foreach (var request in requests)
            {
                var folder = request.Directory;
                await using var recording = await AudioRecorder.StartAsync(request, token);
                await Task.Delay(2400, token);
                if (request.ProcessId == target.Id)
                {
                    target.Kill();
                    await target.WaitForExitAsync(token);
                    // When the selected app closes, the other stream must stay out of the track.
                    for (int attempt = 0; attempt < 30 && !recording.Status.TargetClosed; attempt++)
                        await Task.Delay(50, token);
                    if (!recording.Status.TargetClosed)
                        throw new InvalidOperationException("Capture continued after the selected app closed.");
                }
                if (request.ProcessId == headset.Id)
                {
                    await MoveSyntheticStream(headset.Id, token);
                    await Task.Delay(3500, token);
                }
                await recording.StopAsync();
                if (recording.Status.Failed) throw new InvalidOperationException("Recording failed.");
                int frames = Verify(folder, "mic.wav", [Room]);
                if (request.Mode != CaptureMode.MicrophoneOnly)
                {
                    int[] expected = request.Mode == CaptureMode.AllApplications ? [Call, Other]
                        : request.ProcessId == alternate.ProcessId ? [Headset] : [Call];
                    int remote = Verify(folder, "system.wav", expected);
                    if (frames != remote) throw new InvalidOperationException("The two recording tracks have different lengths.");
                    if (request.ProcessId == headset.Id) Verify(folder, "system.wav", [Headset], finalSecond: true);
                }
                else if (File.Exists(Path.Combine(folder, "system.wav")))
                    throw new InvalidOperationException("Microphone-only recording created a system track.");
            }
            Console.WriteLine("Linux isolated the selected app and the synthetic microphone.");
        }
        finally
        {
            foreach (var process in processes.AsEnumerable().Reverse())
            {
                if (!process.HasExited) process.Kill();
                await process.WaitForExitAsync();
                process.Dispose();
            }
        }
    }

    private static async Task MoveSyntheticStream(int pid, CancellationToken token)
    {
        using var list = Launch("/usr/bin/pactl", "--format=json", "list", "sink-inputs");
        using var json = await JsonDocument.ParseAsync(list.StandardOutput.BaseStream, cancellationToken: token);
        await list.WaitForExitAsync(token);
        var stream = json.RootElement.EnumerateArray().Single(item =>
            int.Parse(item.GetProperty("properties").GetProperty("application.process.id").ToString()) == pid);
        using var move = Launch("/usr/bin/pactl", "move-sink-input", stream.GetProperty("index").ToString(), "call");
        await move.WaitForExitAsync(token);
        if (move.ExitCode != 0) throw new InvalidOperationException("Could not move the generated tone between null sinks.");
    }

    private static int Verify(string folder, string file, int[] expected, bool finalSecond = false)
    {
        var data = File.ReadAllBytes(Path.Combine(folder, file));
        var samples = MemoryMarshal.Cast<byte, short>(data.AsSpan(WaveTrack.HeaderLength));
        if (finalSecond) samples = samples[^WaveTrack.Rate..];
        var levels = new Dictionary<int, double>();
        foreach (var frequency in new[] { Room, Call, Other, Headset })
            levels[frequency] = ProbeTone.Level(samples, frequency);
        Console.WriteLine($"{Path.GetFileName(folder)} {file}, {samples.Length / (double)WaveTrack.Rate:F2} s. " +
            $"Room {levels[Room]:F5}, call {levels[Call]:F5}, other app {levels[Other]:F5}, headset {levels[Headset]:F5}.");
        if ((!finalSecond && samples.Length < 2 * WaveTrack.Rate) || levels.Any(level =>
            expected.Contains(level.Key) ? level.Value <= 0.01 : level.Value >= 0.003))
            throw new InvalidOperationException("A synthetic source is missing or leaked into another track.");
        return samples.Length;
    }
}
