using System.Buffers.Binary;
using System.Runtime.InteropServices;

namespace Pipit.Capture;

/// A fixed PCM layout lets live transcription read a range by position and lets recovery
/// reconstruct the lengths after a crash without decoding or rewriting the audio.
internal sealed class WaveTrack(Func<string, FileStream>? createFile = null) : IDisposable
{
    public const int Rate = 16_000;
    public const int HeaderLength = 44;
    public const int PreRollFrames = 15 * Rate;
    private const long MaxFrames = (uint.MaxValue - HeaderLength + 8L) / sizeof(short);
    private static readonly short[] Silence = new short[Rate];
    private readonly short[] ring = new short[PreRollFrames];
    private FileStream? output;
    private long firstFrame;
    private long lastCheckpoint;

    public long Position { get; private set; }
    public long Length => Math.Min(Position - firstFrame, output is null ? PreRollFrames : long.MaxValue);
    public float Peak { get; private set; }
    public bool HasSignal { get; private set; }
    public long Gaps { get; private set; }

    public void Append(long position, ReadOnlySpan<short> samples)
    {
        // A little timestamp jitter is normal. For larger gaps place the next words
        // where they belong and never write over audio that has already been saved.
        const int jitter = Rate / 500;
        if (position > Position + jitter)
        {
            if (Position != 0 && position - Position > Rate / 10) Gaps++;
            PadTo(position);
        }
        else if (position < Position - jitter)
        {
            samples = samples[(int)Math.Min(samples.Length, Position - position)..];
        }
        int peak = 0;
        foreach (var sample in samples) peak = Math.Max(peak, Math.Abs((int)sample));
        Peak = Math.Max(Peak, peak / 32768f);
        HasSignal |= peak != 0;
        Write(samples);
    }

    public float ReadPeak()
    {
        var peak = Peak;
        Peak = 0;
        return peak;
    }

    public void PadTo(long position)
    {
        if (output is null && position - Position >= PreRollFrames)
        {
            Array.Clear(ring);
            Position = position;
        }
        while (position > Position)
            Write(Silence.AsSpan(0, (int)Math.Min(Silence.Length, position - Position)));
    }

    private static FileStream Create(string path)
    {
        var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.Read };
        if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        return new FileStream(path, options);
    }

    public void Commit(string path)
    {
        if (output is not null) throw new InvalidOperationException("This recording is already being saved.");
        output = (createFile ?? Create)(path);
        firstFrame = Math.Max(0, Position - PreRollFrames);
        output.Write(Header(Length));
        int start = (int)(firstFrame % PreRollFrames);
        int count = (int)Length;
        int first = Math.Min(count, PreRollFrames - start);
        output.Write(MemoryMarshal.AsBytes(ring.AsSpan(start, first)));
        output.Write(MemoryMarshal.AsBytes(ring.AsSpan(0, count - first)));
        Array.Clear(ring);
        output.Flush(true);
        lastCheckpoint = Length;
    }

    private void Write(ReadOnlySpan<short> data)
    {
        if (output is null)
        {
            while (!data.IsEmpty)
            {
                int offset = (int)(Position % PreRollFrames);
                int count = Math.Min(data.Length, PreRollFrames - offset);
                data[..count].CopyTo(ring.AsSpan(offset));
                Position += count;
                data = data[count..];
            }
            return;
        }
        if (data.Length + Length > MaxFrames)
            throw new IOException("This recording has reached the WAV size limit. Start a new recording to continue.");
        output.Write(MemoryMarshal.AsBytes(data));
        Position += data.Length;
    }

    public void Checkpoint(bool durable)
    {
        if (output is null) return;
        if (lastCheckpoint == Length)
        {
            if (durable) output.Flush(true);
            return;
        }
        var end = output.Position;
        output.Position = 0;
        output.Write(Header(Length));
        output.Position = end;
        output.Flush(durable);
        lastCheckpoint = Length;
    }

    private static byte[] Header(long frames)
    {
        var bytes = checked((uint)(frames * sizeof(short)));
        byte[] header = new byte[HeaderLength];
        "RIFF"u8.CopyTo(header);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(4), checked(bytes + (HeaderLength - 8)));
        "WAVEfmt "u8.CopyTo(header.AsSpan(8));
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(16), 16);
        BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(20), 1);
        BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(22), 1);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(24), Rate);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(28), Rate * sizeof(short));
        BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(32), sizeof(short));
        BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(34), 16);
        "data"u8.CopyTo(header.AsSpan(36));
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(40), bytes);
        return header;
    }

    public static void Recover(string path)
    {
        if (!File.Exists(path)) return;
        if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("Pipit can't repair a link. Open the original recording folder.");
        using var file = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        Span<byte> header = stackalloc byte[HeaderLength];
        file.ReadExactly(header);
        long frames = (file.Length - HeaderLength) / sizeof(short);
        if (frames > MaxFrames) throw new InvalidDataException("The recording is too large for a WAV file.");
        var expected = Header(frames);
        if (!header[..4].SequenceEqual(expected.AsSpan(0, 4)) ||
            !header[8..40].SequenceEqual(expected.AsSpan(8, 32)))
            throw new InvalidDataException("Pipit can't repair this audio format. Keep the original file.");
        if (header.SequenceEqual(expected) && (file.Length & 1) == 0) return;
        file.SetLength(HeaderLength + frames * sizeof(short));
        file.Position = 0;
        file.Write(expected);
        file.Flush(true);
    }

    public void Dispose()
    {
        Array.Clear(ring);
        try { Checkpoint(true); }
        finally
        {
            output?.Dispose();
            output = null;
        }
    }
}
