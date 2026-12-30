namespace Pipit.Capture.Tests;

internal static class ProbeTone
{
    internal static double Level(ReadOnlySpan<short> audio, int hz)
    {
        const int count = WaveTrack.Rate / 10;
        double total = 0;
        int blocks = audio.Length / count;
        for (int block = 0; block < blocks; block++)
        {
            double real = 0, imaginary = 0;
            for (int n = 0; n < count; n++)
            {
                double phase = 2 * Math.PI * n * hz / WaveTrack.Rate;
                double sample = audio[block * count + n] / 32768.0;
                real += sample * Math.Cos(phase);
                imaginary += sample * Math.Sin(phase);
            }
            total += 2 * Math.Sqrt(real * real + imaginary * imaginary) / count;
        }
        return total / Math.Max(1, blocks);
    }
}
