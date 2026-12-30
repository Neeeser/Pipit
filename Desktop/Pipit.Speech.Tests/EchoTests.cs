using System.Security.Cryptography;
using Pipit.Speech;
using static SpeechTests;

internal static class EchoTests
{
    private const int Rate = WaveTrack.Rate;
    private const int Frames = 12 * Rate + 173;

    public static async Task Run(Scratch scratch)
    {
        Transform();
        var random = new Random(36);
        string mic = scratch.PathFor("mic.wav"), system = scratch.PathFor("system.wav");
        string output = scratch.PathFor("mic.cleaned.wav");
        var played = new float[Frames];
        var heard = new float[Frames];
        for (int i = 0; i < Frames; i++)
        {
            if (i < 11 * Rate) played[i] = (random.NextSingle() - 0.5f) * 0.3f;
            heard[i] = (random.NextSingle() - 0.5f) * 0.2f;
        }

        WriteWave(mic, heard);
        Require(!await EchoCleaner.CleanAsync(mic, system, output));
        WriteWave(system, new float[Frames]);
        Require(!await EchoCleaner.CleanAsync(mic, system, output));
        WriteWave(system, played);
        Require(!await EchoCleaner.CleanAsync(mic, system, output));
        Require(!File.Exists(output));

        // Either capture device may start first. Check the sign against a
        // known delay before testing the full filter on a two-path echo.
        for (int i = 0; i < Frames; i++)
            heard[i] = i + 671 < Frames ? played[i + 671] * 0.4f : 0;
        WriteWave(mic, heard);
        using (var input = new WaveTrack(mic))
        using (var playback = new WaveTrack(system))
            Require(EchoCleaner.EstimateLag(input, playback, default) == -671);

        for (int i = 0; i < Frames; i++)
            heard[i] = (i >= 913 ? played[i - 913] * 0.45f : 0) + (i >= 1051 ? played[i - 1051] * 0.1f : 0);
        WriteWave(mic, heard);
        var original = SHA256.HashData(File.ReadAllBytes(mic));
        var reference = SHA256.HashData(File.ReadAllBytes(system));
        try
        {
            await EchoCleaner.CleanAsync(mic, system, output, new CancellationToken(true));
            throw new InvalidOperationException("Echo cleanup ignored cancellation.");
        }
        catch (OperationCanceledException) { Require(!File.Exists(output)); }

        // A damaged prior result still belongs to the user.
        File.WriteAllBytes(output, [1, 2, 3]);
        Require(!await EchoCleaner.CleanAsync(mic, system, output));
        Require(File.ReadAllBytes(output).SequenceEqual(new byte[] { 1, 2, 3 }));
        File.Delete(output);

        Require(await EchoCleaner.CleanAsync(mic, system, output));
        using (var result = new WaveTrack(output))
        {
            Require(result.Frames == Frames);
            var cleaned = result.Read(2 * Rate, 8 * Rate);
            Require(EchoMath.Energy(cleaned) < 0.1f * EchoMath.Energy(heard.AsSpan(2 * Rate, 8 * Rate)));
        }
        Require(SHA256.HashData(File.ReadAllBytes(mic)).SequenceEqual(original));
        Require(SHA256.HashData(File.ReadAllBytes(system)).SequenceEqual(reference));
        var stamp = File.GetLastWriteTimeUtc(output);
        Require(await EchoCleaner.CleanAsync(mic, system, output));
        Require(File.GetLastWriteTimeUtc(output) == stamp);
        Require(!Directory.EnumerateFiles(Path.GetDirectoryName(output)!, "*.partial").Any());
    }

    private static void Transform()
    {
        var fft = new RealFft(512);
        var bins = new Frequency[257];
        var signal = new float[512];
        var result = new float[512];
        signal[0] = 0.5f;
        signal[127] = -0.25f;
        signal[511] = 0.125f;
        fft.Forward(signal, bins);
        Require(Math.Abs(bins[0].Real - 0.375f) < 1e-6);
        fft.Inverse(bins, result);
        Require(signal.Zip(result, (a, b) => Math.Abs(a - b)).Max() < 1e-6);
    }
}
