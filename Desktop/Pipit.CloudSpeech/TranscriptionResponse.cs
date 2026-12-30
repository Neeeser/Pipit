using System.Text.Json;
using Pipit.Speech;

namespace Pipit.CloudSpeech;

internal sealed class SpeakerLabels(SpeechTrack track, string? owner)
{
    private readonly Dictionary<string, int> aliases = new(StringComparer.Ordinal);
    private int next;
    public SpeechTrack Track => track;

    // The same provider label can mean somebody else in the next request.
    public void BeginChunk() => aliases.Clear();

    public (string Name, string Id) Resolve(string? speaker)
    {
        if (owner != null) return (owner, "local");
        string prefix = track == SpeechTrack.Microphone ? "mic-" : "remote-";
        if (speaker == null) return ("Unattributed", prefix + "0");
        if (!aliases.TryGetValue(speaker, out int number))
            aliases.Add(speaker, number = ++next);
        return ($"Speaker {number}", prefix + number);
    }
}

internal sealed class TranscriptionResponse
{
    internal sealed record Segment(double? Start, double? End, string? Text, string? Speaker);
    internal sealed record TimedWord(double? Start, double? End, string? Word);
    public string? Text { get; init; }
    public Segment[]? Segments { get; init; }
    public TimedWord[]? Words { get; init; }
    public JsonElement? Error { get; init; }

    private static readonly JsonSerializerOptions Options = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase, MaxDepth = 16 };

    public static TranscriptionResponse Parse(ReadOnlySpan<byte> data) =>
        JsonSerializer.Deserialize<TranscriptionResponse>(data, Options) is { Error: null } response
            ? response : throw Invalid();

    internal static OpenAISpeechException Invalid() =>
        new("OpenAI returned an incomplete transcript. Your recording is safe. Try again or transcribe offline.");

    public IEnumerable<SpeechTurn> Turns(OpenAISpeechModel model, SpeakerLabels labels, double offset, double duration)
    {
        labels.BeginChunk();
        if (model == OpenAISpeechModel.Transcribe)
        {
            if (Text == null) throw Invalid();
            if (!string.IsNullOrWhiteSpace(Text))
            {
                var (name, id) = labels.Resolve(null);
                yield return new(name, offset, offset + duration, Text.Trim(), [], labels.Track, id);
            }
            yield break;
        }

        if (Segments == null || Segments.Any(s => s == null)) throw Invalid();
        if (Segments.Length == 0)
        {
            if (!string.IsNullOrWhiteSpace(Text) || Words is { Length: > 0 }) throw Invalid();
            yield break;
        }
        var segments = Segments.OrderBy(s => s.Start).ToArray();
        var words = new List<SpeechWord>?[segments.Length];
        if (model == OpenAISpeechModel.Whisper)
        {
            if (Words is not { Length: > 0 } || Words.Any(w => w == null)) throw Invalid();
            int index = 0;
            foreach (var word in Words.OrderBy(w => w.Start))
            {
                if (string.IsNullOrWhiteSpace(word.Word)) throw Invalid();
                var (first, last) = Times(word.Start, word.End, duration);
                while (index + 1 < segments.Length && segments[index + 1].Start <= first) index++;
                (words[index] ??= []).Add(new(word.Word.Trim(), offset + first, offset + last));
            }
        }

        for (int i = 0; i < segments.Length; i++)
        {
            var segment = segments[i];
            if (string.IsNullOrWhiteSpace(segment.Text)) throw Invalid();
            var (first, last) = Times(segment.Start, segment.End, duration);
            string? speaker = null;
            if (model == OpenAISpeechModel.Diarize)
            {
                if (string.IsNullOrWhiteSpace(segment.Speaker)) throw Invalid();
                speaker = segment.Speaker;
            }
            var (name, id) = labels.Resolve(speaker);
            yield return new(name, offset + first, offset + last, segment.Text.Trim(), words[i] ?? [], labels.Track, id);
        }
    }

    private static (double Start, double End) Times(double? start, double? end, double duration)
    {
        // The service rounds times to the nearest frame. Limit those
        // rounding errors to the actual track and reject invalid intervals.
        if (start is not double a || end is not double b || !double.IsFinite(a) || !double.IsFinite(b) ||
            a < 0 || a > duration || b < a || b > duration + 0.25)
            throw Invalid();
        return (a, Math.Min(b, duration));
    }
}
