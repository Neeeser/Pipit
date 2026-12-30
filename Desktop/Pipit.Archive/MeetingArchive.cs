namespace Pipit.Archive;

public sealed record TimedWord(double Start, double End, string Text);

public sealed record TranscriptTurn(double Start, double End, string Speaker, string Text,
    string Track = "remote", string? SpeakerId = null, IReadOnlyList<TimedWord>? Words = null);

public sealed record Meeting(string Id, string Directory, string Title, DateTimeOffset StartedAt,
    double DurationSeconds, string Source, string Provider, string State, bool IsArchived,
    string? Folder, IReadOnlyList<string> Participants, string? Error = null,
    string? MergedInto = null, IReadOnlyList<string>? Parts = null)
{
    public bool IsDesktopRecording { get; init; }
    public IReadOnlyList<string> LocalParticipants { get; init; } = [];
    public string AudioDirectory => Path.Combine(Directory, "raw", "audio");
    public string MicrophonePath => Path.Combine(AudioDirectory, "mic.wav");
    public string SystemPath => Path.Combine(AudioDirectory, "system.wav");
    public string RecordingPath => Path.Combine(Directory, "recording.m4a");
    public string NotesPath => Path.Combine(Directory, "notes.md");
    public string SummaryPath => Path.Combine(Directory, "summary.md");
    public string TranscriptPath => Path.Combine(Directory, "transcript.md");
}

public sealed record Person(string Name, int MeetingCount, DateTimeOffset LastSeen,
    IReadOnlyList<string> MeetingIds);

/// Root is the Pipit folder containing Meetings and Meetings/Folders. Calls are synchronous.
/// Keep the returned snapshot after mutations, which can change the path.
public sealed partial class MeetingArchive(string root)
{
    public string Root { get; } = Path.GetFullPath(root);
    private bool ReadOnly { get; init; }
    public bool IsReadOnly => ReadOnly;
    private bool IsMeetingsDirectory { get; init; }
    public static MeetingArchive OpenReadOnly(string root) => new(root) { ReadOnly = true };

    /// The CLI accepts the folder that contains years and named folders, even when the user renamed it.
    public static MeetingArchive OpenMeetingsDirectory(string path) =>
        new(path) { ReadOnly = true, IsMeetingsDirectory = true };

    public string CheckedPath(string path) => Check(path);
    /// Fast snapshot check for a single recording. For a conversation check each part.
    public bool CanEdit(Meeting meeting) => !ReadOnly && meeting.IsDesktopRecording;

    public bool HasTranscript(Meeting meeting)
    {
        lock (Gate) return File.Exists(TranscriptFile(meeting.Directory, "transcript.json"));
    }

    public static string DefaultRoot => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments, Environment.SpecialFolderOption.DoNotVerify),
        OperatingSystem.IsMacOS() ? "Pipit Desktop" : "Pipit");

    // Source is manual, in_person, imported, generic_call, google_meet, zoom, teams, slack_huddle or discord.
    public partial Meeting Create(string title, string source = "manual", DateTimeOffset? startedAt = null,
        IEnumerable<string>? participants = null, string? originalFilename = null);
    // A model download can trigger recovery while an import or live session is still writing.
    public (Meeting Meeting, IDisposable Hold) BeginRecording(string title, string source, DateTimeOffset startedAt,
        IEnumerable<string>? participants = null, string? originalFilename = null)
    {
        lock (Gate)
        {
            var meeting = Create(title, source, startedAt, participants, originalFilename);
            return (meeting, HoldRecording(meeting));
        }
    }

    public partial IReadOnlyList<Meeting> List(string? search = null, bool includeArchived = false,
        bool includeParts = false, CancellationToken cancellationToken = default);
    public partial Meeting Get(string id);
    public partial IReadOnlyList<Meeting> Interrupted();
    public partial Meeting SetState(Meeting meeting, string state, double? durationSeconds = null, string? error = null);
    public partial Meeting Rename(Meeting meeting, string title);
    public partial Meeting SetArchived(Meeting meeting, bool archived);
    public partial Meeting Move(Meeting meeting, string? folder);
    public partial IReadOnlyList<string> Folders();
    public partial void CreateFolder(string name);
    public partial string Trash(Meeting meeting);
    public partial Meeting Restore(string trashPath);

    public partial IReadOnlyList<TranscriptTurn> ReadTranscript(Meeting meeting);
    public partial Meeting SaveTranscript(Meeting meeting, IEnumerable<TranscriptTurn> turns);
    public partial Meeting RenameSpeaker(Meeting meeting, string oldName, string newName);
    public partial Meeting SetParticipants(Meeting meeting, IEnumerable<string> names);
    public partial string ReadNotes(Meeting meeting);
    public partial void SaveNotes(Meeting meeting, string text);
    public partial string ReadSummary(Meeting meeting);
    public partial void SaveSummary(Meeting meeting, string text);
    public partial IReadOnlyList<Person> People(bool includeArchived = false, CancellationToken cancellationToken = default);
    public partial void RenamePerson(string oldName, string newName);

    public partial bool CanTrim(Meeting meeting);
    public partial Task<Meeting> TrimAsync(Meeting meeting, double start, double end,
        Func<string, string, double, double, CancellationToken, Task> trimAudio, CancellationToken ct = default);
    public partial Meeting AppendRecording(Meeting meeting, Meeting completedRecording);
    public partial Meeting Merge(Meeting first, Meeting second);
    public partial Meeting Separate(Meeting part);
    public partial IReadOnlyList<Meeting> Recordings(Meeting meeting);
}
