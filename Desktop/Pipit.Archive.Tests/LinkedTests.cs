using System.Text.Json.Nodes;

namespace Pipit.Archive.Tests;

internal sealed partial class ArchiveTests
{
    private static void ConvertToMac(Meeting item, bool hidden = false)
    {
        var metadata = Read(item, "metadata.json");
        metadata.Remove("desktopArchiveVersion");
        File.WriteAllText(Raw(item, "metadata.json"), metadata.ToJsonString());
        if (hidden) Directory.Move(Path.Combine(item.Directory, "raw"), Path.Combine(item.Directory, ".pipit"));
    }

    private void HiddenMacFiles()
    {
        var archive = Archive(nameof(HiddenMacFiles));
        var item = Finished(archive);
        archive.SaveSummary(item, "Summary");
        archive.SaveNotes(item, "Notes");
        archive.RenameSpeaker(item, "Speaker 1", "Participant B");
        ConvertToMac(item, hidden: true);
        var hidden = Path.Combine(item.Directory, ".pipit");
        if (!OperatingSystem.IsWindows())
        {
            var external = Directory.CreateDirectory(Path.Combine(root, "Support")).FullName;
            var sentinel = Path.Combine(external, "transcript.json");
            File.WriteAllText(sentinel, "External data");
            Directory.CreateSymbolicLink(Path.Combine(hidden, "tracks"), external);
            Expect<InvalidDataException>(() => archive.CheckedPath(Path.Combine(hidden, "tracks", "transcript.json")));
        }
        var mac = archive.List().Single();
        Check(!mac.IsDesktopRecording && archive.ReadTranscript(mac)[1].Speaker == "Participant B" &&
            archive.ReadNotes(mac) == "Notes" && archive.ReadSummary(mac) == "Summary", "A hidden Mac meeting lost content.");
        Check(archive.People().Any(p => p.Name == "Participant B"), "A hidden speaker was missing.");
        Expect<InvalidOperationException>(() => archive.SaveSummary(item, "Changed"));
        Expect<InvalidOperationException>(() => archive.SaveNotes(item, "Changed"));
        Expect<InvalidOperationException>(() => archive.HoldRecording(item));
        Check(!Directory.Exists(Path.Combine(item.Directory, "raw")), "Reading .pipit created a parallel raw folder.");
        Directory.CreateDirectory(Path.Combine(item.Directory, "raw"));
        File.WriteAllText(Raw(item, "metadata.json"), "{}");
        Check(archive.List().Single().Id == mac.Id, "Stale raw files masked the newer hidden meeting.");
        if (OperatingSystem.IsWindows()) return;
        var linked = Finished(archive, "Link");
        Directory.CreateSymbolicLink(Path.Combine(linked.Directory, ".pipit"), hidden);
        Check(archive.List().Single().Id == item.Id, "A linked .pipit folder was followed or read as raw.");
    }

    private void MixedPeople()
    {
        var archive = Archive(nameof(MixedPeople));
        var native = Finished(archive);
        var desktop = Finished(archive, "Next", Start.AddHours(1));
        ConvertToMac(native);
        Expect<InvalidOperationException>(() => archive.RenamePerson("Participant A", "Participant B"));
        Check(archive.List().All(item => item.Participants.Contains("Participant A")), "A rejected rename partially applied.");
        archive.RenameSpeaker(desktop, "Speaker 1", "Participant C");
        archive.RenamePerson("Participant C", "Participant B");
        Check(archive.Get(desktop.Id).Participants.Contains("Participant B"), "An unrelated Mac meeting blocked edits.");
    }

    private void MixedParts()
    {
        var archive = Archive(nameof(MixedParts));
        var first = Finished(archive);
        var later = Finished(archive, "Next", Start.AddHours(1));
        var merged = archive.Merge(first, later);
        var child = archive.Get(later.Id);
        ConvertToMac(child);
        Expect<InvalidOperationException>(() => archive.Trash(merged));
        Expect<InvalidOperationException>(() => archive.SaveNotes(merged, "Changed"));
        Expect<InvalidOperationException>(() => archive.Separate(child));
        Check(archive.Recordings(merged).Count == 2, "A native recording lost its original link.");
    }

    private void SeparateWithoutTranscript()
    {
        var archive = Archive(nameof(SeparateWithoutTranscript));
        var first = archive.Create("Waiting", startedAt: Start);
        File.WriteAllBytes(first.RecordingPath, new byte[100]);
        first = archive.SetState(first, "audio_safe", 4);
        var later = Finished(archive, "Next", Start.AddHours(1));
        archive.Merge(first, later);
        Check(File.ReadAllText(first.TranscriptPath).Contains("First."), "The linked transcript was never generated.");
        archive.Separate(later);
        Check(!File.Exists(first.TranscriptPath) || !File.ReadAllText(first.TranscriptPath).Contains("First."),
            "The earlier recording still exposed speech after the second was separated.");
        Check(archive.List("Fourth.").Single().Id == later.Id, "Search still shows the separated speech twice.");
    }

    private void InterruptedAfterLink()
    {
        var archive = Archive(nameof(InterruptedAfterLink));
        var first = Finished(archive);
        var later = Finished(archive, "Next", Start.AddHours(1));
        var old = File.ReadAllText(first.TranscriptPath);
        archive.Merge(first, later);
        var metadata = Read(first, "metadata.json");
        metadata["desktopPendingJoin"] = later.Id;
        File.WriteAllText(Raw(first, "metadata.json"), metadata.ToJsonString());
        File.WriteAllText(first.TranscriptPath, old);
        new MeetingArchive(archive.Root).Interrupted();
        Check(File.ReadAllText(first.TranscriptPath).Contains("## Part 2") &&
            Read(first, "metadata.json")["desktopPendingJoin"] == null, "Recovery did not finish the joined transcript.");
    }

    private void DuplicatePart()
    {
        var archive = Archive(nameof(DuplicatePart));
        var first = Finished(archive);
        var child = Finished(archive, "Next", Start.AddHours(1));
        var last = Finished(archive, "Final", Start.AddHours(2));
        archive.Merge(first, child);
        var merged = archive.Merge(first, last);
        var duplicate = archive.Get(last.Id);
        var metadata = Read(duplicate, "metadata.json");
        metadata["id"] = child.Id;
        File.WriteAllText(Raw(duplicate, "metadata.json"), metadata.ToJsonString());
        Expect<InvalidDataException>(() => archive.Recordings(merged));
        Expect<InvalidDataException>(() => archive.Trash(merged));
        Check(File.Exists(first.MicrophonePath), "An ambiguous set of recordings could be moved.");
    }

    private async Task PartialWordTimes()
    {
        var archive = Archive(nameof(PartialWordTimes));
        var item = archive.Create("Incomplete word times");
        Wave(item.MicrophonePath);
        File.WriteAllBytes(item.RecordingPath, new byte[123]);
        item = archive.SetState(item, "audio_safe", 4);
        archive.SaveTranscript(item,
            [new(0, 4, "You", "Outside inside after.", "mic", "local", [new(1, 2, "inside")])]);
        item = archive.SetState(item, "complete");
        var cut = await archive.TrimAsync(item, 1, 3, CutMix);
        foreach (var path in new[] { cut.TranscriptPath, Raw(cut, "transcript.json"), Raw(cut, "transcript.raw.json") })
        {
            var text = File.ReadAllText(path);
            Check(text.Contains("inside") && !text.Contains("Outside") && !text.Contains("after."),
                "A partially timed line exposed words beyond the kept range.");
        }
    }

    private void MacStorageBoundaries()
    {
        var home = Path.GetFullPath(Path.Combine(root, nameof(MacStorageBoundaries)));
        var live = Path.Combine(home, "Documents", "Pipit");
        var separate = Path.Combine(home, "Documents", "Pipit Desktop");
        bool Overlap(string path) => MeetingArchive.OverlapsMacArchive(path, home);
        Check(Overlap(live) && Overlap(Path.Combine(live, "Meetings")), "The Mac default was not protected.");
        Check(!Overlap(separate) && !Directory.Exists(home), "Checking storage created a folder.");
        var settings = Path.Combine(home, "Library", "Application Support", "Pipit", "settings.json");
        var parent = Path.Combine(home, "Data", "Archive");
        var native = Path.Combine(parent, "Meetings");
        Directory.CreateDirectory(Path.GetDirectoryName(settings)!);
        Directory.CreateDirectory(native);
        File.WriteAllText(settings, new JsonObject { ["storageRootPath"] = native }.ToJsonString());
        Check(Overlap(parent) && Overlap(Path.Combine(native, "Nested")), "The custom archive was not protected.");
        Check(Overlap(live) && !Overlap(parent + " 2") && !Overlap(separate), "Protected the wrong archive.");
        if (!OperatingSystem.IsWindows())
        {
            var link = Path.Combine(home, "Alias");
            Directory.CreateSymbolicLink(link, parent);
            Check(Overlap(link), "A link bypassed the live archive check.");
        }
        var nested = Path.Combine(separate, "Meetings", "Custom");
        File.WriteAllText(settings, new JsonObject { ["storageRootPath"] = nested }.ToJsonString());
        Check(Overlap(separate), "A saved native archive nested in the candidate was missed.");
        File.WriteAllText(settings, "{");
        Check(Overlap(live) && !Overlap(separate), "Malformed settings bypassed the standard archive check.");
    }

    private void LegacyTrash()
    {
        var archive = Archive(nameof(LegacyTrash));
        var item = Finished(archive);
        File.Move(Raw(item, "metadata.json"), Path.Combine(item.Directory, "metadata.json"));
        var legacy = archive.List().Single();
        Expect<InvalidOperationException>(() => archive.Trash(legacy));
        Check(File.Exists(legacy.MicrophonePath), "The legacy meeting moved to a trash it could not be restored from.");
    }

    private void ReadOnlyRecovery()
    {
        var archive = Archive(nameof(ReadOnlyRecovery));
        archive.Create("Recording");
        var reader = MeetingArchive.OpenReadOnly(archive.Root);
        Check(reader.IsReadOnly && reader.List().Count == 1 && reader.Interrupted().Count == 0,
            "Read-only browsing scheduled a recording for recovery.");
    }

    private void HeldPart()
    {
        var archive = Archive(nameof(HeldPart));
        var first = Finished(archive);
        var later = Finished(archive, "Part two", Start.AddMinutes(2));
        var primary = archive.Merge(first, later);
        var part = archive.Get(later.Id);
        using var hold = archive.HoldRecording(part);
        Expect<InvalidOperationException>(() => archive.Separate(part));
        Expect<InvalidOperationException>(() => archive.Trash(first));
        var renamed = archive.Rename(primary, "Updated title");
        Check(renamed.Title == "Updated title" && File.Exists(part.MicrophonePath),
            "Renaming a meeting moved a linked recording during processing.");
    }

    private void LocalParticipant()
    {
        var archive = Archive(nameof(LocalParticipant));
        var meeting = Finished(archive);
        var metadata = Read(meeting, "metadata.json");
        metadata["participants"]![0]!["isLocalUser"] = true;
        File.WriteAllText(Raw(meeting, "metadata.json"), metadata.ToJsonString());
        Check(archive.People().Count == 0, "The local user appeared as someone they met.");
    }

    private void CorrectBeforeSplit()
    {
        var archive = Archive(nameof(CorrectBeforeSplit));
        var meeting = Finished(archive);
        archive.RenameTurn(meeting, archive.ReadTranscript(meeting)[1], "First speaker");
        archive.SplitTurn(meeting, archive.ReadTranscript(meeting)[1], 2);
        var split = archive.ReadTranscript(meeting);
        Check(split[1].Speaker == split[2].Speaker, "The split discarded the original correction.");
        archive.RenameTurn(meeting, split[2], "Second speaker");
        var result = archive.ReadTranscript(meeting);
        Check(result[1].Speaker == "First speaker" && result[2].Speaker == "Second speaker",
            "Editing one half of the split lost the correction on the other half.");
    }

    private void DamagedVersion()
    {
        var archive = Archive(nameof(DamagedVersion));
        var healthy = archive.Create("Recovery");
        var broken = archive.Create("Damaged");
        var metadata = Read(broken, "metadata.json");
        metadata["desktopArchiveVersion"] = "invalid";
        File.WriteAllText(Raw(broken, "metadata.json"), metadata.ToJsonString());
        Check(archive.Interrupted().Single().Id == healthy.Id, "A corrupted version blocked recovery.");
    }

    private void MissingTranscript()
    {
        var archive = Archive(nameof(MissingTranscript));
        var meeting = Finished(archive);
        File.Delete(Raw(meeting, "transcript.json"));
        Check(!archive.CanTrim(meeting), "The edited range would leave old speech in transcript.md.");
    }

    private async Task TrimAfterSeparation()
    {
        var archive = Archive(nameof(TrimAfterSeparation));
        var first = Finished(archive);
        var second = Finished(archive, "Second", Start.AddMinutes(1));
        var primary = archive.Merge(first, second);
        var child = archive.Get(second.Id);
        archive.SaveSummary(primary, "First recording only.");
        Check(Read(primary, "metadata.json")["summaryCoversParts"]?.GetValue<bool>() != true,
            "The first recording’s summary was marked as covering the whole meeting.");
        Check(!archive.CanTrim(primary) && !archive.CanTrim(child), "Offered to trim a joined recording.");
        foreach (var item in new[] { primary, child })
        {
            try
            {
                await archive.TrimAsync(item, 1, 3, CutMix);
                throw new InvalidDataException("Pipit cut a linked recording.");
            }
            catch (InvalidOperationException) { }
        }
        archive.RenameTurn(child, archive.ReadTranscript(child)[1], "Later speaker");
        Check(File.ReadAllText(first.TranscriptPath).Contains("Later speaker"), "The combined transcript is stale.");
        var separated = archive.Separate(child);
        Check(archive.CanTrim(primary) && archive.CanTrim(separated), "Separating a meeting left trim disabled.");
        var trimmed = await archive.TrimAsync(separated, 1, 3, CutMix);
        Check(archive.ReadTranscript(trimmed).Single().Speaker == "Later speaker", "A linked correction was lost.");
        Check(archive.Get(first.Id).DurationSeconds == 4 && !File.ReadAllText(first.TranscriptPath).Contains("Later speaker"),
            "The other recording changed when I trimmed the separated part.");
    }

    private async Task BoundarySpeech()
    {
        var archive = Archive(nameof(BoundarySpeech));
        var item = archive.Create("Boundary speech");
        Wave(item.MicrophonePath);
        File.WriteAllBytes(item.RecordingPath, new byte[123]);
        item = archive.SetState(item, "audio_safe", 4);
        archive.SaveTranscript(item,
        [
            new(0, 2, "You", "Removed untimed.", "mic", "local"),
            new(2, 4, "You", "Keep hidden.", "mic", "local",
                [new(2, 2.4, "Keep"), new(2.5, 3.4, "hidden.")])
        ]);
        item = archive.SetState(item, "complete");
        var cut = await archive.TrimAsync(item, 1, 3, CutMix);
        foreach (var path in new[] { cut.TranscriptPath, Raw(cut, "transcript.json"), Raw(cut, "transcript.raw.json") })
        {
            var text = File.ReadAllText(path);
            Check(text.Contains("Keep") && !text.Contains("hidden") && !text.Contains("untimed"),
                "The shortened transcript guessed words outside the saved audio.");
        }
    }

    private async Task LateOriginal()
    {
        var archive = Archive(nameof(LateOriginal));
        var item = Finished(archive);
        var original = File.ReadAllBytes(item.MicrophonePath);
        try
        {
            await archive.TrimAsync(item, 1, 3, async (input, output, start, end, ct) =>
            {
                await CutMix(input, output, start, end, ct);
                Wave(Path.Combine(item.AudioDirectory, "extra.wav"));
            });
            throw new InvalidDataException("Trim finished even though an uncut copy appeared.");
        }
        catch (InvalidOperationException) { }
        Check(original.SequenceEqual(File.ReadAllBytes(item.MicrophonePath)), "Refused trim changed the source.");
    }
}
