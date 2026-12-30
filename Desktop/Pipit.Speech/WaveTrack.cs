using System.Buffers.Binary;

namespace Pipit.Speech;

// Capture and import give us 16 kHz WAV. Read only the requested interval
// so the memory used for audio is independent of the length of the meeting.
internal sealed class WaveTrack : IDisposable
{
    public const int Rate = 16000;
    private readonly FileStream stream;
    private readonly long start;
    private readonly long? fixedFrames;
    private readonly int channels;
    private readonly int frameSize;
    private readonly bool floatingPoint;

    public WaveTrack(string path, bool recording = false)
    {
        stream = new FileStream(path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete, 64 * 1024, FileOptions.RandomAccess);
        try
        {
            using var reader = new BinaryReader(stream, System.Text.Encoding.UTF8, leaveOpen: true);
            if (reader.ReadUInt32() != 0x46464952) throw InvalidWave();
            reader.ReadUInt32();
            if (reader.ReadUInt32() != 0x45564157) throw InvalidWave();
            while (stream.Position + 8 <= stream.Length)
            {
                uint tag = reader.ReadUInt32();
                long length = reader.ReadUInt32();
                long next = stream.Position + length + (length & 1);
                if (tag == 0x20746D66) // fmt
                {
                    if (length < 16) throw InvalidWave();
                    int type = reader.ReadUInt16();
                    channels = reader.ReadUInt16();
                    uint rate = reader.ReadUInt32();
                    reader.ReadUInt32();
                    frameSize = reader.ReadUInt16();
                    int bits = reader.ReadUInt16();
                    if (type == 0xFFFE && length >= 40)
                    {
                        stream.Seek(8, SeekOrigin.Current);
                        type = reader.ReadUInt16();
                    }
                    floatingPoint = type == 3 && bits == 32;
                    if (rate != Rate || channels is < 1 or > 2 || frameSize != channels * bits / 8 ||
                        (!floatingPoint && (type != 1 || bits != 16)))
                        throw InvalidWave();
                }
                if (tag == 0x61746164) // data
                {
                    if (frameSize == 0) throw InvalidWave();
                    start = stream.Position;
                    if (!recording)
                    {
                        if (length > stream.Length - start || length % frameSize != 0)
                            throw new InvalidDataException("The recording was interrupted. Recover it before transcribing.");
                        fixedFrames = length / frameSize;
                    }
                    return;
                }
                stream.Position = next;
            }
            throw InvalidWave();
        }
        catch
        {
            stream.Dispose();
            throw;
        }
    }

    private static InvalidDataException InvalidWave() =>
        new("Pipit needs a 16 kHz WAV recording. Try importing the original audio again.");

    // The capture writer updates the WAV header at stop. While it is running
    // count only complete frames that have already reached the file.
    public long Frames => fixedFrames ?? Math.Max(0, (stream.Length - start) / frameSize);
    public static double Seconds(long frames) => frames / (double)Rate;
    public static long Frame(double seconds) => checked((long)Math.Round(seconds * Rate));

    public float[] Read(long first, long length)
    {
        if (first < 0 || length < 0 || first > Frames || length > Frames - first)
            throw new ArgumentOutOfRangeException(nameof(length));

        var samples = new float[checked((int)length)];
        stream.Position = start + first * frameSize;
        Span<byte> block = stackalloc byte[8192];
        for (int offset = 0; offset < samples.Length;)
        {
            int frames = Math.Min(block.Length / frameSize, samples.Length - offset);
            stream.ReadExactly(block[..(frames * frameSize)]);
            for (int frame = 0; frame < frames; frame++)
            {
                float value = 0;
                for (int channel = 0; channel < channels; channel++)
                {
                    int index = frame * frameSize + channel * (frameSize / channels);
                    value += floatingPoint ? BinaryPrimitives.ReadSingleLittleEndian(block[index..]) :
                        BinaryPrimitives.ReadInt16LittleEndian(block[index..]) / 32768f;
                }
                samples[offset++] = float.IsFinite(value) ? Math.Clamp(value / channels, -1f, 1f) : 0;
            }
        }
        return samples;
    }

    public void Dispose() => stream.Dispose();
}
