using System.Buffers.Binary;
using Pipit.Speech;

namespace Pipit.CloudSpeech;

internal readonly record struct AudioUpload(int Frames, byte[]? Audio)
{
    // Twelve minutes of mono PCM16 at 16 kHz takes 23.04 MB. That leaves
    // room for the WAV and multipart headers under OpenAI's 25 MB limit.
    internal const int TimedFrames = 12 * 60 * WaveTrack.Rate;
    internal const int TextFrames = 60 * WaveTrack.Rate;

    public static WaveTrack Open(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
            throw new OpenAISpeechException("An audio track is missing. Restore the recording before transcribing it.");
        if (File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint))
            throw new OpenAISpeechException("Open the original recording before sending audio to OpenAI.");
        return new WaveTrack(path);
    }

    public static AudioUpload Read(WaveTrack wave, long first, OpenAISpeechModel model, CancellationToken token)
    {
        // Text-only responses carry no timing data. Shorter chunks let the
        // player jump to the actual interval submitted for each section.
        int limit = model == OpenAISpeechModel.Transcribe ? TextFrames : TimedFrames;
        int frames = (int)Math.Min(wave.Frames - first, limit);
        if (wave.Frames - first > limit)
        {
            int tail = limit - 6 * WaveTrack.Rate;
            frames = tail + SpeechTimeline.QuietSplit(wave.Read(first + tail, limit - tail));
        }

        // Rebuild the WAV so metadata, file paths and trailing chunks from
        // imported recordings can never leave this computer.
        var bytes = new byte[44 + 2 * frames];
        using var writer = new BinaryWriter(new MemoryStream(bytes));
        writer.Write("RIFF"u8);
        writer.Write(bytes.Length - 8);
        writer.Write("WAVEfmt "u8);
        writer.Write(16);
        writer.Write((short)1);
        writer.Write((short)1);
        writer.Write(WaveTrack.Rate);
        writer.Write(2 * WaveTrack.Rate);
        writer.Write((short)2);
        writer.Write((short)16);
        writer.Write("data"u8);
        writer.Write(2 * frames);
        bool silent = true;
        int position = 44;
        for (int i = 0; i < frames; i += WaveTrack.Rate)
        {
            token.ThrowIfCancellationRequested();
            var samples = wave.Read(first + i, Math.Min(WaveTrack.Rate, frames - i));
            foreach (float sample in samples)
            {
                short pcm = (short)Math.Clamp(MathF.Round(sample * 32768), short.MinValue, short.MaxValue);
                if (pcm != 0) silent = false;
                BinaryPrimitives.WriteInt16LittleEndian(bytes.AsSpan(position, 2), pcm);
                position += 2;
            }
        }
        return new(frames, silent ? null : bytes);
    }
}
