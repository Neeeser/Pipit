using System.Runtime.InteropServices;
using System.Text.Json;

namespace Pipit.Engine;

public static class Diagnostics
{
    private static readonly Lock Gate = new();
    private const int Limit = 200;
    private sealed record Failure(DateTimeOffset Time, string Operation, string Category);

    private static string Operation(string? value) => value switch
    {
        "models" or "capture" or "detect" or "import" or "playback" or "process" or "summary" or
        "speaker_events" or "save_failure" or "rejoin" or "archive" or "browser" or "live" or
        "startup" or "shutdown" or "ui" or "crash" or "echo" or "voice" or "notes" or "bookmarks" => value,
        _ => "other"
    };

    private static string Category(string? value) => value switch
    {
        "access" or "network" or "missing" or "storage" or "format" or "cancelled" or "platform" or "component"
            or "local_model" or "cloud_speech" => value,
        _ => "unexpected"
    };

    // Exception messages can contain meeting text, credentials or paths.
    public static void Record(Profile profile, string operation, Exception error)
    {
        lock (Gate)
        {
            try
            {
                var file = Path.Combine(profile.DirectoryPath, "events.json");
                if (new FileInfo(file).LinkTarget != null) return;
                string kind = error switch
                {
                    UnauthorizedAccessException => "access",
                    HttpRequestException => "network",
                    FileNotFoundException => "missing",
                    IOException => "storage",
                    InvalidDataException or JsonException => "format",
                    OperationCanceledException => "cancelled",
                    PlatformNotSupportedException => "platform",
                    DllNotFoundException => "component",
                    LocalModelRequiredException => "local_model",
                    CloudSpeech.OpenAISpeechException => "cloud_speech",
                    _ => "unexpected"
                };
                var list = Read(profile).TakeLast(Limit - 1).Append(new(DateTimeOffset.UtcNow, Operation(operation), kind));
                Profile.Replace(file, JsonSerializer.SerializeToUtf8Bytes(list));
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException) { }
        }
    }

    private static Failure[] Read(Profile profile)
    {
        try
        {
            var file = Path.Combine(profile.DirectoryPath, "events.json");
            if (!File.Exists(file) || File.GetAttributes(file).HasFlag(FileAttributes.ReparsePoint)) return [];
            using var input = File.Open(file, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            if (input.Length > 1024 * 1024) return [];
            var bytes = new byte[(int)input.Length];
            input.ReadExactly(bytes);
            var events = JsonSerializer.Deserialize<Failure?[]>(bytes) ?? [];
            // Restored event files may contain data from other versions. Only export known categories.
            return events.OfType<Failure>().TakeLast(Limit)
                .Select(e => new Failure(e.Time, Operation(e.Operation), Category(e.Category))).ToArray();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException) { return []; }
    }

    public static string Report(Profile profile, bool installed) => JsonSerializer.Serialize(new
    {
        version = Pipit.Archive.DesktopBuild.Version,
        platform = OperatingSystem.IsWindows() ? "windows" : OperatingSystem.IsLinux() ? "linux" : "mac",
        build = Environment.OSVersion.Version.ToString(),
        architecture = RuntimeInformation.ProcessArchitecture.ToString(),
        speechInstalled = installed,
        failures = Read(profile)
    }, new JsonSerializerOptions { WriteIndented = true });
}
