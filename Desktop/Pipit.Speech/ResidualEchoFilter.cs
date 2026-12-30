using System.Numerics;
using System.Runtime.InteropServices;
using static Pipit.Speech.EchoMath;

namespace Pipit.Speech;

// DTLN-aec-512. Keep the two masks, feature ordering, overlap and delay
// consistent with Sources/PipitAudio/DTLNCanceller.swift.
internal sealed class ResidualEchoFilter
{
    public const int Hop = AdaptiveEchoFilter.Hop;
    public const int Delay = Block - Hop;
    private const int Block = 512, Bins = Block / 2 + 1, Units = 512;
    private const float Epsilon = 1e-7f;
    private readonly RealFft fft = new(Block);
    private readonly Frequency[] spectrum = new Frequency[Bins], referenceSpectrum = new Frequency[Bins];
    private readonly float[] mic = new float[Block], reference = new float[Block], overlap = new float[Block];
    private readonly float[] estimate = new float[Block], encoded = new float[Block], decoded = new float[Block];
    private readonly float[] features = new float[2 * Block], mask = new float[Block];
    private readonly float[] encoder, decoder;
    private readonly Stage spectral, temporal;

    public ResidualEchoFilter()
    {
        var weights = EchoWeights.LoadNetwork();
        spectral = new(weights, "p1", "mic");
        temporal = new(weights, "p2", "est");
        encoder = weights["p2.encoder"];
        decoder = weights["p2.decoder"];
    }

    public void Process(ReadOnlySpan<float> microphone, ReadOnlySpan<float> playback, Span<float> output)
    {
        Slide(mic, microphone);
        Slide(reference, playback);
        fft.Forward(mic, spectrum);
        fft.Forward(reference, referenceSpectrum);
        for (int k = 0; k < Bins; k++)
        {
            features[k] = MathF.Log(spectrum[k].Power + Epsilon);
            features[Bins + k] = MathF.Log(referenceSpectrum[k].Power + Epsilon);
        }
        spectral.Predict(features.AsSpan(0, 2 * Bins), mask.AsSpan(0, Bins));
        for (int k = 0; k < Bins; k++) spectrum[k] *= mask[k];
        fft.Inverse(spectrum, estimate);

        Transform(encoder, estimate, encoded);
        encoded.CopyTo(features, 0);
        Transform(encoder, reference, features.AsSpan(Block));
        temporal.Predict(features, mask);
        for (int k = 0; k < Block; k++) mask[k] *= encoded[k];
        Transform(decoder, mask, decoded);
        overlap.AsSpan(Hop).CopyTo(overlap);
        overlap.AsSpan(Delay).Clear();
        for (int i = 0; i < Block; i++) overlap[i] += decoded[i];
        overlap.AsSpan(0, Hop).CopyTo(output);
    }

    private static void Slide(Span<float> window, ReadOnlySpan<float> samples)
    {
        window[Hop..].CopyTo(window);
        samples.CopyTo(window[Delay..]);
    }

    // Encoder and decoder matrices use one row per output sample.
    private static void Transform(ReadOnlySpan<float> matrix, ReadOnlySpan<float> input, Span<float> output)
    {
        var rows = MemoryMarshal.Cast<float, Vector<float>>(matrix);
        var values = MemoryMarshal.Cast<float, Vector<float>>(input);
        int at = 0;
        for (int k = 0; k < Block; k++)
        {
            var sum = Vector<float>.Zero;
            foreach (var v in values) sum = Vector.MultiplyAddEstimate(rows[at++], v, sum);
            output[k] = Vector.Sum(sum);
        }
    }

    // LSTM and dense matrices have one row per input. The spectral mask
    // has 257 columns, so the last column may fall outside a vector.
    private static void AddProjection(ReadOnlySpan<float> matrix, ReadOnlySpan<float> input, Span<float> output)
    {
        var result = MemoryMarshal.Cast<float, Vector<float>>(output);
        int tail = result.Length * Vector<float>.Count;
        for (int i = 0; i < input.Length; i++)
        {
            var row = matrix.Slice(i * output.Length, output.Length);
            var values = MemoryMarshal.Cast<float, Vector<float>>(row);
            var scale = new Vector<float>(input[i]);
            for (int j = 0; j < result.Length; j++)
                result[j] = Vector.MultiplyAddEstimate(values[j], scale, result[j]);
            for (int j = tail; j < output.Length; j++) output[j] += input[i] * row[j];
        }
    }

    private sealed class Stage(Dictionary<string, float[]> weights, string name, string signal)
    {
        private readonly float[] gamma = weights[$"{name}.{signal}.gamma"];
        private readonly float[] beta = weights[$"{name}.{signal}.beta"];
        private readonly float[] playbackGamma = weights[$"{name}.lpb.gamma"];
        private readonly float[] playbackBeta = weights[$"{name}.lpb.beta"];
        private readonly Layer first = new(weights, name + ".lstm1");
        private readonly Layer second = new(weights, name + ".lstm2");
        private readonly float[] kernel = weights[name + ".dense.kernel"];
        private readonly float[] bias = weights[name + ".dense.bias"];

        public void Predict(Span<float> input, Span<float> result)
        {
            Normalize(input[..result.Length], gamma, beta, Epsilon);
            Normalize(input[result.Length..], playbackGamma, playbackBeta, Epsilon);
            bias.CopyTo(result);
            AddProjection(kernel, second.Step(first.Step(input)), result);
            for (int i = 0; i < result.Length; i++) result[i] = Sigmoid(result[i]);
        }
    }

    private sealed class Layer(Dictionary<string, float[]> weights, string name)
    {
        private readonly float[] kernel = weights[name + ".kernel"];
        private readonly float[] recurrent = weights[name + ".recurrent"];
        private readonly float[] bias = weights[name + ".bias"];
        private readonly float[] hidden = new float[Units], cell = new float[Units], gates = new float[4 * Units];

        public ReadOnlySpan<float> Step(ReadOnlySpan<float> input)
        {
            bias.CopyTo(gates, 0);
            AddProjection(kernel, input, gates);
            AddProjection(recurrent, hidden, gates);
            for (int i = 0; i < Units; i++)
            {
                float update = Sigmoid(gates[i]), forget = Sigmoid(gates[i + Units]);
                float candidate = MathF.Tanh(gates[i + 2 * Units]);
                cell[i] = forget * cell[i] + update * candidate;
                hidden[i] = Sigmoid(gates[i + 3 * Units]) * MathF.Tanh(cell[i]);
            }
            return hidden;
        }
    }
}
