using System.Runtime.InteropServices;

namespace Pipit.Speech;

internal readonly record struct SpanOfSpeech(long First, long End, int Speaker = 0)
{
    public long Length => End - First;
}

internal sealed class ModelSession : IDisposable
{
    private readonly CancellationToken token;
    private readonly Action<nint> close;
    private GCHandle cancellation;
    private nint model;
    private nint session;

    [UnmanagedCallersOnly]
    private static byte Stop(nint context) =>
        GCHandle.FromIntPtr(context).Target is CancellationToken { IsCancellationRequested: true }
            ? (byte)1 : (byte)0;

    public unsafe ModelSession(SpeechAssets assets, string name, CancellationToken token, bool live = false)
    {
        this.token = token;
        token.ThrowIfCancellationRequested();
        Native.Initialize(assets);
        Native.InitLoad(out var load);
        load.Backend = 1; // A CPU path also works on machines with no graphics driver.
        int threads = Math.Clamp(Environment.ProcessorCount / 2, 1, 4);
        var role = new Native.RoleOptions { Size = Size<Native.RoleOptions>(), Threads = threads };
        close = name switch
        {
            SpeechAssets.Speech => Native.Close,
            SpeechAssets.Separation => Native.CloseSpeakers,
            SpeechAssets.Detection => Native.CloseDetection,
            _ => throw new ArgumentException("Unknown speech model.", nameof(name))
        };
        try
        {
            Check(Native.Load(assets.FilePath(name), in load, out model));
            cancellation = GCHandle.Alloc(token);
            nint context = GCHandle.ToIntPtr(cancellation);
            nint callback = (nint)(delegate* unmanaged<nint, byte>)&Stop;
            switch (name)
            {
                case SpeechAssets.Speech:
                    Native.InitSession(out var options);
                    options.Threads = threads;
                    Check(Native.Open(model, in options, out session));
                    Native.CancelSpeech(session, callback, context);
                    break;
                case SpeechAssets.Separation:
                    Check(Native.OpenSpeakers(model, in role, out session));
                    Native.CancelSpeakers(session, callback, context);
                    Check(Native.StartSeparation(session, live));
                    break;
                case SpeechAssets.Detection:
                    role.Threads = 1;
                    Check(Native.OpenDetection(model, in role, out session));
                    Native.CancelDetection(session, callback, context);
                    break;
            }
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    private static ulong Size<T>() where T : unmanaged => (ulong)Marshal.SizeOf<T>();
    private void Check(int status) => Native.Check(status, token);

    public void Dispose()
    {
        if (session != 0) close(session);
        if (model != 0) Native.FreeModel(model);
        if (cancellation.IsAllocated) cancellation.Free();
        session = model = 0;
    }

    public List<SpanOfSpeech> Detect(ReadOnlySpan<float> audio, long first)
    {
        if (audio.Length == 0) return [];
        Native.InitDetection(out var options);
        // Leave short acknowledgments in. Group speech for the recognizer later.
        options.MinimumSpeechMs = 64;
        options.MinimumSilenceMs = 160;
        options.PaddingMs = 64;
        Check(Native.Detect(session, audio, audio.Length, in options));
        var result = new Native.VadResult { Size = Size<Native.VadResult>() };
        Check(Native.DetectionResult(session, ref result));
        var spans = new List<SpanOfSpeech>(result.Segments);
        for (int i = 0; i < result.Segments; i++)
        {
            var segment = new Native.VadSegment { Size = Size<Native.VadSegment>() };
            Check(Native.GetDetection(session, i, ref segment));
            spans.Add(new(first + segment.StartSample, first + segment.EndSample));
        }
        return spans;
    }

    public void FeedSpeakers(ReadOnlySpan<float> audio) =>
        Check(Native.FeedSpeakers(session, audio, audio.Length));

    public List<SpanOfSpeech> Speakers(bool finish)
    {
        if (finish) Check(Native.FlushSpeakers(session));
        int count = Native.SpeakerSegments(session);
        var spans = new List<SpanOfSpeech>(count);
        for (int i = 0; i < count; i++)
        {
            var row = new Native.SpeakerSegment { Size = Size<Native.SpeakerSegment>() };
            Check(Native.GetSpeaker(session, i, ref row));
            if (row.Speaker > 0 && row.EndMs > row.StartMs)
                spans.Add(new(row.StartMs * 16, row.EndMs * 16, row.Speaker));
        }
        return spans.OrderBy(s => s.First).ToList();
    }

    public List<SpeechWord> Transcribe(ReadOnlySpan<float> audio, double start, string? language)
    {
        token.ThrowIfCancellationRequested();
        if (audio.Length < 320) return [];
        Native.InitRun(out var options);
        options.Timestamps = 3; // TRANSCRIBE_TIMESTAMPS_WORD
        options.Language = Marshal.StringToCoTaskMemUTF8(language);
        int status;
        try { status = Native.Run(session, audio, audio.Length, in options); }
        finally { Marshal.FreeCoTaskMem(options.Language); }

        // Repeating or truncated output means the rest of the phrase went
        // missing. Retry with a different boundary before reading any output.
        if (status is 18 or 19 && audio.Length > WaveTrack.Rate * 2)
        {
            int middle = SpeechTimeline.QuietSplit(audio);
            var first = Transcribe(audio[..middle], start, language);
            first.AddRange(Transcribe(audio[middle..], start + WaveTrack.Seconds(middle), language));
            return first;
        }
        Check(status);
        int count = Native.WordCount(session);
        var words = new List<SpeechWord>(count);
        double end = start + WaveTrack.Seconds(audio.Length);
        for (int i = 0; i < count; i++)
        {
            var row = new Native.Word { Size = Size<Native.Word>() };
            Check(Native.GetWord(session, i, ref row));
            string text = Marshal.PtrToStringUTF8(row.Text)?.Trim() ?? "";
            if (text.Length == 0) continue;
            double wordStart = Math.Clamp(start + row.StartMs / 1000.0, start, end);
            double wordEnd = Math.Clamp(start + row.EndMs / 1000.0, wordStart, end);
            words.Add(new(text, wordStart, wordEnd));
        }
        if (words.Count == 0)
        {
            string text = Marshal.PtrToStringUTF8(Native.Text(session))?.Trim() ?? "";
            if (text.Length != 0) words.Add(new(text, start, end));
        }
        return words;
    }
}
