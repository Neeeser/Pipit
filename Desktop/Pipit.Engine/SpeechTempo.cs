using NAudio.Wave;

namespace Pipit.Engine;

/// Short overlapping blocks keep voice pitch steady. Each block is aligned to the previous
/// tail, but its target comes from the absolute recording time so errors can't accumulate.
internal sealed class SpeechTempo : ISampleProvider
{
    private readonly ISampleProvider input;
    private readonly double speed;
    private readonly int channels, step, overlap, radius;
    private readonly float[] source, tail, output;
    private int buffered, readOffset, ready;
    private long firstFrame, outputFrames;
    private bool ended;
    public WaveFormat WaveFormat => input.WaveFormat;

    internal SpeechTempo(ISampleProvider input, double speed)
    {
        if (speed is < .75 or > 2 || !double.IsFinite(speed)) throw new ArgumentOutOfRangeException(nameof(speed));
        this.input = input;
        this.speed = speed;
        channels = WaveFormat.Channels;
        step = WaveFormat.SampleRate / 50;
        overlap = WaveFormat.SampleRate / 125;
        radius = WaveFormat.SampleRate / 160;
        if (channels is < 1 or > 8 || step is < 40 or > 7680) throw new InvalidDataException();
        source = new float[(step + overlap + 2 * radius) * channels];
        tail = new float[overlap * channels];
        output = new float[step * channels];
    }

    public int Read(Span<float> buffer)
    {
        int written = 0;
        while (written < buffer.Length)
        {
            if (readOffset == ready && !Next()) break;
            int take = Math.Min(buffer.Length - written, ready - readOffset);
            output.AsSpan(readOffset, take).CopyTo(buffer[written..]);
            written += take;
            readOffset += take;
        }
        return written;
    }

    private bool Next()
    {
        long target = (long)Math.Round(outputFrames * speed);
        long start = Math.Max(0, target - radius);
        // At faster rates, a hop can skip more samples than the retained window.
        while (firstFrame < start)
        {
            if (buffered == 0 && !Fill()) return false;
            int drop = (int)Math.Min(start - firstFrame, buffered / channels) * channels;
            buffered -= drop;
            source.AsSpan(drop, buffered).CopyTo(source);
            firstFrame += drop / channels;
        }
        if (!Fill()) return false;
        int frames = step;
        if (ended)
        {
            long left = (long)Math.Round((firstFrame + buffered / channels) / speed) - outputFrames;
            if (left <= 0) return false;
            frames = (int)Math.Min(step, left);
            source.AsSpan(buffered).Clear();
        }
        int offset = (int)(target - firstFrame);
        if (outputFrames != 0) offset = Align(offset, frames);
        source.AsSpan(offset * channels, output.Length).CopyTo(output);
        if (outputFrames != 0)
        {
            for (int i = 0; i < tail.Length; i++)
            {
                float fraction = (float)(i / channels) / overlap;
                output[i] = tail[i] * (1 - fraction) + output[i] * fraction;
            }
        }
        source.AsSpan((offset + step) * channels, tail.Length).CopyTo(tail);
        outputFrames += frames;
        readOffset = 0;
        ready = frames * channels;
        return true;
    }

    private bool Fill()
    {
        while (!ended && buffered < source.Length)
        {
            int n = input.Read(source.AsSpan(buffered));
            if (n == 0) ended = true;
            else if (n % channels != 0) throw new InvalidDataException();
            buffered += n;
        }
        return buffered > 0;
    }

    private int Align(int target, int frames)
    {
        // Measure a decimated copy of the waveform, then refine to the nearest sample.
        int count = Math.Clamp(buffered / channels - frames, 0, 2 * radius);
        int stride = Math.Max(1, WaveFormat.SampleRate / 12000);
        int best = Math.Min(count, target);
        double score = double.MaxValue;
        void Try(int at)
        {
            double error = 0;
            for (int i = 0; i < tail.Length; i += stride * channels)
            {
                float delta = tail[i] - source[at * channels + i];
                error += delta * delta;
                if (error >= score) return;
            }
            // Prefer the intended position in silence and for repeating sounds.
            error += Math.Abs(at - target) * 1e-9;
            if (error < score) { best = at; score = error; }
        }
        Try(best);
        for (int at = 0; at <= count; at += stride) Try(at);
        int around = best;
        for (int at = Math.Max(0, around - stride); at <= Math.Min(count, around + stride); at++) Try(at);
        return best;
    }
}
