using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace Pipit.Capture.Tests;

/// Opt-in hardware check. The two quiet test tones play through the current output.
/// Record only the child generating the target tone. Never open a microphone.
[SupportedOSPlatform("windows10.0.22000")]
internal static class WindowsProbe
{
    private const int TargetHz = 740;
    private const int OtherHz = 1_210;

    private sealed class SilentInput : IAudioInput
    {
        public bool Running => true;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }

    private sealed class ProbeFactory(CaptureRequest request) : IAudioInputFactory
    {
        public bool TargetClosed => CallDetector.TargetClosed(request.ProcessId, request.ProcessStartedUtc);

        public Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken token)
        {
            if (kind == InputKind.Microphone) return Task.FromResult<IAudioInput>(new SilentInput());
            if (request.Mode != CaptureMode.Application || request.ProcessId is null or <= 0)
                throw new InvalidOperationException("The probe must target its own test process.");
            return new WindowsAudioInputFactory(request).OpenAsync(kind, receive, token);
        }
    }

    private static WasapiPlayer Play(int frequency)
    {
        var tone = new SignalGenerator(48_000, 2) { Type = SignalGeneratorType.Sin, Frequency = frequency, Gain = 0.008 };
        var player = new WasapiPlayerBuilder().WithSharedMode().Build();
        try
        {
            player.Init(tone.ToWaveProvider());
            player.Play();
            return player;
        }
        catch { player.Dispose(); throw; }
    }

    public static async Task PlayTargetAsync()
    {
        using var player = Play(TargetHz);
        Console.WriteLine("ready");
        await Task.WhenAny(Task.Run(Console.ReadLine), Task.Delay(TimeSpan.FromSeconds(12)));
        player.Stop();
    }

    public static async Task RunAsync(string directory)
    {
        Console.WriteLine("Playing two quiet tones. Only the child process will be recorded. The microphone stays closed.");
        var path = Environment.ProcessPath ?? throw new InvalidOperationException("Could not locate the probe.");
        var start = new ProcessStartInfo(path)
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true
        };
        if (Path.GetFileNameWithoutExtension(path).Equals("dotnet", StringComparison.OrdinalIgnoreCase))
            start.ArgumentList.Add(Environment.GetCommandLineArgs()[0]);
        start.ArgumentList.Add("--probe-tone");
        using var target = Process.Start(start) ?? throw new InvalidOperationException("Could not start the test tone.");
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            if (await target.StandardOutput.ReadLineAsync(timeout.Token) != "ready" || target.HasExited)
                throw new InvalidOperationException("The test tone failed to start. Check the sound output.");
            using var other = Play(OtherHz);
            var choices = await CallDetector.OutputApplicationsAsync(timeout.Token);
            var selected = choices.SingleOrDefault(app => app.ProcessId == target.Id)
                ?? throw new InvalidOperationException("The manual recording list did not include the playing test app.");
            var request = new CaptureRequest(directory, CaptureMode.Application, selected.ProcessId, selected.StartedUtc);
            await using var recorder = await AudioRecorder.StartWithInputsAsync(request, false, new ProbeFactory(request),
                () => RecordingClock.Now, timeout.Token);
            await Task.Delay(TimeSpan.FromSeconds(2), timeout.Token);
            var processes = WindowsProcesses.Snapshot();
            var outputs = WindowsProcesses.ActiveSessions(InputKind.System, timeout.Token);
            if (!processes.TryGetValue(target.Id, out var process) || process.Parent != Environment.ProcessId ||
                !outputs.ContainsKey(target.Id))
                throw new InvalidOperationException("Windows didn’t report the test app’s active audio session.");
            Console.WriteLine("Windows identified the test app and its active output.");
            await target.StandardInput.WriteLineAsync("stop");
            await target.WaitForExitAsync(timeout.Token);
            for (int attempt = 0; attempt < 30 && !recorder.Status.TargetClosed; attempt++)
                await Task.Delay(50, timeout.Token);
            if (!recorder.Status.TargetClosed)
                throw new InvalidOperationException("Capture continued after the selected app closed.");
            await recorder.StopAsync();
            other.Stop();
            var pathToAudio = Path.Combine(directory, "system.wav");
            var audio = MemoryMarshal.Cast<byte, short>(File.ReadAllBytes(pathToAudio).AsSpan(WaveTrack.HeaderLength));
            double targetLevel = ProbeTone.Level(audio, TargetHz);
            double otherLevel = ProbeTone.Level(audio, OtherHz);
            Console.WriteLine($"Recorded {audio.Length / (double)WaveTrack.Rate:F2} s. Target {targetLevel:F6}, other app {otherLevel:F6}.");
            if (recorder.Status.Failed || audio.Length < WaveTrack.Rate || targetLevel < 0.00008 ||
                otherLevel >= targetLevel / 10)
                throw new InvalidOperationException("The recording didn't isolate the target. Keep the Windows audio test open.");
            Console.WriteLine("Windows captured the selected application and excluded the other tone.");
        }
        finally
        {
            if (!target.HasExited)
            {
                await target.StandardInput.WriteLineAsync("stop");
                await target.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4));
            }
        }
    }
}
