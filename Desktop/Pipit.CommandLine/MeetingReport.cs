using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Pipit.Archive;

namespace Pipit.CommandLine;

// Match schema version 1 of the Mac CLI. An absent file has no JSON key.
internal sealed class MeetingReport(MeetingArchive archive)
{
    private const int SchemaVersion = 1;
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        WriteIndented = true
    };

    private sealed record Entry(bool Archived, string Directory, double DurationSeconds, string? Folder,
        bool HasTranscript, string Id, string ProcessingState, string Provider, string Source, string StartedAt, string Title);
    private sealed record Files(string Directory, string? Notes, string? Recording, string? Summary, string? Transcript);
    private sealed record Participant(bool IsLocalUser, string Name);

    public string Render(Invocation request) => request.Command switch
    {
        Command.Root when request.Json => Encode(new { root = archive.CheckedPath(archive.Root), schemaVersion = SchemaVersion }),
        Command.Root => Commands.Plain(archive.CheckedPath(archive.Root)) + "\n",
        Command.List => List(request),
        Command.Show => Show(request.Id!, request.Json),
        _ => throw new ArgumentOutOfRangeException(nameof(request))
    };

    private static string Encode<T>(T report) => JsonSerializer.Serialize(report, Json) + "\n";

    private string List(Invocation request)
    {
        IEnumerable<Meeting> meetings = archive.List(includeArchived: request.Archived);
        if (request.Since is { } date)
            meetings = meetings.Where(m => DateOnly.FromDateTime(m.StartedAt.LocalDateTime) >= date);
        if (request.Folder is { } folder)
            meetings = meetings.Where(m => string.Equals(m.Folder, folder, StringComparison.OrdinalIgnoreCase));
        if (request.Title is { } title)
            meetings = meetings.Where(m => m.Title.Contains(title, StringComparison.CurrentCultureIgnoreCase));
        if (request.Limit is int limit) meetings = meetings.Take(limit);
        return request.Json
            ? Encode(new { meetings = meetings.Select(Describe), root = archive.Root, schemaVersion = SchemaVersion })
            : string.Concat(meetings.Select(Row));
    }

    private string Show(string id, bool json)
    {
        var candidates = archive.List(includeArchived: true).Where(m => m.Id.StartsWith(id, StringComparison.Ordinal)).ToArray();
        var exact = candidates.Where(m => m.Id == id).ToArray();
        var matches = exact.Length != 0 ? exact : candidates;
        if (matches.Length == 0)
            throw new InvalidOperationException($"No meeting matches {id}. Run `pipit meetings list` to see the IDs.");
        if (matches.Length > 1)
            throw new InvalidOperationException($"{id} matches {matches.Length} meetings. Use more of the ID.");
        var selected = matches[0];
        var parts = archive.Recordings(selected);
        var primary = parts[0];
        var participants = primary.Participants.Select(name =>
            new Participant(primary.LocalParticipants.Contains(name), name)).ToArray();
        var recordings = parts.Select(Recording).ToArray();
        return json
            ? Encode(new { meeting = Describe(selected), participants, recordings, schemaVersion = SchemaVersion })
            : Detail(selected, participants, recordings);
    }

    private Entry Describe(Meeting meeting) => new(meeting.IsArchived, meeting.Directory, meeting.DurationSeconds,
        meeting.Folder, HasTranscript(meeting), meeting.Id,
        meeting.State, meeting.Provider, meeting.Source,
        meeting.StartedAt.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture), meeting.Title);

    private Files Recording(Meeting meeting) => new(meeting.Directory, Existing(meeting.NotesPath),
        Existing(meeting.RecordingPath), Existing(meeting.SummaryPath), Existing(meeting.TranscriptPath));

    private bool HasTranscript(Meeting meeting)
    {
        try { return archive.HasTranscript(meeting); }
        catch (InvalidDataException) { return false; }
    }

    private string? Existing(string path)
    {
        try { return File.Exists(archive.CheckedPath(path)) ? path : null; }
        catch (InvalidDataException) { return null; }
    }

    private static string Day(Meeting meeting) =>
        meeting.StartedAt.LocalDateTime.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);

    private static string Duration(Meeting meeting)
    {
        var seconds = checked((long)Math.Round(meeting.DurationSeconds, MidpointRounding.AwayFromZero));
        if (seconds < 60) return $"{seconds}s";
        if (seconds < 3600) return $"{seconds / 60}m";
        return $"{seconds / 3600}h{seconds / 60 % 60:00}m";
    }

    private static string Row(Meeting meeting) => string.Join('\t', Commands.Plain(meeting.Id), Day(meeting),
        Duration(meeting), Commands.Plain(meeting.State), Commands.Plain(meeting.Title)) + "\n";

    private static string Detail(Meeting meeting, Participant[] people, Files[] recordings)
    {
        List<string> lines = [
            $"id: {meeting.Id}", $"title: {meeting.Title}", $"started: {Day(meeting)}",
            $"duration: {Duration(meeting)}", $"state: {meeting.State}"
        ];
        if (meeting.Folder != null) lines.Add($"folder: {meeting.Folder}");
        if (people.Length != 0) lines.Add($"participants: {string.Join(", ", people.Select(p => p.Name))}");
        foreach (var part in recordings)
        {
            lines.Add($"directory: {part.Directory}");
            if (part.Transcript != null) lines.Add($"  transcript: {part.Transcript}");
            if (part.Summary != null) lines.Add($"  summary: {part.Summary}");
            if (part.Notes != null) lines.Add($"  notes: {part.Notes}");
            if (part.Recording != null) lines.Add($"  recording: {part.Recording}");
        }
        return string.Join('\n', lines.Select(Commands.Plain)) + "\n";
    }
}
