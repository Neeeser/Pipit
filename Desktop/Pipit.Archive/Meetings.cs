using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    private static readonly string[] Stages =
        ["recording", "finalizing", "audio_safe", "transcribing", "diarizing", "resolving_speakers", "enriching", "complete"];

    private static string ProviderFor(string source) => source switch
    {
        "slack_huddle" => "slack",
        "google_meet" or "zoom" or "teams" or "discord" or "facetime" => source,
        "manual" or "in_person" or "imported" or "generic_call" => "unknown",
        _ => throw new ArgumentException("Choose a recording source.")
    };

    private static JsonArray Roster(IEnumerable<string> names, JsonArray? existing = null)
    {
        var result = new JsonArray();
        foreach (var name in names.Select(OneLine).Where(name => name.Length != 0).Distinct(Names))
        {
            var match = existing?.FirstOrDefault(person => Names.Equals(Field(person, "displayName"), name));
            result.Add(match?.DeepClone() ?? Document(new
            {
                id = Guid.NewGuid().ToString(), displayName = name, origin = "human", isLocalUser = false
            }));
        }
        return result;
    }

    public partial Meeting Create(string title, string source, DateTimeOffset? startedAt, IEnumerable<string>? participants,
        string? originalFilename)
    {
        lock (Gate)
        {
            var provider = ProviderFor(source);
            var start = startedAt ?? DateTimeOffset.Now;
            var label = source switch
            {
                "manual" => "Manual recording",
                "in_person" => "In-person meeting",
                "imported" => "Imported recording",
                _ => "Call"
            };
            title = OneLine(title);
            var titles = Document(new { timestampFallback = $"{label}, {start:g}" });
            if (title.Length != 0)
                titles[source == "imported" ? "filename" : provider == "unknown" ? "human" : "provider"] = title;
            var directory = Destination(Month(start), DirectoryName(title.Length == 0 ? label : title, start));
            var id = $"{start.ToString("yyyy-MM-dd-HHmm", Invariant)}-{source.Replace('_', '-')}-{Guid.NewGuid():N}";
            var metadata = Document(new
            {
                schemaVersion = 1, id, directoryName = Path.GetFileName(directory), source, provider,
                createdAt = Now, startedAt = Stamp(start), durationSeconds = 0.0, titles,
                participants = Roster(participants ?? []),
                processing = new { state = "recording", updatedAt = Now, attempts = new JsonObject(),
                    completedStages = new JsonArray(), skippedForMissingKey = false },
                runs = new[] { new { id = Guid.NewGuid().ToString(), startedAt = Stamp(start),
                    durationSeconds = 0.0, wasInterrupted = false } },
                absorbedMeetingIDs = new JsonArray(), captureWarnings = new JsonArray(), hadOtherAudibleTabs = false,
                desktopArchiveVersion = 1
            });
            if (originalFilename != null)
                metadata["importedOriginalFilename"] = ValidateName(originalFilename);
            MakeDirectory(Raw(directory, "audio"));
            if (source == "imported") MakeDirectory(Raw(directory, "original"));
            Write(MetadataPath(directory), metadata, replace: false);
            return Snapshot(directory, metadata);
        }
    }

    private static string DisplayTitle(JsonNode metadata)
    {
        var titles = Object(metadata, "titles");
        foreach (var key in new[] { "human", "provider", "calendar", "meetingCode", "filename", "ai", "window", "timestampFallback" })
            if (Field(titles, key) is { } value && !string.IsNullOrWhiteSpace(value)) return value;
        return "Untitled meeting";
    }

    private Meeting Snapshot(string directory, JsonObject metadata, bool desktopLayout = true)
    {
        var desktopVersion = metadata["desktopArchiveVersion"]?.GetValue<int>();
        if (metadata["schemaVersion"]?.GetValue<int>() != 1 || desktopVersion is not (null or 1))
            throw new InvalidDataException("This meeting uses a different file format. Check for a Pipit update.");
        var processing = Object(metadata, "processing");
        var parent = Path.GetDirectoryName(directory)!;
        string? folder = Path.GetDirectoryName(parent) == FoldersRoot ? Path.GetFileName(parent) : null;
        var roster = ArrayOf(metadata, "participants").OfType<JsonObject>();
        var participants = roster.Select(person => Required(person, "displayName")).Distinct(Names).ToArray();
        var parts = ArrayOf(metadata, "absorbedMeetingIDs").OfType<JsonValue>()
            .Select(item => item.GetValue<string>()).Distinct().ToArray();
        var seconds = Number(metadata, "durationSeconds");
        if (!double.IsFinite(seconds) || seconds < 0) throw new InvalidDataException("The recording length is invalid.");
        return new Meeting(Required(metadata, "id"), directory, DisplayTitle(metadata),
            Date(metadata, "startedAt").ToLocalTime(), seconds, Required(metadata, "source"), Required(metadata, "provider"),
            Required(processing, "state"), metadata["archivedAt"] != null, folder, participants,
            Field(processing["lastFailure"], "message"), Field(metadata, "mergedIntoMeetingID"), parts)
        {
            IsDesktopRecording = desktopLayout && desktopVersion == 1,
            LocalParticipants = roster.Where(person => person["isLocalUser"]?.GetValue<bool>() == true)
                .Select(person => Required(person, "displayName")).Distinct(Names).ToArray()
        };
    }

    private string ReadMetadataPath(string directory)
    {
        // Swift gives .pipit precedence over raw. Its tracks link can point outside
        // the archive and may be gone. Only read the metadata beside that link.
        var hidden = Check(Path.Combine(directory, ".pipit"));
        if (Directory.Exists(hidden)) return Check(Path.Combine(hidden, "metadata.json"));
        if (File.Exists(hidden)) throw new InvalidDataException("Pipit cannot read this meeting’s folder.");
        var path = Check(MetadataPath(directory));
        if (File.Exists(path)) return path;
        var legacy = Check(Path.Combine(directory, "metadata.json"));
        return File.Exists(legacy) ? legacy : path;
    }

    private Meeting Load(string directory)
    {
        var path = ReadMetadataPath(directory);
        var meeting = Snapshot(directory, ReadJson(path), path == MetadataPath(directory));
        if (meeting.IsDesktopRecording && File.Exists(Check(Raw(directory, TrimJournal))))
        {
            if (ReadOnly) throw new InvalidOperationException("Open Pipit to finish trimming this meeting.");
            RecoverTrim(directory);
            meeting = Snapshot(directory, ReadJson(path));
        }
        // Paths passed to the media player and transcriber must satisfy the same boundary as our own reads.
        Check(meeting.RecordingPath);
        if (meeting.IsDesktopRecording)
        {
            Check(meeting.MicrophonePath);
            Check(meeting.SystemPath);
        }
        return meeting;
    }

    private IEnumerable<string> MeetingDirectories()
    {
        foreach (var year in Directories(MeetingsRoot))
        {
            if (year != FoldersRoot && !(Path.GetFileName(year).Length == 4 && Path.GetFileName(year).All(char.IsAsciiDigit)))
                continue;
            foreach (var month in Directories(year))
            foreach (var directory in Directories(month))
            {
                yield return directory;
                var parts = Path.Combine(directory, "Parts");
                if (Directory.Exists(parts) && !IsLink(parts))
                    foreach (var part in Directories(parts)) yield return part;
            }
        }
    }

    // A single damaged meeting should not make the rest of the archive disappear.
    private IEnumerable<Meeting> Scan(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        foreach (var path in MeetingDirectories())
        {
            cancellationToken.ThrowIfCancellationRequested();
            Meeting meeting;
            try { meeting = Load(path); }
            catch (Exception error) when (Unreadable(error)) { continue; }
            yield return meeting;
        }
    }

    private bool Matches(Meeting meeting, string query, CancellationToken cancellationToken)
    {
        bool Match(string text)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return text.Contains(query, StringComparison.OrdinalIgnoreCase);
        }
        if (Match(meeting.Title) || Match(meeting.Source) || Match(meeting.Folder ?? "") ||
            meeting.Participants.Any(Match)) return true;
        foreach (var path in new[] { meeting.NotesPath, meeting.SummaryPath, meeting.TranscriptPath })
        {
            try { if (File.Exists(Check(path)) && File.ReadLines(path).Any(Match)) return true; }
            catch (Exception error) when (Unreadable(error)) { }
        }
        return false;
    }

    public partial IReadOnlyList<Meeting> List(string? search, bool includeArchived, bool includeParts, CancellationToken cancellationToken)
    {
        lock (Gate)
        {
            var meetings = Scan(cancellationToken).ToArray();
            var query = search?.Trim();
            var byId = meetings.ToLookup(m => m.Id);
            var list = new List<Meeting>();
            foreach (var m in meetings)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (!includeArchived && m.IsArchived) continue;
                if (!includeParts && m.MergedInto != null && byId[m.MergedInto].Any(owner => owner.Parts!.Contains(m.Id)))
                    continue;
                var linked = m.Parts!.SelectMany(id => byId[id]).Where(part => part.MergedInto == m.Id).ToArray();
                if (!string.IsNullOrEmpty(query) && !Matches(m, query, cancellationToken) &&
                    !linked.Any(part => Matches(part, query, cancellationToken)))
                    continue;
                list.Add(includeParts || linked.Length == 0 ? m : m with
                {
                    DurationSeconds = m.DurationSeconds + linked.Sum(part => part.DurationSeconds),
                    Participants = m.Participants.Concat(linked.SelectMany(part => part.Participants)).Distinct(Names).ToArray()
                });
            }
            return list.OrderByDescending(m => m.StartedAt).ThenBy(m => m.Id).ToArray();
        }
    }

    public partial Meeting Get(string id)
    {
        lock (Gate)
            return Scan().SingleOrDefault(m => m.Id == id)
                ?? throw new FileNotFoundException("Pipit could not find this meeting. Check your meetings folder.");
    }

    private Meeting Current(Meeting meeting)
    {
        var directory = Check(meeting.Directory);
        if (File.Exists(ReadMetadataPath(directory)))
        {
            var current = Load(directory);
            if (current.Id == meeting.Id && Path.GetRelativePath(MeetingsRoot, directory).Split(Path.DirectorySeparatorChar)
                is { Length: 3 or 5 } elements && elements[0] != ".." && !elements[0].StartsWith('.')) return current;
        }
        return Get(meeting.Id);
    }

    private void RequireEditable(Meeting meeting, bool checkParts = true)
    {
        RequireWritable();
        if (!CanEdit(meeting) || (checkParts && (meeting.MergedInto != null || meeting.Parts?.Count > 0) &&
            !Recordings(meeting).All(CanEdit)))
            throw new InvalidOperationException("Open this meeting in Pipit for Mac to edit it.");
        if (Trimming.Contains(meeting.Directory))
            throw new InvalidOperationException("Wait for Pipit to finish trimming this meeting.");
    }

    private JsonObject Editable(Meeting meeting, bool checkParts = true)
    {
        RequireEditable(meeting, checkParts);
        return ReadJson(MetadataPath(meeting.Directory));
    }

    private Meeting SaveMetadata(Meeting meeting, JsonObject metadata)
    {
        Write(MetadataPath(meeting.Directory), metadata);
        return Snapshot(meeting.Directory, metadata);
    }

    public partial IReadOnlyList<Meeting> Interrupted()
    {
        lock (Gate)
        {
            if (ReadOnly) return [];
            var all = Scan().ToArray();
            RecoverLinks(all);
            var byId = all.ToLookup(m => m.Id);
            bool CanResume(Meeting item)
            {
                if (!CanEdit(item) || item.State is "complete" or "failed" || HeldRecordings.Contains(item.Directory) ||
                    byId[item.Id].Count() != 1) return false;
                var owners = byId[item.MergedInto ?? item.Id];
                if (owners.Count() != 1) return false;
                var owner = owners.Single();
                // Finishing one part also regenerates its owner's transcript.
                // Only recover a complete, unambiguous set of desktop recordings.
                return CanEdit(owner) && owner.MergedInto == null &&
                    (item.Id == owner.Id || owner.Parts!.Contains(item.Id)) &&
                    owner.Parts!.All(id => byId[id].Count() == 1 &&
                        byId[id].Single() is { } child && child.MergedInto == owner.Id && CanEdit(child));
            }
            return all.Where(CanResume).ToArray();
        }
    }

    public partial Meeting SetState(Meeting meeting, string state, double? durationSeconds, string? error)
    {
        lock (Gate)
        {
            var index = Array.IndexOf(Stages, state);
            if (index < 0 && state != "failed") throw new ArgumentException("Unknown processing step.");
            if (durationSeconds is double seconds && (!double.IsFinite(seconds) || seconds < 0))
                throw new ArgumentOutOfRangeException(nameof(durationSeconds));
            var current = Current(meeting);
            var metadata = Editable(current);
            var processing = Object(metadata, "processing");
            processing["state"] = state;
            processing["updatedAt"] = Now;
            if (state == "failed")
            {
                var stage = current.State == "failed" ? Field(processing, "failedStage") ?? "transcribing" : current.State;
                processing["failedStage"] = stage;
                processing["lastFailure"] = Document(new
                {
                    stage, message = error ?? "Pipit could not finish this meeting. Try again.",
                    isRetryable = true, occurredAt = Now
                });
            }
            else
            {
                processing.Remove("failedStage");
                processing.Remove("lastFailure");
                processing["completedStages"] = Values(Stages.Take(index + (state == "complete" ? 1 : 0)));
            }
            if (durationSeconds != null || (metadata["endedAt"] == null && index >= 2))
            {
                var length = durationSeconds ?? current.DurationSeconds;
                var end = Stamp(current.StartedAt.AddSeconds(length));
                metadata["durationSeconds"] = length;
                metadata["endedAt"] = end;
                if (ArrayOf(metadata, "runs") is [JsonObject run])
                {
                    run["durationSeconds"] = length;
                    run["endedAt"] = end;
                    run["endReason"] = current.Source == "imported" ? "imported" : "stopped";
                }
            }
            if (index >= 2 && metadata["desktopArchiveVersion"] != null &&
                metadata["audioArchive"] == null)
                SaveAudioRecord(current, metadata);
            return SaveMetadata(current, metadata);
        }
    }

    public partial Meeting Rename(Meeting meeting, string title)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            Object(metadata, "titles")["human"] = CleanName(title);
            var updated = SaveMetadata(current, metadata);
            if (current.MergedInto == null && CanMoveTogether(current) &&
                Field(metadata, "directoryName") == Path.GetFileName(current.Directory))
                updated = Relocate(updated, metadata, Path.GetDirectoryName(current.Directory)!,
                    DirectoryName(updated.Title, updated.StartedAt), current.Folder);
            RefreshMarkdown(updated);
            return updated;
        }
    }

    public partial Meeting SetArchived(Meeting meeting, bool archived)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            if (archived) metadata["archivedAt"] = Now;
            else metadata.Remove("archivedAt");
            return SaveMetadata(current, metadata);
        }
    }

    public partial Meeting SetParticipants(Meeting meeting, IEnumerable<string> names)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            metadata["participants"] = Roster(names, ArrayOf(metadata, "participants"));
            return SaveMetadata(current, metadata);
        }
    }

    public partial string ReadNotes(Meeting meeting) { lock (Gate) return TextIfPresent(Current(meeting).NotesPath); }
    public partial string ReadSummary(Meeting meeting) { lock (Gate) return TextIfPresent(Current(meeting).SummaryPath); }
    public partial void SaveNotes(Meeting meeting, string text)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            RequireEditable(current);
            Write(current.NotesPath, text);
        }
    }

    public partial void SaveSummary(Meeting meeting, string text) => StoreSummary(meeting, text, replace: true);

    public bool TrySaveSummaryIfMissing(Meeting meeting, string text) => StoreSummary(meeting, text, replace: false);

    private bool StoreSummary(Meeting meeting, string text, bool replace)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            if (!replace && File.Exists(Check(current.SummaryPath))) return false;
            // An editor outside Pipit can save a summary between our check and
            // the final rename. Only an explicit user edit may replace it.
            try { Write(current.SummaryPath, text, replace); }
            catch (IOException) when (!replace && File.Exists(Check(current.SummaryPath))) { return false; }
            metadata.Remove("summaryNeedsRewrite");
            metadata.Remove("summaryRewriteGivenUp");
            // Desktop summaries are written for the recording selected in the editor.
            metadata.Remove("summaryCoversParts");
            if (current.Parts?.Count > 0) metadata["summaryNeedsRewrite"] = true;
            SaveMetadata(current, metadata);
            return true;
        }
    }
}
