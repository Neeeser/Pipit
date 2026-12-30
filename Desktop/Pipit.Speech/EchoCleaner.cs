using static Pipit.Speech.EchoMath;

namespace Pipit.Speech;

/// <summary>Writes a separate, time-aligned microphone track when the recording
/// contains speaker echo. Use the original microphone track if it returns false.</summary>
public static class EchoCleaner
{
    private const int Hop = AdaptiveEchoFilter.Hop;
    private const int Rate = WaveTrack.Rate;
    private const int Window = Rate / 4;
    private const int Delay = ResidualEchoFilter.Delay;
    private const int Lead = Rate / 100;
    private const int MinimumActiveWindows = 40;
    private const float ActivePower = 1e-6f; // -60 dBFS

    public static Task<bool> CleanAsync(string microphonePath, string systemPath, string outputPath,
        CancellationToken cancellationToken = default) =>
        Task.Run(() => Clean(microphonePath, systemPath, outputPath, cancellationToken), cancellationToken);

    private static bool Clean(string micPath, string systemPath, string outputPath, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        using var mic = new WaveTrack(micPath);
        if (File.Exists(outputPath)) return Reusable(outputPath, mic.Frames);
        if (!File.Exists(systemPath) || mic.Frames < MinimumActiveWindows * Window) return false;
        using var system = new WaveTrack(systemPath);
        if (EstimateLag(mic, system, token) is not int lag) return false;

        string temp = outputPath + "." + Guid.NewGuid().ToString("N") + ".partial";
        var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None };
        if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        try
        {
            using (var file = new FileStream(temp, options))
            using (var writer = new BinaryWriter(file))
            {
                WriteHeader(writer, mic.Frames);
                if (!Filter(mic, system, lag, writer, token)) return false;
                file.Flush(true);
            }
            token.ThrowIfCancellationRequested();
            if (!Reusable(temp, mic.Frames)) return false;
            try { File.Move(temp, outputPath); }
            catch (IOException) when (File.Exists(outputPath)) { return Reusable(outputPath, mic.Frames); }
            return true;
        }
        finally { File.Delete(temp); }
    }

    private static bool Reusable(string path, long frames)
    {
        try
        {
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) return false;
            using var wave = new WaveTrack(path);
            return frames > 0 && wave.Frames == frames;
        }
        catch (Exception e) when (e is InvalidDataException or EndOfStreamException) { return false; }
    }

    // GCC-PHAT measures the delay from the speakers to the microphone. Require
    // the peak to recur in independent windows before filtering. This lets
    // headphone recordings bypass the network entirely.
    internal static int? EstimateLag(WaveTrack mic, WaveTrack system, CancellationToken token)
    {
        const int length = 32768;
        const int maxLag = Rate * 3 / 4;
        var fft = new RealFft(length);
        var x = new Frequency[length / 2 + 1];
        var y = new Frequency[x.Length];
        var correlation = new float[length];
        var candidates = new List<int>();
        int active = 0;
        int? lag = null;
        for (long first = 0; first + Rate <= Math.Min(mic.Frames, system.Frames); first += Rate)
        {
            token.ThrowIfCancellationRequested();
            var played = system.Read(first, Rate);
            int before = active;
            for (int i = 0; i < Rate; i += Window)
                if (Energy(played.AsSpan(i, Window)) > ActivePower * Window) active++;
            if (lag != null && active >= MinimumActiveWindows) return lag;
            if (active == before || lag != null) continue;
            var heard = mic.Read(first, Rate);
            if (Energy(heard) < ActivePower * Window) continue;

            fft.Forward(played, x);
            fft.Forward(heard, y);
            for (int i = 0; i < x.Length; i++)
            {
                var product = y[i] * x[i].Conjugate;
                x[i] = product * (1 / (MathF.Sqrt(product.Power) + 1e-9f));
            }
            fft.Inverse(x, correlation);
            float peak = 0, sum = 0;
            int best = 0;
            for (int i = -maxLag; i <= maxLag; i++)
            {
                float value = MathF.Abs(correlation[i < 0 ? i + length : i]);
                sum += value;
                if (value > peak) (peak, best) = (value, i);
            }
            if (peak < 0.035f || peak * (2 * maxLag + 1) < 8 * sum) continue;
            if (candidates.Exists(previous => Math.Abs(previous - best) < Hop))
                lag = best;
            candidates.Add(best);
            if (candidates.Count > 12) candidates.RemoveAt(0);
        }
        return active >= MinimumActiveWindows ? lag : null;
    }

    private static float[] Padded(WaveTrack wave, long first, int count)
    {
        if (first >= 0 && first + count <= wave.Frames) return wave.Read(first, count);
        var padded = new float[count];
        long from = Math.Max(0, first), to = Math.Min(wave.Frames, first + count);
        if (to > from) wave.Read(from, to - from).CopyTo(padded, checked((int)(from - first)));
        return padded;
    }

    private static bool Filter(WaveTrack mic, WaveTrack system, int lag, BinaryWriter writer, CancellationToken token)
    {
        var adaptive = new AdaptiveEchoFilter();
        var residual = new ResidualEchoFilter();
        var review = new Review();
        var filtered = new float[Hop];
        var output = new float[Rate];
        long written = 0;
        for (long first = 0; first < mic.Frames + Delay; first += Rate)
        {
            int count = (int)Math.Min(Rate, mic.Frames + Delay - first);
            var source = Padded(mic, first, Rate);
            // The reference leads the measured echo by 10 ms so the adaptive
            // filter can follow small changes in sound travel time.
            var played = Padded(system, first - lag + Lead, Rate);
            int real = (int)Math.Clamp(mic.Frames - first, 0, Rate);
            played.AsSpan(real).Clear();
            for (int i = 0; i < count; i += Hop)
            {
                token.ThrowIfCancellationRequested();
                var reference = played.AsSpan(i, Hop);
                adaptive.Process(source.AsSpan(i, Hop), reference, filtered);
                residual.Process(filtered, reference, output.AsSpan(i, Hop));
            }

            // The network needs three hops of context. Drop its warm-up and
            // drain the last three hops with silence on the original clock.
            int drop = first == 0 ? Delay : 0;
            int take = count - drop;
            var original = mic.Read(written, take);
            var aligned = Padded(system, written - lag, take);
            for (int i = 0; i < take; i++)
            {
                float sample = output[drop + i];
                if (!float.IsFinite(sample)) return false;
                var pcm = (short)Math.Clamp(MathF.Round(sample * 32768), short.MinValue, short.MaxValue);
                review.Measure(original[i], pcm / 32768f, aligned[i]);
                writer.Write(pcm);
            }
            written += take;
        }
        return written == mic.Frames && review.Safe();
    }

    // Match the quarter-second checks in EchoCancellationPass.swift. Only
    // judge microphone-only speech after a full second without playback.
    private sealed class Review
    {
        private readonly List<(float Before, float After, bool Active)> windows = [];
        private float before, after, played;
        private int samples;

        public void Measure(float original, float cleaned, float reference)
        {
            before += original * original;
            after += cleaned * cleaned;
            played += reference * reference;
            if (++samples != Window) return;
            windows.Add((before / Window, after / Window, played / Window > ActivePower));
            samples = 0;
            before = after = played = 0;
        }

        public bool Safe()
        {
            if (windows.Count(w => w.Active) < MinimumActiveWindows) return false;
            float floor = Math.Max(ActivePower, 10 * windows.Select(w => w.Before).Order().ElementAt(windows.Count / 20));
            int quiet = 0;
            var losses = new List<float>();
            foreach (var (input, output, active) in windows)
            {
                quiet = active ? 0 : quiet + 1;
                if (quiet >= 4 && input > floor)
                    losses.Add(10 * MathF.Log10(input / Math.Max(1e-12f, output)));
            }
            if (losses.Count < 20) return true;
            losses.Sort();
            return losses[losses.Count / 2] <= 2 && losses.Count(x => x > 10) <= losses.Count * 0.1;
        }
    }

    private static void WriteHeader(BinaryWriter writer, long frames)
    {
        uint bytes = checked((uint)(frames * 2));
        writer.Write("RIFF"u8);
        writer.Write(checked(36u + bytes));
        writer.Write("WAVEfmt "u8);
        writer.Write(16);
        writer.Write((short)1);
        writer.Write((short)1);
        writer.Write(Rate);
        writer.Write(Rate * 2);
        writer.Write((short)2);
        writer.Write((short)16);
        writer.Write("data"u8);
        writer.Write(bytes);
    }
}
