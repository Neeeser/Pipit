using NAudio.Wave;
using Pipit.Engine;

internal static class AudioChecks
{
    public static void Tone(string path, double seconds, double frequency)
    {
        using var output = new WaveFileWriter(path, new WaveFormat(16000, 16, 1));
        for (int n = 0; n < seconds * 16000; n++)
            output.WriteSample((float)Math.Sin(n * Math.Tau * frequency / 16000) * 0.08f);
    }

    public static async Task Run(string dir)
    {
        if (Playback.AtEnd(true, 3.15, 3) || !Playback.AtEnd(false, 3.15, 3) || !Playback.AtEnd(true, 30, 3))
            throw new Exception("Audio ended on the wall clock before the player drained.");
        string mic = Path.Combine(dir, "microphone.wav");
        string remote = Path.Combine(dir, "call.wav");
        string mix = Path.Combine(dir, "mixed recording.m4a");
        string clip = Path.Combine(dir, "excerpt.m4a");
        string decoded = Path.Combine(dir, "decoded.wav");
        Tone(mic, 2, 375);
        Tone(remote, 3, 1000);
        foreach (double rate in new[] { .75, 1.25, 1.5, 2 })
        {
            using var source = new WaveFileReader(mic);
            var samples = new SpeechTempo(source.ToSampleProvider(), rate);
            var block = new float[337];
            int size = 0, crossings = 0;
            float last = 0;
            while (samples.Read(block) is int n && n > 0)
            {
                foreach (var sample in block.AsSpan(0, n))
                {
                    if (last < 0 && sample >= 0) crossings++;
                    last = sample;
                }
                size += n;
            }
            if (Math.Abs(size - 32000 / rate) > 2 || Math.Abs(crossings * 16000.0 / size - 375) > 5)
                throw new Exception($"Wrong duration or pitch at {rate}×. Got {size} samples, {crossings} cycles.");
        }
        await AudioFiles.MixAsync(mic, remote, mix, default);
        await AudioFiles.ImportAsync(mix, decoded, default);
        var duration = AudioFiles.Duration(decoded);
        if (Math.Abs(duration - 3) > 0.15) throw new Exception($"Mix length {duration}");
        // Confirm both tracks are audible and the longer track survives the end of the shorter one.
        using (var file = new WaveFileReader(decoded))
        {
            var samples = file.ToSampleProvider();
            float[] buffer = new float[16000 * 3];
            int size = samples.Read(buffer);
            double Power(int hz, int at)
            {
                double x = 0, y = 0;
                for (int i = at; i < Math.Min(at + 4000, size); i++)
                {
                    x += buffer[i] * Math.Cos(i * hz * Math.Tau / 16000);
                    y += buffer[i] * Math.Sin(i * hz * Math.Tau / 16000);
                }
                return Math.Sqrt(x * x + y * y);
            }
            if (Power(375, 4000) < 50 || Power(1000, 4000) < 50 || Power(1000, 36000) < 50 || Power(375, 36000) > 5)
                throw new Exception("Mixed frequencies or durations differ.");
        }
        await AudioFiles.TrimAsync(mix, clip, 0.75, 1.75, default);
        await AudioFiles.ImportAsync(clip, decoded, default);
        double length = AudioFiles.Duration(decoded);
        if (Math.Abs(length - 1) > 0.15) throw new Exception($"Trim length {length}");
        if (OperatingSystem.IsWindows() && Environment.GetEnvironmentVariable("PIPIT_TEST_PLAYBACK") == "1")
        {
            string silence = Path.Combine(dir, "silence.wav");
            string quietMix = Path.Combine(dir, "silence.m4a");
            Tone(silence, 2, 0);
            await AudioFiles.MixAsync(silence, null, quietMix, default);
            using var player = new Playback();
            player.Play(quietMix, 0.2);
            await Task.Delay(220);
            if (!player.Playing || player.Position < 0.35) throw new Exception("Playback did not advance.");
            player.Stop();
            player.Play(quietMix, .2, 1.5);
            await Task.Delay(220);
            if (!player.Playing || player.Position < .48) throw new Exception("Variable-rate playback did not advance.");
            player.Stop();
            if (player.Playing) throw new Exception("Playback did not stop.");
            Console.WriteLine("Verified seeking, playback and stop using digital silence.");
        }
        var archive = new Pipit.Archive.MeetingArchive(Path.Join(dir, "import"));
        var profile = new Profile(Path.Join(dir, "cover"));
        await using (var processor = new MeetingProcessor(archive, new PreferenceChecks(), profile, () => new(), () => false))
        {
            var task = processor.ImportAsync(mix, default);
            if (archive.Interrupted().Any(m => m.State == "recording")) throw new Exception("Recovery saw an in-progress import.");
            await task;
        }
        byte[] original = File.ReadAllBytes(mix);
        try { await AudioFiles.MixAsync(mic, null, mix, new CancellationToken(true)); throw new Exception("Cancelled write succeeded."); }
        catch (OperationCanceledException) { }
        if (!original.SequenceEqual(File.ReadAllBytes(mix))) throw new Exception("Cancellation damaged the old mix.");
        Console.WriteLine($"Verified two tones, audio import, {duration:F3}s mix, {length:F3}s trim and cancellation.");
    }
}
