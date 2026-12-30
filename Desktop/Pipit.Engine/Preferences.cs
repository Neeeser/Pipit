using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32;

namespace Pipit.Engine;

public enum SummaryProvider { Disabled, Ollama, OpenAI, OpenRouter, Compatible }
public enum Appearance { System, Light, Dark }

public sealed record Preferences
{
    public bool AllowsAutomaticSummary(Preferences current) =>
        AutoSummarize && current.AutoSummarize && current.SummaryProvider != SummaryProvider.Disabled &&
        SummaryProvider == current.SummaryProvider && CompatibleEndpoint == current.CompatibleEndpoint &&
        SummaryModel == current.SummaryModel;

    public bool SetupComplete { get; init; }
    public bool Automatic { get; init; }
    public bool BrowserDetection { get; init; }
    public bool LiveText { get; init; } = true;
    public bool Notify { get; init; } = true;
    public bool RememberVoices { get; init; }
    public bool RemoveEcho { get; init; } = true;
    public bool KeepRunning { get; init; } = true;
    public bool StartAtLogin { get; init; }
    public bool AutoCloudTranscription { get; init; }
    public CloudSpeech.OpenAISpeechModel CloudModel { get; init; } = CloudSpeech.OpenAISpeechModel.Transcribe;
    public bool AutoSummarize { get; init; }
    public Appearance Appearance { get; init; }
    public string LocalName { get; init; } = "You";
    public string Language { get; init; } = "";
    public string? StorageRoot { get; init; }
    public SummaryProvider SummaryProvider { get; init; }
    public string SummaryModel { get; init; } = "";
    public string CompatibleEndpoint { get; init; } = "";
    public string[] EnabledApps { get; init; } = ["teams", "zoom", "discord", "slack", "meet", "facetime"];
}

public sealed class Profile(string directory)
{
    public static string DefaultDirectory => Archive.DesktopPaths.ProfileDirectory;

    public string DirectoryPath { get; } = Path.GetFullPath(directory);
    public string Models => Path.Combine(DirectoryPath, "Models");
    public string Staging => Path.Combine(DirectoryPath, "Capture");
    private string Settings => Path.Combine(DirectoryPath, "settings.json");

    private static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web)
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter() }
    };

    public Preferences Load()
    {
        if (!File.Exists(Settings)) return new();
        var settings = JsonSerializer.Deserialize<Preferences>(File.ReadAllBytes(Settings), Options);
        if (settings is not { LocalName: not null, Language: not null, SummaryModel: not null,
            CompatibleEndpoint: not null, EnabledApps: not null } ||
            settings.StorageRoot != null && !Path.IsPathFullyQualified(settings.StorageRoot) ||
            !Enum.IsDefined(settings.CloudModel) || !Enum.IsDefined(settings.SummaryProvider) || !Enum.IsDefined(settings.Appearance))
            throw new InvalidDataException("Pipit couldn’t read your settings.");
        return settings;
    }

    public void Save(Preferences preferences) => Replace(Settings, JsonSerializer.SerializeToUtf8Bytes(preferences, Options));

    public void Save(Preferences preferences, bool? browser, bool? login, Action? changeKey)
    {
        SettingsSave.Apply(save =>
        {
            save.Write(Settings, JsonSerializer.SerializeToUtf8Bytes(preferences, Options));
            if (browser.HasValue) BrowserHost.Register(this, browser.Value, save);
            if (OperatingSystem.IsWindows() && login.HasValue)
                save.Register(@"Software\Microsoft\Windows\CurrentVersion\Run", "Pipit",
                    $"\"{Environment.ProcessPath}\" --background", login.Value, PreviousLogin);
            // The key write is atomic. Keep it last so no later step needs to
            // restore a secret or keep a plaintext backup.
            changeKey?.Invoke();
        });
    }

    internal static bool PreviousLogin(string value)
    {
        const string arguments = "\" --background";
        if (value.Length <= arguments.Length + 1 || value[0] != '"' || !value.EndsWith(arguments, StringComparison.Ordinal)) return false;
        string path = value[1..^arguments.Length];
        return !path.Contains('"') && Path.IsPathFullyQualified(path) &&
            Path.GetFileName(path).Equals("Pipit.exe", StringComparison.OrdinalIgnoreCase);
    }

    public static void Replace(string path, ReadOnlySpan<byte> content)
    {
        var directory = Path.GetDirectoryName(Path.GetFullPath(path))!;
        if (OperatingSystem.IsWindows()) Directory.CreateDirectory(directory);
        else Directory.CreateDirectory(directory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        string temporary = Path.Combine(directory, $".{Guid.NewGuid():N}.tmp");
        try
        {
            var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write };
            if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            using (var writer = new FileStream(temporary, options))
            {
                writer.Write(content);
                writer.Flush(true);
            }
            File.Move(temporary, path, overwrite: true);
        }
        finally { File.Delete(temporary); }
    }

    // A changed endpoint must never inherit a token that belongs to another service.
    private string KeyPath(Uri endpoint) => Path.Combine(DirectoryPath,
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(endpoint.AbsoluteUri))) + ".key");

    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, string> temporaryKeys = new(StringComparer.Ordinal);
    public void SetKey(Uri endpoint, string key)
    {
        if (!OperatingSystem.IsWindows())
        {
            temporaryKeys[endpoint.AbsoluteUri] = key;
            return;
        }
        if (key.Length == 0) File.Delete(KeyPath(endpoint));
        else Replace(KeyPath(endpoint),
            ProtectedData.Protect(Encoding.UTF8.GetBytes(key), null, DataProtectionScope.CurrentUser));
    }

    public string Key(Uri endpoint)
    {
        if (!OperatingSystem.IsWindows()) return temporaryKeys.GetValueOrDefault(endpoint.AbsoluteUri, "");
        if (!File.Exists(KeyPath(endpoint))) return "";
        return Encoding.UTF8.GetString(ProtectedData.Unprotect(File.ReadAllBytes(KeyPath(endpoint)),
            null, DataProtectionScope.CurrentUser));
    }

    public bool HasUsableKey(Uri endpoint)
    {
        try { return Key(endpoint) is { Length: > 0 } key && key.All(c => c is >= '!' and <= '~'); }
        catch (Exception ex) when (ex is CryptographicException or IOException or UnauthorizedAccessException) { return false; }
    }
}

// A save can touch several browser manifests and registry values. Undo changes
// in reverse order if a later write fails, including on a partially configured PC.
internal sealed class SettingsSave
{
    private readonly Stack<Action> undo = new();

    internal static void Apply(Action<SettingsSave> update)
    {
        var save = new SettingsSave();
        try { update(save); }
        catch (Exception error)
        {
            List<Exception> failures = [error];
            while (save.undo.TryPop(out var restore))
            {
                try { restore(); }
                catch (Exception failure) { failures.Add(failure); }
            }
            if (failures.Count > 1) throw new AggregateException(failures);
            throw;
        }
    }

    internal void Write(string path, byte[]? content)
    {
        byte[]? before = File.Exists(path) ? File.ReadAllBytes(path) : null;
        void Put(byte[]? bytes)
        {
            if (bytes == null) File.Delete(path);
            else Profile.Replace(path, bytes);
        }
        Put(content);
        undo.Push(() => Put(before));
    }

    [SupportedOSPlatform("windows")]
    internal void Register(string path, string name, string target, bool enable, Func<string, bool>? priorCopy = null)
    {
        using var existing = Registry.CurrentUser.OpenSubKey(path);
        var before = existing?.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
        if (before != null && (before is not string || existing!.GetValueKind(name) != RegistryValueKind.String))
        {
            if (enable) throw new InvalidOperationException("Another program has already registered this name.");
            return;
        }
        SetRegistration((string?)before, target, enable, value =>
        {
            using var key = Registry.CurrentUser.CreateSubKey(path);
            if (value == null) key.DeleteValue(name, throwOnMissingValue: false);
            else key.SetValue(name, value);
        }, priorCopy);
    }

    internal void SetRegistration(string? before, string target, bool enable, Action<string?> write,
        Func<string, bool>? priorCopy = null)
    {
        bool ours = string.Equals(before, target, StringComparison.OrdinalIgnoreCase);
        if (enable == ours) return;
        if (enable && before != null && priorCopy?.Invoke(before) != true)
            throw new InvalidOperationException("Another program has already registered this name.");
        write(enable ? target : null);
        undo.Push(() => write(before));
    }
}
