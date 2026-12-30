// Adapted from LocalVQE's daf_frontend.cpp (Apache-2.0). This port reads
// the bundled controller directly. EchoCleaner aligns the two tracks once
// before calling it, since both files are available after recording stops.
using static Pipit.Speech.EchoMath;

namespace Pipit.Speech;

internal sealed class AdaptiveEchoFilter
{
    public const int Hop = 128;
    private const int Partitions = 128, Bins = Hop + 1, Length = Partitions * Bins;
    private const float DecaySquared = 0.999f * 0.999f;
    private readonly RealFft fft = new(2 * Hop);
    private readonly float[] previous = new float[Hop];
    private readonly Frequency[] history = new Frequency[Length];
    private readonly Frequency[] path = new Frequency[Length];
    private readonly float[] uncertainty = new float[Length];
    private readonly float[] gain = new float[Length];
    private readonly Frequency[] predicted = new Frequency[Bins];
    private readonly Frequency[] error = new Frequency[Bins];
    private readonly Frequency[] recorded = new Frequency[Bins];
    private readonly float[] referencePower = new float[Bins];
    private readonly float[] meanUncertainty = new float[Bins];
    private readonly float[] features = new float[Bins * 10];
    private readonly float[] globalState = new float[8];
    private readonly float[] binStates = new float[Bins * 16];
    private readonly float[] partitionStates = new float[Partitions * 8];
    private readonly float[] binGains = new float[Bins];
    private readonly Controller global, bin, partition;
    private int constrained;

    public AdaptiveEchoFilter()
    {
        var weights = EchoWeights.LoadFilter();
        global = new(weights, "daf.glob");
        bin = new(weights, "daf.bins", "daf.head");
        partition = new(weights, "daf.part", "daf.part.head");
        Array.Fill(uncertainty, 1e3f);
    }

    public void Process(ReadOnlySpan<float> mic, ReadOnlySpan<float> playback, Span<float> output)
    {
        Span<float> block = stackalloc float[2 * Hop];
        previous.CopyTo(block);
        playback.CopyTo(block[Hop..]);
        playback.CopyTo(previous);
        history.AsSpan(0, Length - Bins).CopyTo(history.AsSpan(Bins));
        fft.Forward(block, history.AsSpan(0, Bins));

        Predict(mic, block);
        block[Hop..].CopyTo(output);
        mic.CopyTo(block[Hop..]);
        fft.Forward(block, recorded);
        UpdateController();
        UpdatePath();
        // LocalVQE uses the same gain twice, recomputing the residual after
        // the first update. Only the original residual is passed downstream.
        Predict(mic, block);
        UpdatePath();

        var filter = path.AsSpan(constrained * Bins, Bins);
        fft.Inverse(filter, block);
        block[Hop..].Clear();
        fft.Forward(block, filter);
        constrained = (constrained + 1) % Partitions;

        // Match the Mac app's 3 dB guard when the filter is still learning.
        if (!(Energy(output) <= Energy(mic) * (1.4125f * 1.4125f))) mic.CopyTo(output);
    }

    private void Predict(ReadOnlySpan<float> mic, Span<float> block)
    {
        Array.Clear(predicted);
        for (int offset = 0; offset < Length; offset += Bins)
            for (int k = 0; k < Bins; k++)
                predicted[k] += path[offset + k] * history[offset + k];
        fft.Inverse(predicted, block);
        block[..Hop].Clear();
        for (int i = 0; i < Hop; i++) block[Hop + i] = mic[i] - block[Hop + i];
        fft.Forward(block, error);
    }

    private static float LogPower(float power) => MathF.Log10(power + 1e-10f);
    private static float Cosine(Frequency a, Frequency b) =>
        (a * b.Conjugate).Real / (MathF.Sqrt(a.Power) * MathF.Sqrt(b.Power) + 1e-9f);

    private void UpdateController()
    {
        Array.Clear(referencePower);
        Array.Clear(meanUncertainty);
        for (int offset = 0; offset < Length; offset += Bins)
            for (int k = 0; k < Bins; k++)
            {
                referencePower[k] += history[offset + k].Power;
                meanUncertainty[k] += uncertainty[offset + k];
            }

        Span<float> input = stackalloc float[18];
        input.Clear();
        for (int k = 0; k < Bins; k++)
        {
            var f = features.AsSpan(k * 10, 10);
            f[0] = LogPower(history[k].Power);
            f[1] = LogPower(referencePower[k]);
            f[2] = LogPower(recorded[k].Power);
            f[3] = LogPower(error[k].Power);
            f[4] = LogPower(predicted[k].Power);
            f[5] = LogPower(meanUncertainty[k] / Partitions);
            f[6] = Cosine(error[k], recorded[k]);
            f[7] = Cosine(recorded[k], predicted[k]);
            f[8] = Cosine(error[k], predicted[k]);
            f[9] = Cosine(history[k], recorded[k]);
            for (int j = 0; j < f.Length; j++) input[j] += f[j];
        }
        for (int j = 0; j < 10; j++) input[j] /= Bins;
        global.Step(input[..10], globalState);

        globalState.CopyTo(input[10..]);
        for (int k = 0; k < Bins; k++)
        {
            features.AsSpan(k * 10, 10).CopyTo(input);
            binGains[k] = bin.Step(input, binStates.AsSpan(k * 16, 16));
        }
        globalState.CopyTo(input[2..]);
        for (int p = 0; p < Partitions; p++)
        {
            int offset = p * Bins;
            float power = 0, variance = 0;
            for (int i = offset; i < offset + Bins; i++)
            {
                power += path[i].Power;
                variance += uncertainty[i];
            }
            input[0] = LogPower(power / Bins);
            input[1] = LogPower(variance / Bins);
            var step = partition.Step(input[..10], partitionStates.AsSpan(p * 8, 8));
            for (int k = 0; k < Bins; k++)
            {
                int i = offset + k;
                float x = referencePower[k], v = uncertainty[i];
                float expected = 0.5f * v * x + error[k].Power / Partitions;
                float rate = v / (expected + 1e-10f) * (binGains[k] * step);
                if (rate * x > 2) rate *= 2 / (rate * x);
                float retained = Math.Max(1 - 0.5f * rate * x, 0);
                uncertainty[i] = Math.Max(DecaySquared * retained * v + (1 - DecaySquared) * path[i].Power, 1e-12f);
                gain[i] = rate;
            }
        }
    }

    private void UpdatePath()
    {
        for (int offset = 0; offset < Length; offset += Bins)
            for (int k = 0; k < Bins; k++)
            {
                int i = offset + k;
                path[i] += error[k] * history[i].Conjugate * gain[i];
            }
    }

    private sealed class Controller
    {
        private readonly float[] scale, bias, inputWeights, recurrent, inputBias, recurrentBias;
        private readonly float[]? head;
        private readonly float headBias;

        public Controller(Dictionary<string, float[]> weights, string name, string? output = null)
        {
            string norm = name == "daf.part" ? name : name + ".norm";
            scale = weights[norm + ".ln.weight"];
            bias = weights[norm + ".ln.bias"];
            inputWeights = weights[name + ".gru.weight_ih"];
            recurrent = weights[name + ".gru.weight_hh"];
            inputBias = weights[name + ".gru.bias_ih"];
            recurrentBias = weights[name + ".gru.bias_hh"];
            if (output != null)
            {
                head = weights[output + ".weight"];
                headBias = weights[output + ".bias"][0];
            }
        }

        private static float Project(ReadOnlySpan<float> input, float[] weights, int row, float bias)
        {
            int start = row * input.Length;
            for (int i = 0; i < input.Length; i++) bias += input[i] * weights[start + i];
            return bias;
        }

        public float Step(Span<float> features, Span<float> state)
        {
            Normalize(features[..scale.Length], scale, bias, 1e-5f);
            int size = state.Length;
            Span<float> x = stackalloc float[3 * size], h = stackalloc float[3 * size];
            for (int i = 0; i < 3 * size; i++)
            {
                x[i] = Project(features, inputWeights, i, inputBias[i]);
                h[i] = Project(state, recurrent, i, recurrentBias[i]);
            }
            for (int i = 0; i < size; i++)
            {
                float reset = Sigmoid(x[i] + h[i]);
                float keep = Sigmoid(x[size + i] + h[size + i]);
                float candidate = MathF.Tanh(x[2 * size + i] + reset * h[2 * size + i]);
                state[i] = (1 - keep) * candidate + keep * state[i];
            }
            return head == null ? 0 : 2 * Sigmoid(Project(state, head, 0, headBias));
        }
    }
}
