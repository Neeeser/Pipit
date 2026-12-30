using System.Text;
using System.Text.Json;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    /// A Mac and desktop recorder must never recover one another's open recordings.
    /// The desktop root contains Meetings. The Swift app stores the path to Meetings itself.
    public static bool OverlapsMacArchive(string root) =>
        OperatingSystem.IsMacOS() && OverlapsMacArchive(root,
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile, Environment.SpecialFolderOption.DoNotVerify));

    internal static bool OverlapsMacArchive(string root, string home)
    {
        if (!Path.IsPathFullyQualified(root) || !Path.IsPathFullyQualified(home)) return true;
        var proposed = ResolveDirectory(Path.Combine(root, "Meetings"));
        bool Overlaps(string native)
        {
            var path = ResolveDirectory(native);
            return Within(proposed, path) || Within(path, proposed);
        }

        if (Overlaps(Path.Combine(home, "Documents", "Pipit", "Meetings"))) return true;
        var settings = Path.Combine(home, "Library", "Application Support", "Pipit", "settings.json");
        if (!File.Exists(settings)) return false;
        try
        {
            using var input = File.OpenRead(settings);
            using var json = JsonDocument.Parse(input);
            if (json.RootElement.ValueKind != JsonValueKind.Object ||
                !json.RootElement.TryGetProperty("storageRootPath", out var value) ||
                value.ValueKind != JsonValueKind.String || value.GetString() is not { } path ||
                !Path.IsPathFullyQualified(path)) return false;
            return Overlaps(path);
        }
        catch (JsonException)
        {
            // The Swift app falls back to its default archive when settings cannot be decoded.
            return false;
        }
    }

    private static bool Within(string child, string parent) =>
        Names.Equals(child, parent) || child.StartsWith(
            Path.EndsInDirectorySeparator(parent) ? parent : parent + Path.DirectorySeparatorChar,
            StringComparison.OrdinalIgnoreCase);

    private static string ResolveDirectory(string path)
    {
        var full = Path.GetFullPath(path);
        var current = Path.GetPathRoot(full)!;
        foreach (var part in full[current.Length..].Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            current = Path.Combine(current, part);
            var segment = new DirectoryInfo(current);
            if (segment.LinkTarget != null)
                current = segment.ResolveLinkTarget(returnFinalTarget: true)?.FullName
                    ?? throw new IOException("Choose the original meetings folder instead of a broken link.");
        }
        return Path.TrimEndingDirectorySeparator(current).Normalize(NormalizationForm.FormC);
    }
}
