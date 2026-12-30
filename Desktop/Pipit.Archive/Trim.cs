using System.Text.Json;
using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    private const string TrimJournal = "desktop.trim.json";
    private static readonly string[] TrimReplacements =
    [
        "recording.m4a", "raw/audio/mic.wav", "raw/audio/system.wav", "raw/audio/mic.cleaned.wav",
        "raw/desktop.markers.json", "raw/desktop.speakers.json", "raw/manifest.jsonl",
        "raw/transcript.raw.json", "raw/speakers.map.json", "raw/transcript.json", "transcript.md", "raw/metadata.json"
    ];

    public partial bool CanTrim(Meeting meeting)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            if (!CanEdit(current) || !CanMove(current) || current.Source == "imported" || current.State != "complete" || current.MergedInto != null ||
                current.Parts?.Count > 0 || Trimming.Contains(current.Directory) ||
                !File.Exists(current.MicrophonePath) || !File.Exists(current.RecordingPath)) return false;
            var metadata = ReadJson(ReadMetadataPath(current.Directory));
            if (ArrayOf(metadata, "runs").Count != 1 ||
                metadata["cleanedMic"] != null || (File.Exists(current.TranscriptPath) &&
                    !File.Exists(TranscriptFile(current.Directory, "transcript.json")))) return false;
            return KnownOriginals(current);
        }
    }

    // An additional copy of a track or transcript could still contain discarded speech.
    private bool KnownOriginals(Meeting current, string? staging = null) =>
        KnownFiles(current.AudioDirectory, ["mic.wav", "mic.cleaned.wav", "system.wav"]) &&
        KnownFiles(Path.Combine(current.Directory, "raw"), ["audio", "metadata.json", "manifest.jsonl",
            "speakers.map.json", "transcript.raw.json", "transcript.json", "summary.json", "folder.suggestion.json",
            "desktop.markers.json", "desktop.speakers.json", "desktop.rejoin"], staging) &&
        KnownFiles(current.Directory, ["recording.m4a", "notes.md", "transcript.md", "summary.md", "raw", "Parts"]) &&
        (!Directory.Exists(Path.Combine(current.Directory, "Parts")) ||
            !Directory.EnumerateFileSystemEntries(Path.Combine(current.Directory, "Parts")).Any());

    private bool KnownFiles(string path, string[] names, string? staging = null) =>
        Directory.EnumerateFileSystemEntries(Check(path)).All(file => !IsLink(file) &&
            (file == staging || ((names.Contains(Path.GetFileName(file)) || Path.GetFileName(file) is ".DS_Store" or "desktop.ini") &&
                Directory.Exists(file) == (Path.GetFileName(file) is "audio" or "raw" or "Parts"))));

    public partial async Task<Meeting> TrimAsync(Meeting meeting, double start, double end,
        Func<string, string, double, double, CancellationToken, Task> trimAudio, CancellationToken ct)
    {
        string staging;
        Meeting current;
        lock (Gate)
        {
            current = Current(meeting);
            if (!CanTrim(current))
                throw new InvalidOperationException("Choose a finished, single recording made on this computer.");
            if (!ValidSpan(start, end) || end <= start || end > current.DurationSeconds + 0.001)
                throw new ArgumentException("Choose a range inside this recording.");
            staging = MakeDirectory(Raw(current.Directory, $".trim-{Guid.NewGuid():N}"));
            Trimming.Add(current.Directory);
        }
        var committed = false;
        try
        {
            var kept = current with
            {
                Directory = staging, StartedAt = current.StartedAt.AddSeconds(start), DurationSeconds = end - start
            };
            MakeDirectory(kept.AudioDirectory);
            await trimAudio(current.RecordingPath, kept.RecordingPath, start, end, ct).ConfigureAwait(false);
            if (new FileInfo(Check(kept.RecordingPath)).Length <= 44)
                throw new InvalidDataException("Pipit could not verify the shortened recording. The original is unchanged.");
            await Task.Run(() =>
            {
                TrimWave(current.MicrophonePath, kept.MicrophonePath, "mic", start, end, ct);
                if (File.Exists(current.SystemPath)) TrimWave(current.SystemPath, kept.SystemPath, "remote", start, end, ct);
                var cleaned = Path.Combine(current.AudioDirectory, "mic.cleaned.wav");
                if (File.Exists(cleaned)) TrimWave(cleaned, Path.Combine(kept.AudioDirectory, "mic.cleaned.wav"),
                    "mic", start, end, ct);
                PrepareTrim(current, kept, start, end);
            }, ct).ConfigureAwait(false);
            lock (Gate)
            {
                ct.ThrowIfCancellationRequested();
                if (!KnownOriginals(current, staging) ||
                    TrimReplacements.Any(file => File.Exists(Path.Combine(current.Directory, file)) &&
                        !File.Exists(Check(Path.Combine(staging, file)))))
                    throw new InvalidOperationException("The files changed while Pipit was trimming. The originals are unchanged.");
                // After this write a restart must finish the same replacements, even on cancellation.
                Write(Raw(current.Directory, TrimJournal), Document(new { id = current.Id, folder = Path.GetFileName(staging) }),
                    replace: false);
                committed = true;
                RecoverTrim(current.Directory);
                return Load(current.Directory);
            }
        }
        finally
        {
            lock (Gate) Trimming.Remove(current.Directory);
            if (!committed && Directory.Exists(Check(staging))) Directory.Delete(staging, recursive: true);
        }
    }

    private void PrepareTrim(Meeting current, Meeting kept, double start, double end)
    {
        var metadata = ReadJson(MetadataPath(current.Directory));
        foreach (var events in new[] { "desktop.markers.json", "desktop.speakers.json" })
        {
            var source = Raw(current.Directory, events);
            if (!File.Exists(Check(source))) continue;
            var moved = new JsonArray();
            var input = JsonNode.Parse(File.ReadAllBytes(source))?.AsArray()
                ?? throw new InvalidDataException("Pipit could not read the timing of a saved marker.");
            foreach (var entry in input.OfType<JsonObject>())
            {
                var key = entry.ContainsKey("seconds") ? "seconds" : "Seconds";
                var seconds = entry[key]?.GetValue<double>() ??
                    throw new InvalidDataException("Pipit could not read the timing of a saved marker.");
                if (seconds < start || seconds >= end) continue;
                entry[key] = seconds - start;
                moved.Add(entry.DeepClone());
            }
            Write(Raw(kept.Directory, events), moved);
        }
        metadata["startedAt"] = Stamp(kept.StartedAt);
        metadata["endedAt"] = Stamp(current.StartedAt.AddSeconds(end));
        metadata["durationSeconds"] = kept.DurationSeconds;
        metadata["trimmedAt"] = Now;
        metadata.Remove("descriptionText");
        Object(metadata, "titles").Remove("ai");
        if (ArrayOf(metadata, "runs") is [JsonObject run])
            foreach (var key in new[] { "startedAt", "endedAt", "durationSeconds" })
                run[key] = metadata[key]?.DeepClone();
        SaveAudioRecord(kept, metadata);
        Write(MetadataPath(kept.Directory), metadata);
        var map = SpeakerMap(current.Directory);
        ClipCorrections(map, start, end);
        Write(Raw(kept.Directory, "speakers.map.json"), map);
        if (File.Exists(TranscriptFile(current.Directory, "transcript.json")))
        {
            var lines = Lines(current.Directory).Select(line => Clip(line, start, end)).OfType<Line>().ToArray();
            Write(Raw(kept.Directory, "transcript.json"), Canonical(lines));
            var updated = kept with { Title = DisplayTitle(metadata) };
            Write(kept.TranscriptPath, Markdown(updated, [updated]));
        }
        var raw = Raw(current.Directory, "transcript.raw.json");
        if (File.Exists(Check(raw)))
        {
            var document = ReadJson(raw);
            foreach (var chunk in ArrayOf(document, "chunks").OfType<JsonObject>())
            {
                if (Number(chunk, "timelineOffset") != 0 || chunk["text"] != null || chunk["rawResponseFile"] != null)
                    throw new InvalidOperationException("Open this recording on the computer that transcribed it to trim it.");
                var segments = ArrayOf(chunk, "segments").OfType<JsonObject>().Select(segment =>
                {
                    var line = new Line("", Number(segment, "start"), Number(segment, "end"),
                        Required(chunk, "track"), Field(segment, "speaker"), "", Required(segment, "text"),
                        Required(chunk, "id"), Required(chunk, "model"), segment["words"]?.Deserialize<TimedWord[]>(Json));
                    return Clip(line, start, end);
                }).OfType<Line>().Select(line =>
                    Document(new { line.Start, line.End, line.Text, speaker = line.RawSpeakerLabel, line.Words }));
                chunk["segments"] = new JsonArray(segments.ToArray());
                chunk["durationSeconds"] = kept.DurationSeconds;
            }
            Write(Raw(kept.Directory, "transcript.raw.json"), document);
        }
    }

    private static Line? Clip(Line line, double start, double end)
    {
        if (line.End <= start || line.Start >= end) return null;
        var left = Math.Max(0, line.Start - start);
        var right = Math.Min(line.End, end) - start;
        var words = line.Words;
        var text = line.Text;
        if (line.Words is { Length: > 0 })
        {
            words = line.Words.Where(word => word.Start >= start && word.Start < end && word.End <= end)
                .Select(word => word with { Start = word.Start - start, End = word.End - start }).ToArray();
            if (words.Length == 0) return null;
            // A recognizer can return times for only some words in this line.
            // Keep the full text only when the entire line survived the cut.
            if (line.Start < start || line.End > end || words.Length != line.Words.Length) text = JoinWords(words);
        }
        else if (line.Start < start || line.End > end)
        {
            // Without word times there is no way to guarantee a partial line excludes discarded speech.
            return null;
        }
        return line with
        {
            Start = left, End = right, Words = words, Text = text, Id = LineId(line.ChunkID, line.Track, left, right)
        };
    }

    private static void ClipCorrections(JsonObject map, double start, double end)
    {
        foreach (var key in new[] { "lineCuts", "utteranceOverrides" })
        {
            var entries = ArrayOf(map, key);
            for (int i = entries.Count - 1; i >= 0; i--)
            {
                var item = entries[i]!.AsObject();
                if (item["startSeconds"] != null && item["endSeconds"] != null)
                {
                    var left = Math.Max(start, Number(item, "startSeconds"));
                    var right = Math.Min(end, Number(item, "endSeconds"));
                    if (right <= left) { entries.RemoveAt(i); continue; }
                    item["startSeconds"] = left - start;
                    item["endSeconds"] = right - start;
                    item["anchorSeconds"] = (left + right) / 2 - start;
                }
                else
                {
                    var name = key == "lineCuts" ? "atSeconds" : "anchorSeconds";
                    var time = Number(item, name);
                    if (time < start || time >= end) entries.RemoveAt(i);
                    else item[name] = time - start;
                }
            }
        }
    }

    // Every target is fixed by this app. A journal from an imported folder cannot name an arbitrary file.
    private void RecoverTrim(string directory)
    {
        var journal = Raw(directory, TrimJournal);
        if (!File.Exists(journal)) return;
        var record = ReadJson(journal);
        var metadata = ReadJson(MetadataPath(directory));
        var folder = Required(record, "folder");
        if (!folder.StartsWith(".trim-", StringComparison.Ordinal) || !Guid.TryParseExact(folder[6..], "N", out _) ||
            Required(record, "id") != Required(metadata, "id") || metadata["desktopArchiveVersion"]?.GetValue<int>() != 1)
            throw new InvalidDataException("Pipit could not verify an unfinished trim. Check the meeting folder.");
        var staging = Check(Raw(directory, folder));
        if (!Directory.Exists(staging))
            throw new InvalidDataException("Pipit could not find the shortened files. Check the meeting folder.");
        var stagedMetadata = Check(MetadataPath(staging));
        var cut = File.Exists(stagedMetadata) ? ReadJson(stagedMetadata) : metadata;
        if (Required(cut, "id") != Required(metadata, "id") || cut["trimmedAt"] == null)
            throw new InvalidDataException("Pipit could not verify the shortened recording. Check the meeting folder.");
        foreach (var relative in TrimReplacements)
        {
            var source = Check(Path.Combine(staging, relative));
            if (File.Exists(source)) File.Move(source, Check(Path.Combine(directory, relative)), overwrite: true);
        }
        foreach (var relative in new[] { "summary.md", "raw/summary.json", "raw/folder.suggestion.json" })
            File.Delete(Check(Path.Combine(directory, relative)));
        File.Delete(journal);
        foreach (var empty in new[] { Raw(staging, "audio"), Path.Combine(staging, "raw"), staging })
            if (Directory.Exists(empty) && !Directory.EnumerateFileSystemEntries(empty).Any()) Directory.Delete(empty);
    }
}
