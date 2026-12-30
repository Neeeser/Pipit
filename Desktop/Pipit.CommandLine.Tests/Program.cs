using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;
using Pipit.Archive;
using Pipit.CommandLine;

var scratch = Directory.CreateDirectory(Path.Combine(Environment.CurrentDirectory, ".build", $"cli-check-{Guid.NewGuid():N}")).FullName;
try
{
    var profile = Directory.CreateDirectory(Path.Combine(scratch, "profile")).FullName;
    var root = Directory.CreateDirectory(Path.Combine(scratch, "project files")).FullName;
    var other = Directory.CreateDirectory(Path.Combine(scratch, "another archive")).FullName;
    var missing = Path.Combine(scratch, "missing");
    var meetingsRoot = Directory.CreateDirectory(Path.Combine(root, "Meetings")).FullName;
    var otherMeetings = Directory.CreateDirectory(Path.Combine(other, "Meetings")).FullName;
    var settings = Path.Combine(profile, "settings.json");
    var archive = new MeetingArchive(root);
    CommandResult Run(params string[] arguments) => Commands.Run(arguments, profile, other);

    JsonElement Json(params string[] arguments)
    {
        var result = Run([.. arguments, "--json"]);
        Require(result.Code == 0 && result.Error == "", result.Error);
        using var output = JsonDocument.Parse(result.Output);
        Require(output.RootElement.GetProperty("schemaVersion").GetInt32() == 1, "Wrong report version.");
        return output.RootElement.Clone();
    }

    Require(Run("--help").Output.Contains("pipit meetings list") &&
        Run("-h").Output == Run().Output && Run("--version").Output.StartsWith("pipit "), "Help and version failed.");
    Require(Run("root").Output == otherMeetings + "\n", "Wrong default archive.");
    File.WriteAllText(settings, "invalid");
    Require(Run("root").Code == 1 && Json("root", "--root", root).GetProperty("root").GetString() == meetingsRoot,
        "Explicit --root must work without reading a damaged profile.");
    File.WriteAllText(settings, JsonSerializer.Serialize(new { storageRoot = root, setupComplete = true }));
    Require(Json("root").GetProperty("root").GetString() == meetingsRoot && Run("root", "--root", other).Output == otherMeetings + "\n",
        "The archive selection did not follow Settings and --root.");
    var noArchive = Run("--root", missing, "meetings", "list");
    Require(noArchive is { Code: 1, Output: "" } && !Directory.Exists(missing), "A missing archive was created or ignored.");

    foreach (var bad in new string[][] {
        ["root", "--limit", "1"], ["root", "--root", ""], ["meetings", "list", "--root", "--json"],
        ["meetings", "list", "--limit"], ["meetings", "list", "--limit", "0"],
        ["meetings", "list", "--since", "2026-02-30"], ["meetings", "list", "--bogus"],
        ["meetings", "show"], ["meetings", "show", ""], ["meetings", "show", "id", "--archived"],
        ["install"], ["uninstall"], ["other"] })
        Require(Run(bad) is { Code: 2, Output: "", Error.Length: > 0 }, "Invalid arguments did not produce a usage error.");

    Meeting Make(string title, int day, double seconds = 120)
    {
        var date = new DateTime(2026, 9, day, 10, 0, 0, DateTimeKind.Local);
        var created = archive.Create(title, "teams", new DateTimeOffset(date), ["Local", "Guest"]);
        return archive.SetState(created, "complete", seconds);
    }

    archive.CreateFolder("Finance");
    var budget = archive.Move(Make("Budget review", 3, 3690), "Finance");
    var design = Make("Design review", 9);
    var newest = Make("Budget planning", 17);
    var archived = archive.SetArchived(Make("Older notes", 18), true);
    var part = Make("Budget continued", 4, 21);
    archive.SaveNotes(budget, "Private notes stay out of the report.");
    archive.SaveSummary(budget, "A synthetic summary.");
    budget = archive.SaveTranscript(budget, [new(0, 1, "Guest", "Test words.")]);
    budget = archive.Merge(budget, part);
    var metadata = Path.Combine(budget.Directory, "raw", "metadata.json");
    var contents = JsonNode.Parse(File.ReadAllText(metadata))!;
    contents["participants"]![0]!["isLocalUser"] = true;
    File.WriteAllText(metadata, contents.ToJsonString());
    archive.SaveTranscript(design, [new(0, 1, "Guest", "Example.")]);
    var hidden = Path.Combine(design.Directory, ".pipit");
    Directory.Move(Path.Combine(design.Directory, "raw"), hidden);
    if (!OperatingSystem.IsWindows())
        Directory.CreateSymbolicLink(Path.Combine(hidden, "tracks"), otherMeetings);
    if (args is ["--swift-cli", var swift])
    {
        string[][] commands = [["root"], ["meetings", "list"], ["meetings", "list", "--archived"],
            ["meetings", "list", "--since", "2026-09-09", "--limit", "2"],
            ["meetings", "list", "--title", "BUDGET", "--folder", "finance"],
            ["meetings", "show", budget.Id[..10]], ["meetings", "show", archived.Id], ["meetings", "show", design.Id]];
        foreach (var command in commands)
        {
            foreach (bool json in new[] { false, true })
            {
                string[] flags = json ? ["--json"] : [];
                string[] arguments = [.. command, .. flags, "--root", meetingsRoot];
                var start = new ProcessStartInfo(Path.GetFullPath(swift)) { UseShellExecute = false, RedirectStandardOutput = true };
                foreach (var arg in arguments) start.ArgumentList.Add(arg);
                using var process = Process.Start(start) ?? throw new InvalidOperationException("Couldn’t start the Swift CLI.");
                string expected = process.StandardOutput.ReadToEnd();
                process.WaitForExit();
                var result = Run(arguments);
                Require(process.ExitCode == 0 && result.Code == 0, "One CLI could not read the synthetic archive.");
                bool matches = json ? JsonNode.DeepEquals(JsonNode.Parse(expected), JsonNode.Parse(result.Output)) :
                    expected == result.Output;
                Require(matches, $"CLI output mismatch in {string.Join(' ', command)}.\nSwift\n{expected}\nDesktop\n{result.Output}");
            }
        }
        Console.WriteLine($"{commands.Length * 2} text and JSON reports matched the Swift CLI.");
    }
    else if (args.Length != 0) throw new ArgumentException("Pass --swift-cli and the path to pipit-cli, or no options.");
    var pending = Make("Incomplete trim", 19);
    File.WriteAllText(Path.Combine(pending.Directory, "raw", "desktop.trim.json"), "{}");
    Directory.CreateDirectory(Path.Combine(meetingsRoot, "Meetings"));
    Require(Json("root", "--root", meetingsRoot).GetProperty("root").GetString() == meetingsRoot,
        "A nested Meetings folder displaced the archive chosen with --root.");
    if (!OperatingSystem.IsWindows())
    {
        var outside = Path.Combine(scratch, "other.md");
        File.WriteAllText(outside, "This document is outside the archive.");
        File.CreateSymbolicLink(newest.NotesPath, outside);
        var redirected = Directory.CreateDirectory(Path.Combine(scratch, "redirected")).FullName;
        Directory.CreateSymbolicLink(Path.Combine(redirected, "Meetings"), meetingsRoot);
        Require(Run("root", "--root", redirected, "--json") is { Code: 1, Output: "" },
            "The CLI recommended a linked folder that it cannot safely read.");
        Require(Run("meetings", "list", "--root", redirected) is { Code: 1, Output: "" },
            "The CLI followed a linked Meetings folder outside the selected archive.");
    }
    var before = Snapshot(scratch);

    string[] Titles(params string[] options) => Json(["meetings", "list", .. options])
        .GetProperty("meetings").EnumerateArray().Select(item => item.GetProperty("title").GetString()!).ToArray();
    Require(Titles().SequenceEqual([newest.Title, design.Title, budget.Title]), "The list should be newest first.");
    Require(Titles("--root", meetingsRoot).SequenceEqual(Titles()), "An explicit archive silently selected its subfolder.");
    Require(Titles("--title", "BUDGET").SequenceEqual([newest.Title, budget.Title]), "Title filtering failed.");
    Require(Titles("--folder", "finance").SequenceEqual([budget.Title]), "Folder filtering failed.");
    Require(Titles("--since", "2026-09-09").SequenceEqual([newest.Title, design.Title]), "Local date filtering failed.");
    Require(Titles("--limit", "1", "--title", "review").SequenceEqual([design.Title]), "Limit ran before filters.");
    Require(Titles("--archived")[0] == archived.Title, "Archived meeting missing.");
    Require(Titles("--root", other).Length == 0, "An empty explicit archive fell back to the real archive.");
    var text = Run("meetings", "list").Output;
    Require(text.Split('\n', StringSplitOptions.RemoveEmptyEntries).Length == 3 &&
        text.Contains("\t1h01m\tcomplete\tBudget review"), "Plain list lost a row or formatted the duration incorrectly.");
    var ambiguous = Run("meetings", "show", "2026-09");
    Require(ambiguous.Code == 1 && ambiguous.Error.Contains("matches 4 meetings") &&
        Run("meetings", "show", "2034") is { Code: 1, Output: "" }, "Missing or ambiguous meeting IDs were accepted.");
    var detail = Json("meetings", "show", budget.Id[..10]);
    var entry = detail.GetProperty("meeting");
    Require(entry.GetProperty("id").GetString() == budget.Id && entry.GetProperty("durationSeconds").GetDouble() == 3711 &&
        entry.GetProperty("hasTranscript").GetBoolean() && entry.GetProperty("folder").GetString() == "Finance" &&
        entry.GetProperty("startedAt").GetString()!.EndsWith('Z'), "The report lost a meeting field.");
    var people = detail.GetProperty("participants");
    Require(people[0].GetProperty("isLocalUser").GetBoolean() && !people[1].GetProperty("isLocalUser").GetBoolean(),
        "The report lost the local participant flag.");
    var files = detail.GetProperty("recordings");
    Require(files.GetArrayLength() == 2 && files[0].GetProperty("transcript").GetString() == budget.TranscriptPath &&
        files[0].GetProperty("summary").GetString() == budget.SummaryPath &&
        files[0].GetProperty("notes").GetString() == budget.NotesPath && !files[0].TryGetProperty("recording", out _),
        "Files or linked recordings were reported incorrectly.");
    Require(!Json("meetings", "show", newest.Id).GetProperty("recordings")[0].TryGetProperty("notes", out _),
        "An absent or linked file appeared in the report.");
    var plain = Run("meetings", "show", budget.Id);
    Require(plain.Output.Contains("participants: Local, Guest") && !plain.Output.Contains("Private notes"),
        "Show should print participants and file paths only.");
    var mac = Json("meetings", "show", design.Id);
    Require(mac.GetProperty("meeting").GetProperty("hasTranscript").GetBoolean() &&
        mac.GetProperty("recordings")[0].GetProperty("transcript").GetString() == design.TranscriptPath &&
        !Directory.Exists(Path.Combine(design.Directory, "raw")), "The Mac transcript was missing from the report.");
    Require(before.SequenceEqual(Snapshot(scratch)), "Reading the archive changed its contents.");
    Console.WriteLine("CLI checks passed for settings, arguments, filters, file paths and linked recordings.");
}
finally { Directory.Delete(scratch, true); }

static void Require(bool condition, string reason)
{
    if (!condition) throw new InvalidOperationException(reason);
}

static string[] Snapshot(string root) => Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)
    .Order(StringComparer.Ordinal)
    .Select(path => $"{path} {File.GetLastWriteTimeUtc(path).Ticks} {Convert.ToHexString(File.ReadAllBytes(path))}")
    .ToArray();
