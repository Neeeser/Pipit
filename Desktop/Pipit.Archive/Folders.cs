using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    public partial IReadOnlyList<string> Folders()
    {
        lock (Gate)
            return Directories(FoldersRoot).Select(path => Path.GetFileName(path)!).Order(Names).ToArray();
    }

    public partial void CreateFolder(string name)
    {
        lock (Gate)
        {
            var folder = ValidateName(name);
            var folders = Folders();
            if (folders.Contains(folder, Names))
                throw new IOException("A folder already has this name. Choose another name.");
            var path = MakeDirectory(Path.Combine(FoldersRoot, folder));
            Write(Path.Combine(path, "folder.json"), Document(new
            {
                schemaVersion = 1, name = folder, about = "", tintIndex = folders.Count % 6,
                rule = new { calendarSeriesIDs = new JsonArray(), weekdays = new JsonArray(), participants = new JsonArray() },
                filesAutomatically = false, createdAt = Now
            }), replace: false);
        }
    }

    private static readonly HashSet<string> HeldRecordings = new(Names);

    // A saved meeting can be waiting for a model, or actively mixing. Keep paths stable during I/O.
    public IDisposable HoldRecording(Meeting meeting)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            RequireEditable(current);
            if (current.Directory != meeting.Directory ||
                !HeldRecordings.Add(current.Directory))
                throw new InvalidOperationException("This recording moved or is busy. Reopen it and try again.");
            return new Hold(current.Directory);
        }
    }

    private sealed class Hold(string directory) : IDisposable
    {
        private bool released;
        public void Dispose()
        {
            lock (Gate)
            {
                if (released) return;
                HeldRecordings.Remove(directory);
                released = true;
            }
        }
    }

    private static bool CanMove(Meeting meeting) =>
        (meeting.State is "complete" or "failed" || (meeting.State == "audio_safe" && File.Exists(meeting.RecordingPath))) &&
        !Trimming.Contains(meeting.Directory) && !HeldRecordings.Contains(meeting.Directory);

    private bool CanMoveTogether(Meeting meeting) =>
        CanMove(meeting) && (meeting.Parts is not { Count: > 0 } || Recordings(meeting).All(CanMove));

    private void RequireMovable(Meeting meeting)
    {
        RequireEditable(meeting);
        if (meeting.MergedInto != null)
            throw new InvalidOperationException("Separate this recording before moving it.");
        if (!CanMoveTogether(meeting))
            throw new InvalidOperationException("Wait for Pipit to finish recording or processing this meeting.");
    }

    private string ParentFor(Meeting meeting, string? folder)
    {
        if (folder == null) return Month(meeting.StartedAt);
        var name = ValidateName(folder);
        var existing = Folders().FirstOrDefault(value => Names.Equals(value, name));
        if (existing == null) throw new DirectoryNotFoundException("This folder no longer exists. Choose another folder.");
        return Path.Combine(FoldersRoot, existing);
    }

    private Meeting Relocate(Meeting meeting, JsonObject metadata, string parent, string name, string? folder)
    {
        var current = meeting.Directory;
        var target = Names.Equals(Path.Combine(parent, name), current) ? current : Destination(parent, name);
        if (Field(metadata, "directoryName") == Path.GetFileName(current))
            metadata["directoryName"] = Path.GetFileName(target);
        if (folder == null) metadata.Remove("folderName");
        else metadata["folderName"] = folder;
        if (target == current) return SaveMetadata(meeting, metadata);
        Directory.Move(current, target);
        try { return SaveMetadata(meeting with { Directory = target }, metadata); }
        catch
        {
            Directory.Move(target, current);
            throw;
        }
    }

    public partial Meeting Move(Meeting meeting, string? folder)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            RequireMovable(current);
            var metadata = Editable(current);
            if (Names.Equals(current.Folder, folder)) return current;
            var parent = ParentFor(current, folder);
            if (current.Folder != null)
            {
                var removed = ArrayOf(metadata, "removedFromFolders").OfType<JsonValue>()
                    .Select(item => item.GetValue<string>()).Append(current.Folder).Distinct(Names);
                metadata["removedFromFolders"] = Values(removed);
            }
            return Relocate(current, metadata, parent, Path.GetFileName(current.Directory), folder);
        }
    }

    // A whole conversation moves in one rename. Do not leave a linked recording behind on disk.
    public partial string Trash(Meeting meeting)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            RequireMovable(current);
            // Restore needs current metadata. Keep older Mac layouts in place until upgraded.
            Editable(current);
            if (current.Parts?.Count > 0 && Recordings(current).Skip(1).Any(part =>
                Path.GetDirectoryName(part.Directory) != Path.Combine(current.Directory, "Parts")))
                throw new InvalidOperationException("Separate the recordings before moving this meeting to the trash.");
            var target = Destination(TrashRoot, Path.GetFileName(current.Directory));
            Directory.Move(current.Directory, target);
            return target;
        }
    }

    public IReadOnlyList<Meeting> TrashedMeetings()
    {
        lock (Gate)
        {
            var result = new List<Meeting>();
            foreach (var path in Directories(TrashRoot))
            {
                try { result.Add(Load(path)); }
                catch (Exception error) when (Unreadable(error)) { }
            }
            return result.OrderByDescending(m => m.StartedAt).ToArray();
        }
    }

    public partial Meeting Restore(string trashPath)
    {
        lock (Gate)
        {
            var path = Check(trashPath);
            if (Path.GetDirectoryName(path) != TrashRoot)
                throw new ArgumentException("Choose a meeting in Pipit’s trash.");
            var item = Load(path);
            if (Scan().Any(m => m.Id == item.Id))
                throw new IOException("A copy of this meeting is already in the archive.");
            var metadata = Editable(item, checkParts: false);
            foreach (var child in Directories(Path.Combine(path, "Parts")))
                RequireEditable(Load(child), checkParts: false);
            var folder = Folders().FirstOrDefault(name => Names.Equals(name, Field(metadata, "folderName")));
            return Relocate(item, metadata, ParentFor(item, folder), Path.GetFileName(path), folder);
        }
    }
}
