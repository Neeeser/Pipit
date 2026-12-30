using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    private sealed record Line(string Id, double Start, double End, string Track, string? RawSpeakerLabel,
        string SpeakerKey, string Text, string ChunkID, string Model, TimedWord[]? Words);

    private static string LineId(string chunk, string track, double start, double end) =>
        FormattableString.Invariant($"{chunk}-{track}-{Math.Round(start * 1000, MidpointRounding.AwayFromZero):000000}-{Math.Round(end * 1000, MidpointRounding.AwayFromZero):000000}");

    private static string ChunkId(string track) => $"{track}_chunk_001";
    private static string SpeakerKey(string track, string label) => label == "local" ||
        label.Contains("_speaker_", StringComparison.Ordinal) || label.StartsWith("sensor_", StringComparison.Ordinal)
        ? label : $"{ChunkId(track)}_speaker_{label}";

    private static bool Anonymous(string name) => name is "You" or "Me" or "Unattributed" or "Participant" or "Speaker" ||
        name.StartsWith("Speaker ", StringComparison.Ordinal) && int.TryParse(name[8..], out _);

    private string TranscriptFile(string directory, string name)
    {
        var parent = Path.GetDirectoryName(ReadMetadataPath(directory))!;
        return Check(Path.Combine(parent, name));
    }

    private JsonObject SpeakerMap(string directory)
    {
        var path = TranscriptFile(directory, "speakers.map.json");
        var map = File.Exists(path) ? ReadJson(path) : new JsonObject { ["version"] = 2 };
        map["entries"] ??= new JsonObject();
        map["utteranceOverrides"] ??= new JsonArray();
        map["lineCuts"] ??= new JsonArray();
        map["clearedKeys"] ??= new JsonArray();
        return map;
    }

    private Line[] Lines(string directory)
    {
        var path = TranscriptFile(directory, "transcript.json");
        if (!File.Exists(path)) return [];
        var lines = ReadJson(path)["utterances"]?.Deserialize<Line[]>(Json)
            ?? throw new InvalidDataException("Pipit cannot read this transcript. Check the meeting folder.");
        foreach (var line in lines)
        {
            if (line is null || line.SpeakerKey == null || line.Text == null || line.Track is not ("mic" or "remote") ||
                !double.IsFinite(line.Start) || !double.IsFinite(line.End) ||
                line.Words?.Any(word => word == null || word.Text == null) == true)
                throw new InvalidDataException("Pipit cannot read this transcript. Check the meeting folder.");
        }
        return lines;
    }

    private static bool SameTrack(Line line, JsonObject entry) => Field(entry, "track") == line.Track &&
        (Field(entry, "chunkID") is not { } chunk || chunk == line.ChunkID);

    private static string JoinWords(TimedWord[] words) =>
        (words.Skip(1).Any(w => w.Text.Length > 0 && char.IsWhiteSpace(w.Text[0]))
            ? string.Concat(words.Select(w => w.Text)) : string.Join(' ', words.Select(w => w.Text))).Trim();

    private static IEnumerable<Line> Divide(Line line, JsonArray cuts)
    {
        if (line.Words is not { Length: > 1 } words || cuts.Count == 0)
        {
            yield return line;
            yield break;
        }
        var from = 0;
        foreach (var cut in cuts.OfType<JsonObject>().Where(cut => SameTrack(line, cut))
            .Select(cut => Number(cut, "atSeconds")).Where(at => at > line.Start && at < line.End).Order())
        {
            var edge = Array.FindIndex(words, w => w.Start >= cut);
            if (edge <= from) continue;
            yield return Piece(from, edge);
            from = edge;
        }
        yield return from == 0 ? line : Piece(from, words.Length);

        Line Piece(int first, int pastLast)
        {
            var part = words[first..pastLast];
            var start = first == 0 ? line.Start : part[0].Start;
            var end = pastLast == words.Length ? line.End : part[^1].End;
            return line with { Words = part, Text = JoinWords(part), Start = start, End = end };
        }
    }

    // Match the Swift reader. A correction should survive a later split without
    // changing the other speaker in a neighbouring, partially overlapping turn.
    private static bool Covers(Line line, JsonObject correction)
    {
        if (!SameTrack(line, correction)) return false;
        var end = Math.Max(line.Start + 0.001, line.End);
        if (correction["startSeconds"] == null || correction["endSeconds"] == null)
        {
            var anchor = Number(correction, "anchorSeconds");
            return anchor >= line.Start && anchor < end;
        }
        var start = Number(correction, "startSeconds");
        var finish = Math.Max(start + 0.001, Number(correction, "endSeconds"));
        var overlap = Math.Min(end, finish) - Math.Max(line.Start, start);
        return overlap >= 0.5 * Math.Min(end - line.Start, finish - start);
    }

    private static IEnumerable<(Line Line, string Name, JsonObject? Assignment)> Resolve(Line[] lines, JsonObject map)
    {
        var numbers = new Dictionary<string, int>();
        var overrides = ArrayOf(map, "utteranceOverrides").OfType<JsonObject>()
            .OrderByDescending(entry => Field(entry, "createdAt"), StringComparer.Ordinal).ToArray();
        var entries = Object(map, "entries");
        foreach (var line in lines.SelectMany(item => Divide(item, ArrayOf(map, "lineCuts"))))
        {
            var key = line.SpeakerKey;
            var fallback = key switch
            {
                "local" => "You",
                _ when key.EndsWith("unattributed", StringComparison.Ordinal) => "Unattributed",
                _ when key.StartsWith("sensor_", StringComparison.Ordinal) => "Participant",
                _ => $"Speaker {(numbers.TryGetValue(key, out int number) ? number : numbers[key] = numbers.Count + 1)}"
            };
            var assignment = overrides.FirstOrDefault(item => Covers(line, item))?["assignment"]?.AsObject()
                ?? entries[key]?.AsObject();
            yield return (line, Field(assignment, "displayName") ?? fallback, assignment);
        }
    }

    private IEnumerable<TranscriptTurn> Turns(string directory)
    {
        foreach (var (line, name, _) in Resolve(Lines(directory), SpeakerMap(directory)))
            yield return new TranscriptTurn(line.Start, line.End, name, line.Text, line.Track,
                line.SpeakerKey == SpeakerKey(line.Track, line.RawSpeakerLabel ?? "") ?
                    line.RawSpeakerLabel : line.SpeakerKey, line.Words);
    }

    public partial IReadOnlyList<TranscriptTurn> ReadTranscript(Meeting meeting)
    {
        lock (Gate) return Turns(Current(meeting).Directory).ToArray();
    }

    public partial Meeting SaveTranscript(Meeting meeting, IEnumerable<TranscriptTurn> turns) =>
        SaveTranscript(meeting, turns, "desktop");

    public Meeting SaveTranscript(Meeting meeting, IEnumerable<TranscriptTurn> turns, string model)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            var map = SpeakerMap(current.Directory);
            var entries = Object(map, "entries");
            var lines = new List<Line>();
            var keys = new Dictionary<(string, string), string>();
            foreach (var turn in turns.OrderBy(turn => turn.Start))
            {
                if (turn.Track is not ("mic" or "remote") || !ValidSpan(turn.Start, turn.End) ||
                    turn.Words?.Any(w => !ValidSpan(w.Start, w.End)) == true)
                    throw new InvalidDataException("Pipit could not save these speech timings. Try transcribing again.");
                var speaker = CleanName(turn.Speaker);
                if (!keys.TryGetValue((turn.Track, speaker), out var fallback))
                    keys[(turn.Track, speaker)] = fallback = $"{turn.Track}-{keys.Count + 1}";
                var label = string.IsNullOrWhiteSpace(turn.SpeakerId) ? fallback : turn.SpeakerId;
                var key = SpeakerKey(turn.Track, label);
                var chunk = ChunkId(turn.Track);
                if (Field(entries[key], "origin") != "human" && !ArrayOf(map, "clearedKeys").Any(n => n?.GetValue<string>() == key))
                    entries[key] = Document(new { displayName = speaker, origin = key == "local" ? "deterministic" :
                        Anonymous(speaker) ? "anonymous_voice" : "voice_profile" });
                lines.Add(new Line(LineId(chunk, turn.Track, turn.Start, turn.End), turn.Start, turn.End,
                    turn.Track, label, key, turn.Text, chunk, model, turn.Words?.ToArray()));
            }

            var rawFile = Raw(current.Directory, "transcript.raw.json");
            if (!File.Exists(Check(rawFile)))
                Write(rawFile, RawTranscript(lines, current.DurationSeconds), replace: false);
            Write(Raw(current.Directory, "speakers.map.json"), map);
            Write(Raw(current.Directory, "transcript.json"), Canonical(lines));
            var participants = current.Participants.Concat(Resolve(lines.ToArray(), map).Where(item =>
                item.Line.SpeakerKey != "local" && !Anonymous(item.Name)).Select(item => item.Name));
            metadata["participants"] = Roster(participants, ArrayOf(metadata, "participants"));
            var updated = SaveMetadata(current, metadata);
            RefreshMarkdown(updated);
            return updated;
        }
    }

    private static bool ValidSpan(double start, double end) =>
        double.IsFinite(start) && double.IsFinite(end) && start >= 0 && end >= start;

    private static JsonObject Canonical(IEnumerable<Line> lines) =>
        Document(new { version = 1, generatedAt = Now, utterances = lines });

    private static JsonObject RawTranscript(IEnumerable<Line> lines, double seconds) =>
        Document(new
        {
            version = 1,
            chunks = lines.GroupBy(line => line.Track).Select(group => new
            {
                id = ChunkId(group.Key), track = group.Key, timelineOffset = 0,
                durationSeconds = Math.Max(seconds, group.Max(line => line.End)), model = group.First().Model,
                responseFormat = "segments", purpose = "words",
                segments = group.Select(line => new { line.Start, line.End, line.Text, speaker = line.RawSpeakerLabel, line.Words })
            })
        });

    private static string TimeCode(double value)
    {
        var whole = (long)Math.Max(0, value);
        var minutes = $"{whole / 60 % 60:00}:{whole % 60:00}";
        return whole < 3600 ? minutes : $"{whole / 3600}:{minutes}";
    }

    private string Markdown(Meeting primary, IReadOnlyList<Meeting> recordings)
    {
        var seconds = recordings.Sum(m => m.DurationSeconds);
        var output = new StringBuilder($"# {primary.Title}\n\n{primary.StartedAt:f} · {TimeCode(seconds)}");
        if (recordings.Count > 1) output.Append($" · {recordings.Count} parts");
        output.Append('\n');
        double elapsed = 0;
        for (var index = 0; index < recordings.Count; index++)
        {
            var item = recordings[index];
            if (recordings.Count > 1) output.Append($"\n## Part {index + 1} · {item.StartedAt:t}\n");
            string? previous = null;
            foreach (var turn in Turns(item.Directory))
            {
                var speaker = recordings.Count > 1 && turn.Speaker.StartsWith("Speaker ", StringComparison.Ordinal)
                    ? $"{turn.Speaker}, part {index + 1}" : turn.Speaker;
                if (speaker != previous) output.Append($"\n**{speaker}** · {TimeCode(elapsed + turn.Start)}\n");
                output.Append(turn.Text).Append('\n');
                previous = speaker;
            }
            elapsed += item.DurationSeconds;
        }
        return output.ToString();
    }

    private void RefreshMarkdown(Meeting meeting, bool separated = false)
    {
        if (meeting.MergedInto != null)
        {
            Write(meeting.TranscriptPath, Markdown(meeting, [meeting]));
            meeting = Get(meeting.MergedInto);
        }
        var parts = meeting.Parts is { Count: > 0 } ? Recordings(meeting) : [meeting];
        // A joined transcript may be the first file here when speech models
        // weren't yet installed for this recording. Remove the detached words.
        if (parts.Any(m => HasTranscript(m)) || (separated && File.Exists(Check(meeting.TranscriptPath))))
            Write(meeting.TranscriptPath, Markdown(meeting, parts));
    }
}
