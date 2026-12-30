using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    // A background processing pass and an edit from another window must never write stale metadata.
    private static readonly Lock Gate = new();
    private static readonly HashSet<string> Trimming = new(StringComparer.OrdinalIgnoreCase);
    private static readonly StringComparer Names = StringComparer.OrdinalIgnoreCase;
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { WriteIndented = true };
    private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;

    private string MeetingsRoot => IsMeetingsDirectory ? Root : Path.Combine(Root, "Meetings");
    private string FoldersRoot => Path.Combine(MeetingsRoot, "Folders");
    private string TrashRoot => Path.Combine(Root, ".Trash");
    private static string Raw(string directory, string name) => Path.Combine(directory, "raw", name);
    private static string Stamp(DateTimeOffset date) => date.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", Invariant);
    private static string Now => Stamp(DateTimeOffset.UtcNow);
    private static string MetadataPath(string directory) => Raw(directory, "metadata.json");

    private static string? Field(JsonNode? node, string name) => node?[name]?.GetValue<string>();
    private static string Required(JsonNode node, string name) => Field(node, name)
        ?? throw new InvalidDataException("This meeting is missing information. Check the files in its folder.");
    private static double Number(JsonNode node, string name) => node[name]?.GetValue<double>() ?? 0;
    private static DateTimeOffset Date(JsonNode node, string name) =>
        DateTimeOffset.Parse(Required(node, name), Invariant, DateTimeStyles.AssumeUniversal);
    private static JsonObject Object(JsonNode node, string name) => node[name]?.AsObject()
        ?? throw new InvalidDataException("This meeting is missing information. Check the files in its folder.");
    private static JsonArray ArrayOf(JsonNode node, string name) => node[name]?.AsArray() ?? [];
    private static JsonObject Document<T>(T value) => JsonSerializer.SerializeToNode(value, Json)!.AsObject();
    private static JsonArray Values(IEnumerable<string> items) => new(items.Select(item => (JsonNode?)item).ToArray());
    private static bool Unreadable(Exception error) => error is IOException or UnauthorizedAccessException
        or JsonException or FormatException or InvalidOperationException or InvalidDataException or ArgumentException
        or OverflowException;

    // Archives can be restored from elsewhere. Never follow links from one into a different folder.
    private string Check(string path)
    {
        var full = Path.GetFullPath(path);
        var relative = Path.GetRelativePath(Root, full);
        if (Path.IsPathFullyQualified(relative) || relative == ".." ||
            relative.StartsWith(".." + Path.DirectorySeparatorChar, StringComparison.Ordinal))
            throw new InvalidDataException("Choose a meeting inside this archive.");
        var current = Root;
        foreach (var part in relative.Split(Path.DirectorySeparatorChar))
        {
            current = Path.Combine(current, part);
            if (IsLink(current))
                throw new InvalidDataException("Pipit cannot open a link inside a meeting. Choose the original folder.");
        }
        return full;
    }

    private static bool IsLink(string path)
    {
        try { return File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint); }
        catch (FileNotFoundException) { return false; }
        catch (DirectoryNotFoundException) { return false; }
    }

    private IEnumerable<string> Directories(string path)
    {
        if (!Directory.Exists(Check(path))) return [];
        return Directory.GetDirectories(path, "*", new EnumerationOptions
        {
            AttributesToSkip = FileAttributes.ReparsePoint,
            IgnoreInaccessible = false
        }).Where(child => !Path.GetFileName(child).StartsWith('.'));
    }

    private void RequireWritable()
    {
        if (ReadOnly) throw new InvalidOperationException("This archive is open for reading only.");
    }

    private string MakeDirectory(string directory)
    {
        RequireWritable();
        Check(directory);
        if (OperatingSystem.IsWindows()) Directory.CreateDirectory(directory);
        else Directory.CreateDirectory(directory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return directory;
    }

    private JsonObject ReadJson(string file) =>
        JsonNode.Parse(File.ReadAllBytes(Check(file)))?.AsObject()
        ?? throw new InvalidDataException("Pipit could not read a meeting file. Check that the file is complete.");

    private string TextIfPresent(string file) => File.Exists(Check(file)) ? File.ReadAllText(file) : "";

    private static FileStream CreateFile(string file)
    {
        var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None };
        if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        return new FileStream(file, options);
    }

    private void Write(string file, JsonNode document, bool replace = true) =>
        Write(file, document.ToJsonString(Json) + "\n", replace);

    private void Write(string file, string content, bool replace = true)
    {
        Check(file);
        var parent = MakeDirectory(Path.GetDirectoryName(file)!);
        var temp = Path.Combine(parent, $".{Guid.NewGuid():N}.tmp");
        try
        {
            using (var stream = CreateFile(temp))
            {
                stream.Write(Encoding.UTF8.GetBytes(content));
                stream.Flush(flushToDisk: true);
            }
            File.Move(temp, file, overwrite: replace);
        }
        finally { File.Delete(temp); }
    }

    private static string OneLine(string text) => string.Join(' ', text.Split((char[]?)null,
        StringSplitOptions.RemoveEmptyEntries)).Trim();

    private static bool InvalidCharacter(char c) => char.IsControl(c) || "<>:\"/\\|?*".Contains(c);

    private static string ValidateName(string value)
    {
        var stem = value.Split('.')[0].TrimEnd().ToUpperInvariant();
        if (string.IsNullOrWhiteSpace(value) || value.StartsWith('.') || value.EndsWith('.') ||
            value != value.Trim() || value.Any(InvalidCharacter) || Encoding.UTF8.GetByteCount(value) > 255 ||
            stem is "CON" or "NUL" or "PRN" or "AUX" or "CONIN$" or "CONOUT$" ||
            (stem.Length == 4 && stem[..3] is "COM" or "LPT" && "0123456789¹²³".Contains(stem[3])))
            throw new ArgumentException("Choose a folder name without reserved words or special characters.");
        return value;
    }

    private static string DirectoryName(string title, DateTimeOffset start)
    {
        var clean = OneLine(new string(title.Select(c => InvalidCharacter(c) ? ' ' : c).ToArray())).Trim(' ', '.');
        var shortened = new StringBuilder();
        var count = 0;
        foreach (var rune in clean.EnumerateRunes())
        {
            if (++count > 60 || shortened.Length + rune.Utf16SequenceLength > 100) break;
            shortened.Append(rune);
        }
        var name = shortened.Length == 0 ? "Recording" : shortened.ToString().TrimEnd(' ', '.');
        var dated = $"{name} ({start.ToString("MMM d, h-mm tt", Invariant)})";
        try { return ValidateName(dated); }
        catch (ArgumentException) { return ValidateName("_" + dated); }
    }

    private string Month(DateTimeOffset start) =>
        Path.Combine(MeetingsRoot, start.ToString("yyyy", Invariant), start.ToString("MM", Invariant));

    private string Destination(string parent, string name)
    {
        MakeDirectory(parent);
        var existing = Directory.EnumerateFileSystemEntries(parent).Select(Path.GetFileName).ToHashSet(Names);
        var candidate = ValidateName(name);
        for (int i = 2; existing.Contains(candidate); i++)
            candidate = ValidateName($"{name} {i}");
        return Check(Path.Combine(parent, candidate));
    }

    private static string CleanName(string name)
    {
        var clean = OneLine(name);
        return clean.Length == 0 ? throw new ArgumentException("Enter a name.") : clean;
    }
}
