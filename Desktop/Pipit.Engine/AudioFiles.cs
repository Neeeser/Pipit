using System.Diagnostics;
using System.Globalization;
using System.Runtime.Versioning;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace Pipit.Engine;

public static class AudioFiles
{
    public static double Duration(string wav)
    {
        using var source = new WaveFileReader(wav);
        return source.TotalTime.TotalSeconds;
    }

    // Publish only after the encoder has closed its output. Keep the previous playable mix on retry.
    public static Task MixAsync(string microphone, string? system, string output, CancellationToken ct)
        => WriteAsync(output, async temp =>
        {
            if (OperatingSystem.IsWindows())
            {
                using var mic = new WaveFileReader(microphone);
                using var remote = system is null ? null : new WaveFileReader(system);
                ISampleProvider samples = mic.ToSampleProvider();
                if (remote is not null)
                    samples = new MixingSampleProvider([samples, remote.ToSampleProvider()]);
                Encode(samples, temp, ct);
            }
            else
            {
                List<string> args = ["-i", microphone];
                if (system != null)
                    args.AddRange(["-i", system, "-filter_complex", "amix=inputs=2:duration=longest:normalize=0"]);
                await Ffmpeg([.. args, "-ac", "1", "-ar", "48000", "-c:a", "aac", "-b:a", "96k", temp], ct);
            }
        }, ct);

    public static Task ImportAsync(string input, string output, CancellationToken ct)
        => WriteAsync(output, async temp =>
        {
            if (OperatingSystem.IsWindows())
            {
                using var reader = Open(input);
                WaveFileWriter.CreateWaveFile16(temp, new Cancellable(Resample(reader.ToSampleProvider(), 16000), ct));
            }
            else
                await Ffmpeg(["-i", input, "-vn", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", temp], ct);
            if (Duration(temp) <= 0) throw new InvalidDataException("This file has no playable audio.");
        }, ct);

    public static Task TrimAsync(string input, string output, double start, double end, CancellationToken ct)
        => WriteAsync(output, async temp =>
        {
            if (!double.IsFinite(start) || !double.IsFinite(end) || start < 0 || end <= start)
                throw new ArgumentOutOfRangeException(nameof(start));
            bool wav = Path.GetExtension(input).Equals(".wav", StringComparison.OrdinalIgnoreCase);
            if (OperatingSystem.IsWindows() || wav)
            {
                using var reader = Open(input);
                // Media Foundation can seek to an earlier packet. Decode up to the cut instead.
                var part = reader.ToSampleProvider().Skip(TimeSpan.FromSeconds(start)).Take(TimeSpan.FromSeconds(end - start));
                if (wav) WaveFileWriter.CreateWaveFile16(temp, new Cancellable(part, ct));
                else if (OperatingSystem.IsWindows()) Encode(part, temp, ct);
            }
            else
                await Ffmpeg(["-i", input, "-ss", Seconds(start), "-t", Seconds(end - start), "-vn", "-c:a", "aac", temp], ct);
        }, ct);

    private static WaveStream Open(string input)
    {
        if (Path.GetExtension(input).Equals(".wav", StringComparison.OrdinalIgnoreCase))
            return new WaveFileReader(input);
        if (OperatingSystem.IsWindows()) return new MediaFoundationReader(Path.GetFullPath(input));
        throw new PlatformNotSupportedException();
    }

    private sealed class Cancellable(ISampleProvider provider, CancellationToken ct) : ISampleProvider
    {
        public WaveFormat WaveFormat => provider.WaveFormat;
        public int Read(Span<float> buffer)
        {
            ct.ThrowIfCancellationRequested();
            return provider.Read(buffer);
        }
    }

    private static ISampleProvider Resample(ISampleProvider samples, int rate)
    {
        if (samples.WaveFormat.Channels == 2) samples = samples.ToMono();
        if (samples.WaveFormat.Channels != 1)
            throw new InvalidDataException("Choose a mono or stereo recording.");
        return samples.WaveFormat.SampleRate == rate ? samples : new WdlResamplingSampleProvider(samples, rate);
    }

    [SupportedOSPlatform("windows")]
    private static void Encode(ISampleProvider samples, string output, CancellationToken ct)
    {
        var audio = new Cancellable(Resample(samples, 48000), ct);
        MediaFoundationEncoder.EncodeToAac(audio.ToWaveProvider16(), output, 96000);
        using var reader = new MediaFoundationReader(output);
        if (reader.TotalTime <= TimeSpan.Zero) throw new InvalidDataException("Could not verify the recording.");
    }

    private static Task WriteAsync(string output, Func<string, Task> write, CancellationToken ct)
        => Task.Run(async () =>
        {
            var directory = Path.GetDirectoryName(Path.GetFullPath(output))!;
            Directory.CreateDirectory(directory);
            var temp = Path.Combine(directory, $".{Guid.NewGuid():N}{Path.GetExtension(output)}");
            try
            {
                await write(temp);
                ct.ThrowIfCancellationRequested();
                if (new FileInfo(temp).Length <= 44) throw new InvalidDataException("Could not save the audio.");
                File.Move(temp, output, true);
            }
            finally { File.Delete(temp); }
        }, ct);

    internal static string Seconds(double value) => value.ToString("0.######", CultureInfo.InvariantCulture);

    internal static Process Launch(string executable, IEnumerable<string> args)
    {
        var info = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var arg in args) info.ArgumentList.Add(arg);
        return Process.Start(info) ?? throw new IOException("Could not open the audio tool.");
    }

    private static async Task Ffmpeg(string[] args, CancellationToken ct)
    {
        using var process = Launch("ffmpeg", ["-nostdin", "-loglevel", "quiet", "-protocol_whitelist", "file,pipe", .. args]);
        try { await process.WaitForExitAsync(ct); }
        finally { if (!process.HasExited) process.Kill(); }
        if (process.ExitCode != 0) throw new InvalidDataException("Could not convert the recording.");
    }
}

public sealed class Playback : IDisposable
{
    private WaveStream? reader;
    private IWavePlayer? player;
    private Process? process;
    private readonly Stopwatch clock = new();
    private double start, speed = 1;
    private bool stopped;
    public bool Playing => clock.IsRunning && !stopped && process?.HasExited != true &&
        (player == null || player.PlaybackState == PlaybackState.Playing);
    public double Position => start + clock.Elapsed.TotalSeconds * speed;
    // ffplay's launch clock runs while it opens its output device. Give the backend
    // time to play the tail, but don't leave the UI stuck on a hung output device.
    public static bool AtEnd(bool playing, double elapsed, double length) => !playing || elapsed >= length + 5;

    public void Play(string path, double offset, double rate = 1, double? until = null)
    {
        if (!double.IsFinite(rate) || rate is < .75 or > 2 || offset < 0 || !double.IsFinite(offset) ||
            until is double end && (!double.IsFinite(end) || end <= offset))
            throw new ArgumentOutOfRangeException(nameof(rate));
        Stop();
        speed = rate;
        if (!File.Exists(path)) throw new FileNotFoundException();
        start = offset;
        stopped = false;
        try
        {
            if (OperatingSystem.IsWindows())
            {
                reader = new MediaFoundationReader(path);
                reader.CurrentTime = TimeSpan.FromSeconds(offset);
                player = new WasapiPlayerBuilder().WithSharedMode().Build();
                if (rate == 1 && until == null) player.Init(reader);
                else
                {
                    ISampleProvider samples = reader.ToSampleProvider();
                    if (until != null) samples = samples.Take(TimeSpan.FromSeconds(until.Value - offset));
                    if (rate != 1) samples = new SpeechTempo(samples, rate);
                    player.Init(samples.ToWaveProvider16());
                }
                player.Play();
            }
            else
            {
                process = AudioFiles.Launch("ffplay", FfplayArguments(path, offset, rate, until));
            }
            clock.Restart();
        }
        catch { Stop(); throw; }
    }

    internal static string[] FfplayArguments(string path, double offset, double rate, double? until)
    {
        List<string> options = ["-loglevel", "quiet", "-nodisp", "-autoexit",
            "-protocol_whitelist", "file,pipe", "-ss", AudioFiles.Seconds(offset)];
        if (until != null) options.AddRange(["-t", AudioFiles.Seconds(until.Value - offset)]);
        if (rate != 1) options.AddRange(["-af", "atempo=" + AudioFiles.Seconds(rate)]);
        return [.. options, "-i", path];
    }

    internal static void ReleaseProcess(Process previous)
    {
        // Stop the old audio before starting the next seek. Releasing the process
        // handle can take longer than the UI can afford to wait.
        try { if (!previous.HasExited) previous.Kill(); }
        catch (InvalidOperationException) when (previous.HasExited) { }
        catch (System.ComponentModel.Win32Exception) when (previous.HasExited) { }
        finally { _ = Task.Run(previous.Dispose); }
    }

    public void Stop()
    {
        stopped = true;
        clock.Stop();
        player?.Dispose();
        player = null;
        reader?.Dispose();
        reader = null;
        if (process != null)
        {
            var previous = process;
            process = null;
            ReleaseProcess(previous);
        }
    }
    public void Dispose() => Stop();
}
