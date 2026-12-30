using System.Diagnostics;
using System.Text.Json.Nodes;
using Pipit.Archive;

namespace Pipit.Archive.Tests;

internal sealed partial class ArchiveTests(string root)
{
    private static readonly DateTimeOffset Start = new(2026, 3, 4, 10, 0, 0, TimeSpan.Zero);
    private static readonly TranscriptTurn[] Lines =
    [
        new(0, 1, "You", "First.", "mic", "local", [new(0, 1, "First.")]),
        new(1, 3, "Speaker 1", "Second third.", "remote", "remote-1", [new(1, 2, "Second"), new(2, 3, "third.")]),
        new(3, 4, "Speaker 1", "Fourth.", "remote", "remote-1", [new(3, 4, "Fourth.")])
    ];

    private static string Raw(Meeting item, string name) => Path.Combine(item.Directory, "raw", name);
    private static JsonObject Read(Meeting item, string name) =>
        JsonNode.Parse(File.ReadAllText(Raw(item, name)))!.AsObject();
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
    private static void Expect<T>(Action body) where T : Exception
    {
        try { body(); }
        catch (T) { return; }
        throw new InvalidOperationException($"Expected {typeof(T).Name}.");
    }
    private MeetingArchive Archive(string name) => new(Path.Combine(root, name));
    private static void Wave(string file)
    {
        using var writer = new BinaryWriter(File.Create(file));
        const int rate = 16000;
        writer.Write("RIFF"u8);
        writer.Write(36 + 8 * rate);
        writer.Write("WAVEfmt "u8);
        writer.Write(16);
        writer.Write((short)1);
        writer.Write((short)1);
        writer.Write(rate);
        writer.Write(rate * 2);
        writer.Write((short)2);
        writer.Write((short)16);
        writer.Write("data"u8);
        writer.Write(8 * rate);
        for (int i = 0; i < 4 * rate; i++) writer.Write((short)(i / rate + 1));
    }
    private static Meeting Finished(MeetingArchive archive, string title = "Desktop test",
        DateTimeOffset? start = null, string source = "zoom")
    {
        var meeting = archive.Create(title, source, start ?? Start, ["Participant A"]);
        Wave(meeting.MicrophonePath);
        Wave(meeting.SystemPath);
        File.WriteAllBytes(meeting.RecordingPath, new byte[123]);
        meeting = archive.SetState(meeting, "audio_safe", 4);
        meeting = archive.SetState(meeting, "transcribing");
        meeting = archive.SaveTranscript(meeting, Lines, "synthetic");
        return archive.SetState(meeting, "complete");
    }

    private void CancelSearch()
    {
        var archive = Archive(nameof(CancelSearch));
        archive.Create("New recording");
        var cancelled = new CancellationToken(true);
        Expect<OperationCanceledException>(() => archive.List("old query", cancellationToken: cancelled));
        Expect<OperationCanceledException>(() => archive.People(cancellationToken: cancelled));
        Check(archive.List("New recording").Count == 1, "A cancelled search blocked the next query.");
    }

    public async Task RunAsync()
    {
        var failures = 0;
        var checks = new List<Action>
        {
            Storage, People, SplitAndCorrect, Folders, MergeAndSeparate, MacFiles, PathSafety, Recovery, WaitingForModels, ReadOnlyArchive,
            InterruptedMerge, InvalidTrimJournal, DamagedRecording, ConcurrentEdits, OwnFolderRenamed, InterruptedTrim,
            HeldPart, LocalParticipant, CorrectBeforeSplit, DamagedVersion, MissingTranscript, DefaultStorage,
            LegacyTrash, ReadOnlyRecovery, MacStorageBoundaries, HiddenMacFiles, MixedPeople, MixedParts,
            SeparateWithoutTranscript, InterruptedAfterLink, DuplicatePart, ActiveRecovery, MixedRecovery, CancelSearch
        };
        foreach (var check in checks)
        {
            try { check(); }
            catch (Exception ex) { Console.Error.WriteLine($"{check.Method.Name} failed. {ex}"); failures++; }
        }
        var asynchronous = new List<Func<Task>>
        {
            Trim, CancelTrim, RawTrim, TrimLocked, TrimAfterSeparation, BoundarySpeech, LateOriginal, PartialWordTimes,
            AutomaticSummary
        };
        foreach (var check in asynchronous)
        {
            try { await check(); }
            catch (Exception ex) { Console.Error.WriteLine($"{check.Method.Name} failed. {ex}"); failures++; }
        }
        if (failures > 0) throw new InvalidOperationException($"{failures} archive checks failed.");
        Console.WriteLine($"{checks.Count + asynchronous.Count} archive checks passed.");
    }

    private static void DefaultStorage()
    {
        Check(Path.IsPathFullyQualified(MeetingArchive.DefaultRoot),
            "An account without a Documents folder would store meetings in the working directory.");
        var expected = OperatingSystem.IsMacOS() ? "Pipit Desktop" : "Pipit";
        Check(Path.GetFileName(MeetingArchive.DefaultRoot) == expected, "The default archive can overlap live Mac recordings.");
    }

    private void Storage()
    {
        var archive = Archive(nameof(Storage));
        var item = Finished(archive);
        Check(item.Directory.StartsWith(Path.Combine(archive.Root, "Meetings", "2026", "03")), "Wrong hierarchy.");
        Check(archive.List().Single().State == "complete", "Missing meeting.");
        Check(!archive.Interrupted().Any(), "Finished meeting resumed.");
        var metadata = Read(item, "metadata.json");
        Check(metadata["audioArchive"]?["remote"]?["frameCount"]?.GetValue<int>() == 64000, "Bad frame count.");
        Check(File.ReadLines(Raw(item, "manifest.jsonl")).Count() == 6, "Missing timeline records.");
        var turns = archive.ReadTranscript(item);
        Check(turns.Count == 3 && turns[1].Words![1].Start == 2 && turns[1].SpeakerId == "remote-1", "Turns lost timing.");
        archive.SaveNotes(item, "A checklist\n- item");
        archive.SaveSummary(item, "A short recap");
        Check(archive.ReadNotes(item) == "A checklist\n- item" && archive.ReadSummary(item) == "A short recap", "Notes changed.");
        foreach (var term in new[] { "deskTOP", "Checklist", "recap", "ThiRd", "Participant A" })
            Check(archive.List(term).Single().Id == item.Id, "Search missed a match.");
        Check(archive.List("unrelated").Count == 0, "Search included an unrelated meeting.");
        var renamed = archive.Rename(item, "Renamed");
        Check(renamed.Id == item.Id && !Directory.Exists(item.Directory), "Renaming changed identity.");
        Check(archive.ReadNotes(item) == "A checklist\n- item", "Stale snapshot lost notes.");
        Check(File.ReadAllText(renamed.TranscriptPath).StartsWith("# Renamed"), "Old title still in Markdown.");
        archive.SetArchived(renamed, true);
        Check(archive.List().Count == 0 && archive.List(includeArchived: true).Single().IsArchived, "Archive visibility.");
        archive.SetArchived(item, false);
        Check(archive.List().Count == 1, "Archive restore.");
    }

    private void People()
    {
        var archive = Archive(nameof(People));
        var item = Finished(archive);
        var raw = File.ReadAllBytes(Raw(item, "transcript.raw.json"));
        var transcript = File.ReadAllBytes(Raw(item, "transcript.json"));
        var original = File.ReadAllBytes(item.SystemPath);
        Check(archive.People().Select(p => p.Name).SequenceEqual(["Participant A"]), "Anonymous speakers leaked into People.");
        archive.RenameSpeaker(item, "Speaker 1", "Participant B");
        Check(archive.ReadTranscript(item).Count(t => t.Speaker == "Participant B") == 2, "Name not applied.");
        Check(File.ReadAllBytes(Raw(item, "transcript.json")).SequenceEqual(transcript), "Renaming rewrote timings.");
        archive.SaveTranscript(item, Lines);
        Check(archive.ReadTranscript(item)[1].Speaker == "Participant B", "Retry overwrote the human assignment.");
        archive.RenamePerson("Participant B", "Participant C");
        Check(archive.People().Any(person => person.Name == "Participant C"), "People missed rename.");
        Check(!File.ReadAllText(item.TranscriptPath).Contains("Participant B"), "Old name remains.");
        Check(raw.SequenceEqual(File.ReadAllBytes(Raw(item, "transcript.raw.json"))), "Raw output changed.");
        Check(original.SequenceEqual(File.ReadAllBytes(item.SystemPath)), "Speaker edit changed audio.");
    }

    private void SplitAndCorrect()
    {
        var archive = Archive(nameof(SplitAndCorrect));
        var item = Finished(archive);
        archive.SplitTurn(item, archive.ReadTranscript(item)[1], 2);
        var turns = archive.ReadTranscript(item);
        Check(turns.Count == 4 && turns[2].Text == "third.", "Missing split.");
        archive.RenameTurn(item, turns[2], "Participant C");
        var edited = archive.ReadTranscript(item);
        Check(edited[1].Speaker == "Speaker 1" && edited[2].Speaker == "Participant C", "Correction spread to another line.");
        archive.RenameSpeaker(item, "Speaker 1", "Participant B");
        Check(archive.ReadTranscript(item)[2].Speaker == "Participant C", "Correction lost.");
    }

    private void Folders()
    {
        var archive = Archive(nameof(Folders));
        var item = Finished(archive);
        archive.CreateFolder("Testing");
        Expect<IOException>(() => archive.CreateFolder("testing"));
        var filed = archive.Move(item, "Testing");
        Check(filed.Folder == "Testing" && filed.Directory.Contains(Path.Combine("Meetings", "Folders", "Testing")), "Wrong folder.");
        Check(File.Exists(filed.MicrophonePath) && !Directory.Exists(item.Directory), "Folder move lost recording.");
        var trash = archive.Trash(filed);
        Check(archive.List().Count == 0 && archive.TrashedMeetings().Single().Id == item.Id, "Trash did not move.");
        var restored = archive.Restore(trash);
        Check(restored.Folder == "Testing" && File.Exists(restored.SystemPath), "Trash restore lost the recording.");
        var moved = archive.Move(restored, null);
        Check(moved.Folder == null && moved.Directory == item.Directory, "Cannot unfile.");
        var recording = archive.Create("Active");
        Expect<InvalidOperationException>(() => archive.Move(recording, "Testing"));
        Expect<InvalidOperationException>(() => archive.Trash(recording));
    }

    private void MergeAndSeparate()
    {
        var archive = Archive(nameof(MergeAndSeparate));
        var first = Finished(archive, start: Start);
        var second = Finished(archive, "Later", Start.AddMinutes(1));
        var before = File.ReadAllBytes(second.MicrophonePath);
        archive.SaveNotes(second, "Part two");
        var merged = archive.Merge(second, first);
        Check(merged.Id == first.Id && archive.List().Single().DurationSeconds == 8, "Wrong combined duration.");
        var linked = archive.Recordings(merged);
        Check(archive.Get(second.Id).Directory == linked[1].Directory, "The joined recording has a stale path.");
        Check(linked.Count == 2 && linked[1].Directory.Contains("Parts") && linked[1].MergedInto == first.Id, "Missing link.");
        Check(archive.List("part two").Single().Id == first.Id, "Search missed part.");
        Check(File.ReadAllText(first.TranscriptPath).Contains("## Part 2"), "Missing combined Markdown.");
        Check(before.SequenceEqual(File.ReadAllBytes(linked[1].MicrophonePath)), "Merge changed raw audio.");
        Check(archive.People().Single().MeetingCount == 1, "A person counted twice on rejoin.");
        Check(archive.AppendRecording(merged, second).Id == merged.Id, "Replayed rejoin failed.");
        var path = archive.Trash(merged);
        var restored = archive.Restore(path);
        Check(archive.Recordings(restored).Count == 2, "Lost part in trash.");
        var separate = archive.Separate(second);
        Check(archive.List().Count == 2 && separate.MergedInto == null && File.Exists(separate.RecordingPath), "Cannot separate.");
        Check(!File.ReadAllText(first.TranscriptPath).Contains("## Part"), "Combined transcript outlived the link.");
    }

    private void MacFiles()
    {
        var archive = Archive(nameof(MacFiles));
        string path = Path.Combine(archive.Root, "Meetings", "Folders", "Filed", "A folder renamed by hand", "raw");
        Directory.CreateDirectory(path);
        File.WriteAllText(Path.Combine(path, "metadata.json"), """
            {"schemaVersion":1,"id":"2026-03-04-1000-zoom","createdAt":"2026-03-04T10:00:00.000Z",
            "startedAt":"2026-03-04T10:00:00Z","durationSeconds":8,"source":"zoom","provider":"zoom",
            "titles":{"human":"  ","provider":"Meeting title","calendar":"Event","ai":"Other","timestampFallback":"Time"},
            "processing":{"state":"complete","updatedAt":"2026-03-04T10:00:08Z"},"runs":[],"absorbedMeetingIDs":[],
            "captureWarnings":[],"hadOtherAudibleTabs":false,"participants":[],"futureField":{"keep":true}}
            """);
        File.WriteAllText(Path.Combine(path, "transcript.json"), """
            {"version":1,"generatedAt":"2026-03-04T10:00:08.000Z","utterances":[
            {"id":"test","start":2.2,"end":6.4,"track":"remote","speakerKey":"remote_chunk_001_speaker_00",
            "text":"Synthetic example.","chunkID":"remote_chunk_001","model":"synthetic"}]}
            """);
        File.WriteAllText(Path.Combine(path, "speakers.map.json"), """
            {"version":2,"entries":{"remote_chunk_001_speaker_00":{"displayName":"Participant C","origin":"human"}},
            "utteranceOverrides":[{"track":"remote","anchorSeconds":4,"assignment":{"displayName":"Participant D",
            "origin":"human"},"createdAt":"2026-03-04T10:00:08Z"}]}
            """);
        var item = archive.List().Single();
        Check(item.Title == "Meeting title" && item.Folder == "Filed" && item.StartedAt == Start, "Unexpected metadata.");
        Check(archive.ReadTranscript(item).Single().Speaker == "Participant D", "Ignored a Mac speaker correction.");
        Expect<InvalidOperationException>(() => archive.Rename(item, "Human title"));
        Expect<InvalidOperationException>(() => archive.SaveNotes(item, "Changed"));
        Expect<InvalidOperationException>(() => archive.SetState(item, "recording"));
        Expect<InvalidOperationException>(() => archive.Trash(item));
        Check(Read(item, "metadata.json")["futureField"]!["keep"]!.GetValue<bool>(), "Unknown field lost.");
        Check(!archive.CanTrim(item), "Mac audio should be left untouched.");
    }

    private void PathSafety()
    {
        var archive = Archive(nameof(PathSafety));
        foreach (var name in new[] { "", ".", "..", "../bad", "x/y", @"x\y", "CON", "nul.mp3", "a:", "x.", "x ", "LPT3", "COM¹" })
            Expect<ArgumentException>(() => archive.CreateFolder(name));
        var one = Finished(archive, "../CON:?*<>\"|/ 🐦");
        var two = Finished(archive, "../CON:?*<>\"|/ 🐦");
        Check(one.Directory != two.Directory && one.Id != two.Id, "Path collision.");
        Check(!Path.GetFileName(one.Directory).Any(c => @"<>:|?*\/".Contains(c)), "Unsafe path.");
        Expect<InvalidDataException>(() => archive.SaveNotes(one with { Directory = root }, "bad"));
        Expect<ArgumentException>(() => archive.Restore(one.Directory));
        if (OperatingSystem.IsWindows()) return;
        var outside = Path.Combine(root, "outside");
        Directory.CreateDirectory(outside);
        File.WriteAllText(Path.Combine(outside, "notes.md"), "Untouched");
        File.CreateSymbolicLink(one.NotesPath, Path.Combine(outside, "notes.md"));
        Expect<InvalidDataException>(() => archive.SaveNotes(one, "bad"));
        Check(File.ReadAllText(Path.Combine(outside, "notes.md")) == "Untouched", "Wrote through a file link.");
        Directory.CreateDirectory(Path.Combine(archive.Root, "Meetings", "Folders"));
        Directory.CreateSymbolicLink(Path.Combine(archive.Root, "Meetings", "Folders", "Outside"), outside);
        Check(!archive.Folders().Contains("Outside"), "Listed linked folder.");
        Expect<DirectoryNotFoundException>(() => archive.Move(one, "Outside"));
    }

    private void WaitingForModels()
    {
        var archive = Archive(nameof(WaitingForModels));
        var item = archive.Create("Waiting");
        Wave(item.MicrophonePath);
        item = archive.SetState(item, "audio_safe", 4);
        archive.CreateFolder("Review");
        Expect<InvalidOperationException>(() => archive.Move(item, "Review"));
        File.WriteAllBytes(item.RecordingPath, new byte[100]);
        using (var hold = archive.HoldRecording(item))
        {
            Expect<InvalidOperationException>(() => archive.Move(item, "Review"));
            Expect<InvalidOperationException>(() => new MeetingArchive(archive.Root).Trash(item));
            hold.Dispose();
        }
        var filed = archive.Move(item, "Review");
        Check(filed.Folder == "Review", "A recording waiting for speech models could not be filed.");
        var trashed = archive.Trash(filed);
        Check(archive.Restore(trashed).State == "audio_safe", "Restored audio lost its transcription queue.");
    }

    private void ReadOnlyArchive()
    {
        var archive = Archive(nameof(ReadOnlyArchive));
        var reader = MeetingArchive.OpenReadOnly(archive.Root);
        Check(!reader.List().Any() && !Directory.Exists(archive.Root), "Listing created an archive.");
        var item = Finished(archive);
        Check(reader.ReadTranscript(reader.Get(item.Id)).Count == 3, "Could not list a read-only transcript.");
        Expect<InvalidOperationException>(() => reader.Create("Unexpected"));
        Expect<InvalidOperationException>(() => reader.SaveNotes(item, "Unexpected"));
        Expect<InvalidOperationException>(() => reader.Trash(item));
        Expect<InvalidOperationException>(() => reader.Rename(item, "Unexpected"));
        Check(!reader.CanTrim(item), "Offered destructive trim to the CLI.");
        Check(!File.Exists(item.NotesPath) && File.Exists(item.RecordingPath), "Reader changed the archive.");
        var custom = Path.Combine(archive.Root, "Calls");
        Directory.Move(Path.Combine(archive.Root, "Meetings"), custom);
        var direct = MeetingArchive.OpenMeetingsDirectory(custom);
        Check(direct.List().Single().Id == item.Id, "The CLI could not read a renamed Meetings folder.");
        Expect<InvalidDataException>(() => direct.CheckedPath(item.MicrophonePath));
        Expect<InvalidOperationException>(() => direct.SaveNotes(direct.Get(item.Id), "Unexpected"));
    }

    private void Recovery()
    {
        var archive = Archive(nameof(Recovery));
        var active = archive.Create("Current");
        Check(new MeetingArchive(archive.Root).Interrupted().Single().Id == active.Id, "Lost interrupted capture.");
        archive.SetState(active, "failed", error: "No microphone.");
        Check(archive.Get(active.Id).Error == "No microphone." && !archive.Interrupted().Any(), "Lost failure.");
        archive.SetState(active, "audio_safe", 4);
        archive.SetState(active, "transcribing");
        Check(archive.Interrupted().Single().State == "transcribing", "Lost interrupted processing.");
        archive.SetState(active, "complete");
        Check(archive.Get(active.Id).Error == null && archive.Interrupted().Count == 0, "Error survived retry.");
        File.WriteAllText(Raw(active, "metadata.json"), "{");
        var other = archive.Create("Other");
        Check(archive.List().Single().Id == other.Id, "Damaged metadata hid other meetings.");
    }

    private void ConcurrentEdits()
    {
        var archive = Archive(nameof(ConcurrentEdits));
        var item = archive.Create("In progress");
        Parallel.Invoke(new ParallelOptions { MaxDegreeOfParallelism = 3 },
            () => archive.Rename(item, "Edited"),
            () => archive.SetState(item, "transcribing", 10),
            () => archive.SetParticipants(item, ["Participant A"]));
        var result = archive.Get(item.Id);
        Check(result.Title == "Edited" && result.DurationSeconds == 10 &&
            result.Participants.Single() == "Participant A", "Concurrent changes overwrote each other.");
    }

    public void SwiftRoundTrip(string executable)
    {
        var archive = Archive(nameof(SwiftRoundTrip));
        var item = Finished(archive);
        archive.CreateFolder("Checks");
        item = archive.Move(item, "Checks");
        archive.RenameSpeaker(item, "Speaker 1", "Participant B");
        archive.SaveNotes(item, "Desktop notes.");
        archive.SaveSummary(item, "Desktop summary.");
        archive.AppendRecording(item, Finished(archive, "Rejoined", Start.AddMinutes(1)));
        var info = new ProcessStartInfo(executable) { UseShellExecute = false };
        info.ArgumentList.Add(archive.Root);
        using var process = Process.Start(info)!;
        process.WaitForExit();
        Check(process.ExitCode == 0, "Swift could not read the desktop archive.");
        var mac = archive.List("Mac title").Single();
        Check(!archive.CanEdit(mac) && archive.HasTranscript(mac), "The hidden Mac recording was editable or missing text.");
        Check(archive.ReadTranscript(mac).Single().Speaker == "Participant C", "Desktop could not read the Mac speaker.");
        Check(archive.ReadNotes(mac) == "Mac notes.", "Desktop could not read Mac notes.");
        Check(archive.Get(item.Id).Title == "Mac edit", "Desktop did not load a Mac edit.");
        Check(!archive.CanEdit(archive.Get(item.Id)), "A recording rewritten by the Mac app was still editable.");
        Console.WriteLine("Swift and .NET read each other’s meeting files.");
    }
}
