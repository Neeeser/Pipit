using System.Reflection;
using System.Text.Json;
using Pipit.Archive;

namespace Pipit.CommandLine;

internal readonly record struct CommandResult(int Code, string Output, string Error);

internal static class Commands
{
    private const string Usage = """
        pipit root                          Print the meetings folder.
        pipit meetings list                 List meetings, newest first.
              [--limit N] [--since YYYY-MM-DD] [--folder NAME] [--title TEXT] [--archived]
        pipit meetings show ID              Show participants and files for a meeting.
        pipit --version

        Add --json for machine-readable output. Use --root PATH to read another meetings folder.
        Add --archived to include archived meetings. A unique prefix of a meeting ID works with show.
        """;

    public static CommandResult Run(string[] args, string profile, string defaultRoot)
    {
        try
        {
            var request = Invocation.Parse(args);
            string output = request.Command switch
            {
                Command.Help => Usage + "\n",
                Command.Version => $"pipit {Version()}\n",
                _ => new MeetingReport(MeetingArchive.OpenMeetingsDirectory(FindRoot(request, profile, defaultRoot))).Render(request)
            };
            return new(0, output, "");
        }
        catch (UsageError error)
        {
            return new(2, "", $"{Plain(error.Message)}\nRun `pipit --help` for the commands.\n");
        }
        catch (JsonException)
        {
            return new(1, "", "Pipit couldn’t read a JSON file. Check the meetings folder and settings.json.\n");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException
            or InvalidOperationException or ArgumentException or NotSupportedException or OverflowException)
        {
            return new(1, "", Plain(error.Message) + "\n");
        }
    }

    private static string Version() => typeof(Commands).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()
        ?.InformationalVersion.Split('+')[0] ?? "development build";

    // Keep the CLI independent of the desktop's speech models and credential storage.
    private sealed record Settings(string? StorageRoot);

    private static string FindRoot(Invocation request, string profile, string defaultRoot)
    {
        string? root = request.Root;
        if (root == null)
        {
            var settings = Path.Combine(profile, "settings.json");
            if (Path.IsPathFullyQualified(profile) && File.Exists(settings))
            {
                var preferences = JsonSerializer.Deserialize<Settings>(File.ReadAllBytes(settings), JsonSerializerOptions.Web)
                    ?? throw new InvalidDataException("Check settings.json or use --root to choose a meetings folder.");
                root = preferences.StorageRoot;
            }
            root ??= defaultRoot;
            if (!Path.IsPathFullyQualified(root))
                throw new InvalidDataException("Choose a meetings folder in Pipit or pass --root PATH.");
            // The desktop preference points one level above the folder that the
            // Swift CLI and its scripts use as their root.
            root = Path.Combine(root, "Meetings");
        }
        if (root == "~" || root.StartsWith("~/", StringComparison.Ordinal) ||
            (OperatingSystem.IsWindows() && root.StartsWith(@"~\", StringComparison.Ordinal)))
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            root = root.Length == 1 ? home : Path.Combine(home, root[2..]);
        }
        var path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root));
        if (request.Root != null && Directory.Exists(Path.Combine(path, "Meetings")))
        {
            // A copied archive may contain a second Meetings directory. Honor
            // the selected archive before accepting its Desktop parent folder.
            MeetingArchive.OpenMeetingsDirectory(path).CheckedPath(path);
            if (!Path.GetFileName(path).Equals("Meetings", StringComparison.OrdinalIgnoreCase) &&
                !Directory.EnumerateDirectories(path).Select(Path.GetFileName)
                    .Any(name => name == "Folders" || (name is { Length: 4 } && name.All(char.IsAsciiDigit))))
                path = Path.Combine(path, "Meetings");
        }
        if (!Directory.Exists(path))
            throw new DirectoryNotFoundException($"No meetings folder at {path}. Open Pipit once or pass --root PATH.");
        return path;
    }

    // Prevent a title, identifier or error from changing the terminal or adding a row.
    internal static string Plain(string value) => new(value.Select(c => char.IsControl(c) ? ' ' : c).ToArray());
}
