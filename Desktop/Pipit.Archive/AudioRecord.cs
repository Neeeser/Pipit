using System.Buffers.Binary;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    private sealed record WaveInfo(string Track, string File, long DataStart, long FrameCount, int SampleRate)
    {
        public double Seconds => (double)FrameCount / SampleRate;
    }

    // Desktop capture writes one aligned PCM file per track. Imports can have
    // additional RIFF chunks, so locating "data" by a fixed offset loses samples.
    private WaveInfo Wave(string file, string track)
    {
        using var stream = File.OpenRead(Check(file));
        Span<byte> header = stackalloc byte[16];
        stream.ReadExactly(header[..12]);
        if (!header[..4].SequenceEqual("RIFF"u8) || !header[8..12].SequenceEqual("WAVE"u8))
            throw new InvalidDataException("This recording does not have a valid WAV header.");
        int rate = 0;
        while (stream.Position + 8 <= stream.Length)
        {
            stream.ReadExactly(header[..8]);
            uint size = BinaryPrimitives.ReadUInt32LittleEndian(header[4..]);
            var next = stream.Position + size + (size & 1);
            if (next > stream.Length) break;
            if (header[..4].SequenceEqual("fmt "u8) && size >= 16)
            {
                stream.ReadExactly(header);
                if (BinaryPrimitives.ReadUInt16LittleEndian(header) != 1 ||
                    BinaryPrimitives.ReadUInt16LittleEndian(header[2..]) != 1 ||
                    BinaryPrimitives.ReadUInt16LittleEndian(header[14..]) != 16)
                    throw new InvalidDataException("This recording needs 16-bit mono audio.");
                rate = BinaryPrimitives.ReadInt32LittleEndian(header[4..]);
            }
            else if (header[..4].SequenceEqual("data"u8) && rate > 0 && size % 2 == 0)
                return new WaveInfo(track, Path.GetFileName(file), stream.Position, size / 2, rate);
            stream.Position = next;
        }
        throw new InvalidDataException("The audio is incomplete. Try recovering the recording.");
    }

    private void SaveAudioRecord(Meeting meeting, JsonObject metadata)
    {
        var tracks = new List<WaveInfo>();
        foreach (var (file, track) in new[] { (meeting.MicrophonePath, "mic"), (meeting.SystemPath, "remote") })
            if (File.Exists(Check(file)) && Wave(file, track) is { FrameCount: > 0 } info) tracks.Add(info);
        if (tracks.Count == 0) return;
        var archive = new JsonObject { ["compactedAt"] = Now };
        foreach (var audio in tracks)
            archive[audio.Track] = Document(new
            {
                audio.File, audio.SampleRate, channelCount = 1, audio.FrameCount, audio.Seconds, firstFrameHostTime = 0
            });
        metadata["audioArchive"] = archive;
        var path = Raw(meeting.Directory, "manifest.jsonl");
        if (!File.Exists(Check(path))) Write(path, Manifest(meeting, tracks), replace: false);
    }

    private static string Manifest(Meeting meeting, List<WaveInfo> tracks)
    {
        var output = new StringBuilder();
        var start = meeting.StartedAt;
        var total = tracks.Max(item => item.Seconds);
        void Add<T>(string kind, double host, T fields)
        {
            var line = Document(fields);
            line["ev"] = kind;
            line["host"] = host;
            line["t"] = Stamp(start.AddSeconds(host));
            output.Append(line.ToJsonString()).Append('\n');
        }
        Add("session_start", 0, new
        {
            meetingID = meeting.Id, meeting.Source, segmentSeconds = total,
            appVersion = typeof(MeetingArchive).Assembly.GetName().Version?.ToString() ?? "desktop",
            processID = Environment.ProcessId
        });
        foreach (var audio in tracks)
            Add("segment_open", 0, new
            {
                audio.Track, index = 0, audio.File, firstFrameHostTime = 0,
                startFrame = 0, audio.SampleRate, channelCount = 1, reason = "start"
            });
        foreach (var audio in tracks.OrderBy(t => t.Seconds))
            Add("segment_close", audio.Seconds, new
            {
                audio.Track, index = 0, audio.FrameCount, byteCount = audio.FrameCount * 2,
                audio.Seconds, firstFrameHostTime = 0, reason = "stop"
            });
        Add("session_end", total, new
        {
            reason = "stop",
            micSeconds = tracks.Find(t => t.Track == "mic")?.Seconds ?? 0,
            remoteSeconds = tracks.Find(t => t.Track == "remote")?.Seconds ?? 0
        });
        return output.ToString();
    }

    private void TrimWave(string source, string destination, string track, double start, double end, CancellationToken ct)
    {
        var info = Wave(source, track);
        var from = Math.Min(info.FrameCount, checked((long)Math.Round(start * info.SampleRate)));
        var to = Math.Min(info.FrameCount, checked((long)Math.Round(end * info.SampleRate)));
        if (from >= to) throw new InvalidDataException("The selected range contains no audio. Choose a longer section.");
        using var input = File.OpenRead(Check(source));
        using var output = CreateFile(Check(destination));
        Span<byte> riff = stackalloc byte[44];
        var length = checked((uint)((to - from) * 2));
        "RIFF"u8.CopyTo(riff);
        BinaryPrimitives.WriteUInt32LittleEndian(riff[4..], length + 36);
        "WAVEfmt "u8.CopyTo(riff[8..]);
        BinaryPrimitives.WriteUInt32LittleEndian(riff[16..], 16);
        BinaryPrimitives.WriteUInt16LittleEndian(riff[20..], 1);
        BinaryPrimitives.WriteUInt16LittleEndian(riff[22..], 1);
        BinaryPrimitives.WriteInt32LittleEndian(riff[24..], info.SampleRate);
        BinaryPrimitives.WriteInt32LittleEndian(riff[28..], checked(info.SampleRate * 2));
        BinaryPrimitives.WriteUInt16LittleEndian(riff[32..], 2);
        BinaryPrimitives.WriteUInt16LittleEndian(riff[34..], 16);
        "data"u8.CopyTo(riff[36..]);
        BinaryPrimitives.WriteUInt32LittleEndian(riff[40..], length);
        output.Write(riff);
        input.Position = info.DataStart + from * 2;
        var buffer = new byte[65536];
        for (long remaining = length; remaining > 0;)
        {
            ct.ThrowIfCancellationRequested();
            int count = (int)Math.Min(remaining, buffer.Length);
            input.ReadExactly(buffer.AsSpan(0, count));
            output.Write(buffer, 0, count);
            remaining -= count;
        }
        output.Flush(flushToDisk: true);
    }
}
