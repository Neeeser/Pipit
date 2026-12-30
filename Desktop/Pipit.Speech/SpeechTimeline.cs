using System.Text;

namespace Pipit.Speech;

internal readonly record struct LabeledWord(SpeechWord Word, string Speaker, string Id, SpeechTrack Track);

internal static class SpeechTimeline
{
    // Decode nearby speech together to give the model context. Keep enough
    // quiet audio around each passage to catch initial and trailing consonants.
    public static IEnumerable<SpanOfSpeech> Passages(IReadOnlyList<SpanOfSpeech> spans, long frames)
    {
        const int pad = WaveTrack.Rate / 5;
        for (int i = 0; i < spans.Count; i++)
        {
            long start = Math.Max(0, spans[i].First - pad);
            long end = spans[i].End;
            while (i + 1 < spans.Count && spans[i + 1].First - end < 2 * WaveTrack.Rate)
                end = Math.Max(end, spans[++i].End);
            yield return new(start, Math.Min(frames, end + pad));
        }
    }

    public static (int First, int End) LivePassage(ReadOnlySpan<float> audio, IReadOnlyList<SpanOfSpeech> speech)
    {
        const int Second = WaveTrack.Rate;
        int length = audio.Length;
        int first = (int)Math.Max(0, speech[0].First - Second / 5);
        // A short pause ends the phrase. Continuous speakers get a
        // partial sentence at the quietest nearby boundary every few seconds.
        int count = (int)speech.LastOrDefault(s => s.End <= length - Second / 2).End;
        if (count == 0)
        {
            if (audio.Length < 8 * Second) return default;
            // A backlog may consist mostly of quiet followed by the start
            // of speech. Consume only the quiet and keep the onset and its pad.
            if (speech[0].First >= 5 * Second) return (first, first);
            count = 5 * Second + QuietSplit(audio[(5 * Second)..]);
        }
        else count += Second / 10;

        return (first, count);
    }

    public static int QuietSplit(ReadOnlySpan<float> audio)
    {
        // Place an unavoidable cut in the quietest 20 ms near the middle.
        int width = Math.Min(320, audio.Length / 4);
        int best = audio.Length / 2;
        double lowest = double.PositiveInfinity;
        for (int i = audio.Length / 3; i + width < 2 * audio.Length / 3; i += Math.Max(1, width))
        {
            double energy = 0;
            foreach (float sample in audio.Slice(i, width)) energy += sample * sample;
            if (energy >= lowest) continue;
            lowest = energy;
            best = i + width / 2;
        }
        return best;
    }

    // Both tracks use the recording clock. Match unshifted words against
    // their own track's speakers before shifting them onto the shared clock.
    public static IEnumerable<LabeledWord> Label(IEnumerable<SpeechWord> words, SpeechTrack track,
        double offset, string? owner, IReadOnlyList<SpanOfSpeech> speakers,
        IReadOnlyDictionary<int, string> names)
    {
        int cursor = 0;
        foreach (SpeechWord word in words.OrderBy(w => w.StartSeconds))
        {
            var shifted = new SpeechWord(word.Text, word.StartSeconds + offset, word.EndSeconds + offset);
            if (owner != null)
            {
                yield return new(shifted, owner, "local", track);
                continue;
            }

            long first = WaveTrack.Frame(word.StartSeconds);
            long end = Math.Max(first + 1, WaveTrack.Frame(word.EndSeconds));
            while (cursor < speakers.Count && speakers[cursor].End < first - WaveTrack.Rate) cursor++;
            long best = -WaveTrack.Rate;
            int label = 0;
            for (int i = cursor; i < speakers.Count && speakers[i].First < end + WaveTrack.Rate; i++)
            {
                SpanOfSpeech span = speakers[i];
                long score = Math.Min(end, span.End) - Math.Max(first, span.First);
                if (score <= best) continue;
                best = score;
                label = span.Speaker;
            }
            // An empty result can contain several voices. Don't train a voice from an entire track.
            string name = label == 0 ? "Unattributed" : names.GetValueOrDefault(label) ?? $"Speaker {label}";
            string id = track == SpeechTrack.Microphone ? $"mic-{label}" : $"remote-{label}";
            yield return new(shifted, name, id, track);
        }
    }

    public static IReadOnlyList<SpeechTurn> Assemble(IEnumerable<LabeledWord> words)
    {
        var turns = new List<SpeechTurn>();
        LabeledWord? current = null;
        var group = new List<SpeechWord>();
        double end = 0;
        void Flush()
        {
            if (current is not { } old) return;
            turns.Add(new(old.Speaker, group[0].StartSeconds, end, Join(group), group.ToArray(), old.Track, old.Id));
            group.Clear();
            end = 0;
        }

        foreach (LabeledWord next in words.OrderBy(w => w.Word.StartSeconds))
        {
            if (current is { } prior && (prior.Id != next.Id || prior.Track != next.Track ||
                next.Word.StartSeconds - end > 1.5 || next.Word.StartSeconds - group[0].StartSeconds >= 30))
                Flush();
            current = next;
            group.Add(next.Word);
            end = Math.Max(end, next.Word.EndSeconds);
        }
        Flush();
        return turns;
    }

    private static string Join(IEnumerable<SpeechWord> words)
    {
        var text = new StringBuilder();
        foreach (var word in words)
        {
            string piece = word.Text.Trim();
            if (piece.Length == 0) continue;
            if (text.Length > 0 && !".,?!:;…’')]}，。！？、".Contains(piece[0]) &&
                !"([{‘“".Contains(text[^1]) && !(NoSpace(text[^1]) && NoSpace(piece[0])))
                text.Append(' ');
            text.Append(piece);
        }
        return text.ToString();
    }

    private static bool NoSpace(char character) =>
        character is >= '\u3000' and <= '\u30ff' or >= '\u3400' and <= '\u9fff' or >= '\uff01' and <= '\uff65';
}
