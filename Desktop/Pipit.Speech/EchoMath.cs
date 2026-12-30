namespace Pipit.Speech;

internal readonly record struct Frequency(float Real, float Imaginary)
{
    public float Power => Real * Real + Imaginary * Imaginary;
    public Frequency Conjugate => new(Real, -Imaginary);
    public static Frequency operator +(Frequency a, Frequency b) =>
        new(a.Real + b.Real, a.Imaginary + b.Imaginary);
    public static Frequency operator -(Frequency a, Frequency b) =>
        new(a.Real - b.Real, a.Imaginary - b.Imaginary);
    public static Frequency operator *(Frequency a, Frequency b) =>
        new(a.Real * b.Real - a.Imaginary * b.Imaginary, a.Real * b.Imaginary + a.Imaginary * b.Real);
    public static Frequency operator *(Frequency a, float b) => new(a.Real * b, a.Imaginary * b);
}

// Both echo models use real input. Only keep the independent half of the spectrum
// between transforms, including DC and the Nyquist frequency.
internal sealed class RealFft
{
    private readonly Frequency[] work;
    private readonly Frequency[] roots;
    private readonly int[] reverse;

    public RealFft(int length)
    {
        if (!int.IsPow2(length)) throw new ArgumentOutOfRangeException(nameof(length));
        work = new Frequency[length];
        roots = new Frequency[length / 2];
        reverse = new int[length];
        for (int i = 0; i < roots.Length; i++)
        {
            var (sin, cos) = Math.SinCos(-Math.Tau * i / length);
            roots[i] = new((float)cos, (float)sin);
        }
        for (int i = 1; i < length; i++)
            reverse[i] = (reverse[i / 2] >> 1) | (i & 1) * (length / 2);
    }

    public void Forward(ReadOnlySpan<float> samples, Span<Frequency> bins)
    {
        if (bins.Length != roots.Length + 1 || samples.Length > work.Length)
            throw new ArgumentException("The FFT input has the wrong length.");
        for (int i = 0; i < work.Length; i++)
            work[reverse[i]] = new(i < samples.Length ? samples[i] : 0, 0);
        Transform();
        work.AsSpan(0, bins.Length).CopyTo(bins);
    }

    public void Inverse(ReadOnlySpan<Frequency> bins, Span<float> samples)
    {
        if (bins.Length != roots.Length + 1 || samples.Length != work.Length)
            throw new ArgumentException("The FFT output has the wrong length.");
        for (int i = 0; i < bins.Length; i++) work[reverse[i]] = bins[i].Conjugate;
        for (int i = 1; i < roots.Length; i++) work[reverse[work.Length - i]] = bins[i];
        Transform();
        for (int i = 0; i < samples.Length; i++) samples[i] = work[i].Real / work.Length;
    }

    private void Transform()
    {
        for (int half = 1; half < work.Length; half *= 2)
        {
            int stride = roots.Length / half;
            for (int first = 0; first < work.Length; first += 2 * half)
            {
                for (int k = 0; k < half; k++)
                {
                    var a = work[first + k];
                    var b = work[first + k + half] * roots[k * stride];
                    work[first + k] = a + b;
                    work[first + k + half] = a - b;
                }
            }
        }
    }
}

internal static class EchoMath
{
    public static float Energy(ReadOnlySpan<float> samples)
    {
        float total = 0;
        foreach (float sample in samples) total += sample * sample;
        return total;
    }

    public static float Sigmoid(float x) => 1f / (1f + MathF.Exp(-x));

    public static void Normalize(Span<float> values, ReadOnlySpan<float> scale, ReadOnlySpan<float> bias, float epsilon)
    {
        float mean = 0;
        foreach (float x in values) mean += x;
        mean /= values.Length;
        float variance = 0;
        foreach (float x in values) variance += (x - mean) * (x - mean);
        float adjust = 1 / MathF.Sqrt(variance / values.Length + epsilon);
        for (int i = 0; i < values.Length; i++)
            values[i] = (values[i] - mean) * adjust * scale[i] + bias[i];
    }
}
