using System.Text.Json.Nodes;

namespace Pipit.Archive.Tests;

internal sealed partial class ArchiveTests
{
    private async Task AutomaticSummary()
    {
        var archive = Archive(nameof(AutomaticSummary));
        var item = Finished(archive);
        using var start = new Barrier(2);
        bool Generate(string text)
        {
            start.SignalAndWait();
            return archive.TrySaveSummaryIfMissing(item, text);
        }
        var other = Task.Run(() => Generate("First"));
        bool saved = Generate("Second");
        Check(saved != await other && archive.ReadSummary(item) == (saved ? "Second" : "First"),
            "Both automatic summaries reported a successful write.");
        File.Delete(item.SummaryPath);
        var response = Task.Run(() => Generate("Automatic"));
        start.SignalAndWait();
        archive.SaveSummary(item, "Edited");
        await response;
        Check(archive.ReadSummary(item) == "Edited", "The automatic summary won a race with the user's edit.");
        var moved = archive.Rename(item, "Later title");
        var before = File.ReadAllBytes(Raw(moved, "metadata.json"));
        Check(!archive.TrySaveSummaryIfMissing(item, "Late response") && archive.ReadSummary(moved) == "Edited",
            "A late automatic summary overwrote the user's edit after a move.");
        Check(before.SequenceEqual(File.ReadAllBytes(Raw(moved, "metadata.json"))), "A rejected summary changed metadata.");
        archive.SaveSummary(moved, "");
        Check(!archive.TrySaveSummaryIfMissing(moved, "Unexpected") && archive.ReadSummary(moved) == "",
            "A cleared summary was treated as a missing file.");
        var readOnly = MeetingArchive.OpenReadOnly(archive.Root);
        Expect<InvalidOperationException>(() => readOnly.TrySaveSummaryIfMissing(moved, "Read-only"));
    }

    private void ActiveRecovery()
    {
        var archive = Archive(nameof(ActiveRecovery));
        var item = archive.Create("Pending");
        using (archive.HoldRecording(item))
            Check(!new MeetingArchive(archive.Root).Interrupted().Any(), "An open recording was treated as interrupted.");
        Check(archive.Interrupted().Single().Id == item.Id, "The interrupted recording disappeared after closing it.");
    }

    private void MixedRecovery()
    {
        var archive = Archive(nameof(MixedRecovery));
        var first = Finished(archive);
        var later = Finished(archive, "Next", Start.AddHours(1));
        archive.Merge(first, later);
        archive.SetState(later, "transcribing");
        ConvertToMac(first, hidden: true);
        var other = archive.Create("Unfinished");
        Check(archive.Interrupted().Single().Id == other.Id,
            "A recording inside a native conversation was scheduled for editing.");
    }

    private static Task CutMix(string input, string output, double start, double end, CancellationToken ct)
    {
        Check(input.EndsWith(".m4a") && start == 1 && end == 3, "Incorrect mix range.");
        return File.WriteAllBytesAsync(output, new byte[86], ct);
    }

    private async Task Trim()
    {
        var archive = Archive(nameof(Trim));
        var item = Finished(archive);
        archive.SaveNotes(item, "My notes");
        archive.SaveSummary(item, "Generated text");
        archive.SplitTurn(item, archive.ReadTranscript(item)[1], 2);
        archive.RenameTurn(item, archive.ReadTranscript(item)[2], "Participant F");
        var cut = await archive.TrimAsync(item, 1, 3, CutMix);
        Check(cut.StartedAt == Start.AddSeconds(1) && cut.DurationSeconds == 2, "Trim did not move the meeting.");
        Check(new FileInfo(item.RecordingPath).Length == 86, "Trim did not update the mix.");
        foreach (var file in new[] { item.MicrophonePath, item.SystemPath })
        {
            var bytes = File.ReadAllBytes(file);
            Check(bytes.Length == 44 + 2 * 32000 && bytes[44] == 2 && bytes[^2] == 3, "PCM sample outside the kept range.");
        }
        Check(archive.ReadNotes(item) == "My notes" && archive.ReadSummary(item) == "", "Notes or summary did not follow trim.");
        var kept = archive.ReadTranscript(item);
        Check(kept.Count == 2 && kept[0].Start == 0 && kept[1].End == 2 &&
            kept[1].Speaker == "Participant F", "Trim lost a speaker correction or timing.");
        foreach (var path in new[] { item.TranscriptPath, Raw(item, "transcript.json"), Raw(item, "transcript.raw.json") })
        {
            var text = File.ReadAllText(path);
            Check(!text.Contains("First.") && !text.Contains("Fourth.") && text.Contains("third."), "Trim left removed text.");
        }
        Check(Read(cut, "metadata.json")["audioArchive"]!["mic"]!["seconds"]!.GetValue<double>() == 2, "Stale audio metadata.");
        Check(!archive.CanTrim(Finished(archive, "Imported", source: "imported")), "Import offered Trim.");
        var other = Finished(archive, "Other", start: Start.AddMinutes(1));
        archive.AppendRecording(cut, other);
        Check(!archive.CanTrim(cut), "Trim allowed a joined recording.");
    }

    private async Task CancelTrim()
    {
        var archive = Archive(nameof(CancelTrim));
        var item = Finished(archive);
        var original = File.ReadAllBytes(item.MicrophonePath);
        using var cancellation = new CancellationTokenSource();
        try
        {
            await archive.TrimAsync(item, 1, 3, async (input, output, start, end, ct) =>
            {
                await CutMix(input, output, start, end, ct);
                cancellation.Cancel();
            }, cancellation.Token);
            throw new InvalidOperationException("Cancelled trim finished.");
        }
        catch (OperationCanceledException) { }
        Check(File.ReadAllBytes(item.MicrophonePath).SequenceEqual(original), "Cancelled trim lost source audio.");
        Check(archive.Get(item.Id).DurationSeconds == 4 && archive.CanTrim(item), "Cancelled trim blocked the recording.");
    }

    private async Task RawTrim()
    {
        var archive = Archive(nameof(RawTrim));
        var item = Finished(archive);
        var markers = Raw(item, "desktop.markers.json");
        var speakers = Raw(item, "desktop.speakers.json");
        var cleaned = Path.Combine(item.AudioDirectory, "mic.cleaned.wav");
        Wave(cleaned);
        File.WriteAllText(markers, """[{"seconds":0.5,"label":"outside"},{"seconds":1.4,"label":"included"},{"seconds":3,"label":"outside"}]""");
        File.WriteAllText(speakers, """[{"Seconds":0.1,"Speaker":"outside"},{"Seconds":2,"Speaker":"included"}]""");
        await archive.TrimAsync(item, 1, 3, CutMix);
        var entries = JsonNode.Parse(File.ReadAllText(markers))!.AsArray();
        Check(entries.Count == 1 && Math.Abs(entries[0]!["seconds"]!.GetValue<double>() - .4) < 1e-6, "Markers were not cut.");
        Check(!File.ReadAllText(speakers).Contains("outside") &&
            JsonNode.Parse(File.ReadAllText(speakers))![0]!["Seconds"]!.GetValue<double>() == 1, "Speaker positions were not cut.");
        Check(new FileInfo(cleaned).Length == 44 + 64000, "Trim kept removed audio in cleaned WAV.");
        File.WriteAllText(Path.Combine(item.AudioDirectory, "extra.wav"), "Unrecognised source");
        Check(!archive.CanTrim(item), "Offered trim despite an additional copy of the audio.");
    }

    private async Task TrimLocked()
    {
        var archive = Archive(nameof(TrimLocked));
        var item = Finished(archive);
        await archive.TrimAsync(item, 1, 3, async (input, output, start, end, ct) =>
        {
            Check(!archive.CanTrim(item), "Two trims can race.");
            Expect<InvalidOperationException>(() => archive.Trash(item));
            Expect<InvalidOperationException>(() => archive.Rename(item, "Unexpected"));
            await CutMix(input, output, start, end, ct);
        });
    }

    private void InterruptedMerge()
    {
        var archive = Archive(nameof(InterruptedMerge));
        var first = Finished(archive);
        var second = Finished(archive, "Other", Start.AddMinutes(1));
        // A stop between writing the primary's metadata and moving the child folder.
        var owner = Read(first, "metadata.json");
        owner["absorbedMeetingIDs"] = new JsonArray(second.Id);
        File.WriteAllText(Raw(first, "metadata.json"), owner.ToJsonString());
        var reopened = new MeetingArchive(archive.Root);
        reopened.Interrupted();
        Check(reopened.Recordings(first).Count == 2 && reopened.List().Count == 1, "Reopening lost a pending link.");
    }

    private void InterruptedTrim()
    {
        var archive = Archive(nameof(InterruptedTrim));
        var item = Finished(archive);
        var folder = $".trim-{Guid.NewGuid():N}";
        var stage = Raw(item, folder);
        Directory.CreateDirectory(Path.Combine(stage, "raw"));
        var metadata = Read(item, "metadata.json");
        metadata["trimmedAt"] = "2026-03-04T10:00:00Z";
        metadata["durationSeconds"] = 2;
        File.WriteAllText(Path.Combine(stage, "raw", "metadata.json"), metadata.ToJsonString());
        File.WriteAllText(Raw(item, "desktop.trim.json"), new JsonObject
        {
            ["id"] = item.Id, ["folder"] = folder
        }.ToJsonString());
        var reopened = new MeetingArchive(archive.Root);
        Check(reopened.Get(item.Id).DurationSeconds == 2, "Interrupted trim did not finish.");
        Check(!File.Exists(Raw(item, "desktop.trim.json")), "Finished trim still pending.");
    }

    private void InvalidTrimJournal()
    {
        var archive = Archive(nameof(InvalidTrimJournal));
        var item = Finished(archive);
        archive.SaveSummary(item, "Keep this");
        File.WriteAllText(Raw(item, "desktop.trim.json"), new JsonObject
        {
            ["id"] = item.Id, ["folder"] = $".trim-{Guid.NewGuid():N}"
        }.ToJsonString());
        archive.List();
        Check(File.Exists(item.SummaryPath) && File.ReadAllText(item.SummaryPath) == "Keep this",
            "A missing staging folder erased a summary.");
    }

    private void DamagedRecording()
    {
        var archive = Archive(nameof(DamagedRecording));
        var item = archive.Create("Incomplete");
        File.WriteAllBytes(item.MicrophonePath, [1, 2, 3]);
        archive.SetState(item, "failed", error: "Recording interrupted.");
        Check(archive.Get(item.Id).State == "failed", "Audio errors prevented failure from being saved.");
    }

    private void OwnFolderRenamed()
    {
        var archive = Archive(nameof(OwnFolderRenamed));
        var item = Finished(archive);
        var custom = Path.Combine(Path.GetDirectoryName(item.Directory)!, "Custom");
        Directory.Move(item.Directory, custom);
        Check(archive.Rename(item, "Changed").Directory == custom, "The app overwrote the chosen folder name.");
    }
}
