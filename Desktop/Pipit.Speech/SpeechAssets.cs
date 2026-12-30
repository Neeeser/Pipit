using System.Formats.Tar;
using System.IO.Compression;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace Pipit.Speech;

internal sealed record Asset(string Name, string Url, long Bytes, string Sha256, string Label);

internal sealed class SpeechAssets
{
    public const string EngineVersion = "0.6.0";
    public const string Speech = "cohere-transcribe-2.0-nano-Q8_0.gguf";
    public const string Separation = "Nemotron-3-Diarization-Q8_0.gguf";
    public const string Detection = "silero-vad-v6.2-F32.gguf";
    public const string Identity = "wespeaker_en_voxceleb_resnet34_LM.onnx";

    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromMinutes(2) };
    private static readonly SemaphoreSlim InstallGate = new(1);
    private readonly string directory;
    private readonly HttpClient client;
    private readonly Asset[] assets;
    private readonly Dictionary<string, (DateTime Modified, bool Valid)> verified = new();

    public SpeechAssets(string directory, HttpClient? client = null, Asset[]? manifest = null)
    {
        this.directory = Path.GetFullPath(directory);
        this.client = client ?? Http;
        assets = manifest ??
        [
            RuntimeAsset(),
            new(Detection,
                $"https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/a9b2d61c20ae4ddf3644edb34969e8185a485448/{Detection}",
                1241056, "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6",
                "speech detection"),
            new(Identity,
                $"https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/{Identity}",
                26530589, "ce2c5db3fb2c438f1d58de35577c951bc27ea0d41ef74968de4a480a1a59e39b",
                "voice recognition"),
            new(Separation,
                $"https://huggingface.co/handy-computer/Nemotron-3-Diarization-gguf/resolve/dfb4385f5adcd8a108821404b787dbf3835b4590/{Separation}",
                108664384, "8bb6dbb3de10c94f2b413e83e0219f6a7c4a86e3a9be3074e2b46e17b9770028",
                "speaker separation"),
            new(Speech,
                $"https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/{Speech}",
                527797280, "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89",
                "transcription")
        ];
    }

    internal static Asset RuntimeAsset()
    {
        (string target, long bytes, string digest) = (OperatingSystem.IsWindows(), OperatingSystem.IsLinux(),
            OperatingSystem.IsMacOS(), RuntimeInformation.ProcessArchitecture) switch
        {
            (true, _, _, Architecture.X64) => ("windows-x86_64-cpu-vulkan", 18044508,
                "d30604227513b5b6545544940806379b5d4e2349efd47265d4db6611cdab453f"),
            (_, true, _, Architecture.X64) => ("linux-x86_64-cpu-vulkan", 22614272,
                "6c5825c73f98f7413c66450fabb31e9c3213434f9491356aa78e09ea8964da6d"),
            (_, true, _, Architecture.Arm64) => ("linux-aarch64-cpu-vulkan", 18271700,
                "22f68478b923c78cb3a9bd2e7a014dc3f978397db81cffc379d47c53299184f4"),
            (_, _, true, Architecture.Arm64) => ("macos-arm64-metal", 2823711,
                "fd0449374270bf29e38669dbb503d9ab646b0ee6f04a6fff208f2e76c41bde2a"),
            (_, _, true, Architecture.X64) => ("macos-x86_64-cpu", 1913238,
                "0b5382a82b973c6d2bed58a6fb309af0eb863fc3296a220d5f548dc2c7c3967f"),
            _ => throw new PlatformNotSupportedException("Pipit has no offline speech engine for this processor.")
        };
        string name = $"transcribe-native-{EngineVersion}-{target}.tar.gz";
        return new(name, $"https://github.com/handy-computer/transcribe.cpp/releases/download/v{EngineVersion}/{name}",
            bytes, digest, "the offline speech engine");
    }

    public string FilePath(string name) => Path.Combine(directory, name);
    public long DownloadBytes => assets.Sum(asset => asset.Bytes);

    // A status check on the UI thread should never hash the entire model.
    // Loading a model always goes through VerifyAsync.
    public bool IsInstalled => assets.All(asset =>
    {
        var file = new FileInfo(FilePath(asset.Name));
        if (!file.Exists || file.Length != asset.Bytes || file.LinkTarget != null) return false;
        lock (verified)
            return !verified.TryGetValue(asset.Name, out var record) || record.Modified != file.LastWriteTimeUtc || record.Valid;
    });

    public async Task RemoveModelsAsync(CancellationToken token)
    {
        await InstallGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            if (!Directory.Exists(directory)) return;
            if (new DirectoryInfo(directory).LinkTarget != null)
                throw new IOException("Open the original models folder to remove the speech models.");
            // Windows locks the loaded DLLs until exit. Leave the engine
            // directory and any unrelated files alone.
            foreach (var asset in assets)
            {
                token.ThrowIfCancellationRequested();
                File.Delete(FilePath(asset.Name));
                File.Delete(FilePath(asset.Name) + ".partial");
                lock (verified) verified.Remove(asset.Name);
            }
        }
        finally { InstallGate.Release(); }
    }

    public async Task InstallAsync(IProgress<SpeechProgress>? progress, CancellationToken token)
    {
        await InstallGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            Directory.CreateDirectory(directory);
            long done = 0;
            foreach (Asset asset in assets)
            {
                token.ThrowIfCancellationRequested();
                if (!await MatchesAsync(asset, token, useCache: false).ConfigureAwait(false))
                {
                    await DownloadAsync(asset, done, progress, token).ConfigureAwait(false);
                }
                done += asset.Bytes;
                progress?.Report(new("Checking speech models", (double)done / DownloadBytes));
            }
        }
        finally
        {
            InstallGate.Release();
        }
    }

    public async Task VerifyAsync(CancellationToken token)
    {
        foreach (Asset asset in assets)
        {
            token.ThrowIfCancellationRequested();
            if (!await MatchesAsync(asset, token, useCache: true).ConfigureAwait(false))
                throw new InvalidDataException("A speech file is missing or damaged. Download the speech models again.");
        }
    }

    private async Task<bool> MatchesAsync(Asset asset, CancellationToken token, bool useCache)
    {
        var file = new FileInfo(FilePath(asset.Name));
        if (!file.Exists || file.Length != asset.Bytes || file.LinkTarget != null) return false;
        lock (verified)
        {
            if (useCache && verified.TryGetValue(asset.Name, out var record) && record.Modified == file.LastWriteTimeUtc)
                return record.Valid;
        }
        await using var input = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.Read,
            128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan);
        var hash = await SHA256.HashDataAsync(input, token).ConfigureAwait(false);
        bool valid = Convert.ToHexStringLower(hash) == asset.Sha256;
        lock (verified) verified[asset.Name] = (file.LastWriteTimeUtc, valid);
        return valid;
    }

    private async Task DownloadAsync(Asset asset, long done, IProgress<SpeechProgress>? progress,
        CancellationToken token)
    {
        string target = FilePath(asset.Name);
        string partial = target + ".partial";
        string message = $"Downloading {asset.Label}";
        progress?.Report(new(message, (double)done / DownloadBytes));

        // Keep an interrupted download and check the entire file before publishing it.
        var file = new FileInfo(partial);
        if (file.LinkTarget != null || (file.Exists && file.Length >= asset.Bytes)) File.Delete(partial);
        long offset = File.Exists(partial) ? new FileInfo(partial).Length : 0;
        using var request = new HttpRequestMessage(HttpMethod.Get, asset.Url);
        if (offset > 0) request.Headers.Range = new(offset, null);
        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token)
            .ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        if (response.StatusCode == HttpStatusCode.PartialContent)
        {
            if (response.Content.Headers.ContentRange?.From != offset)
                throw new InvalidDataException("The download could not resume. Try downloading again.");
        }
        else offset = 0;
        if (response.Content.Headers.ContentLength is long length && length != asset.Bytes - offset)
            throw CorruptDownload();

        await using (var output = new FileStream(partial, offset == 0 ? FileMode.Create : FileMode.Append,
                         FileAccess.Write, FileShare.None, 128 * 1024, FileOptions.Asynchronous))
        await using (var source = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false))
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            byte[] buffer = new byte[128 * 1024];
            long reported = 0;
            while (true)
            {
                timeout.CancelAfter(TimeSpan.FromMinutes(1));
                int read;
                try { read = await source.ReadAsync(buffer, timeout.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) when (!token.IsCancellationRequested)
                {
                    throw new TimeoutException("The model download stalled. Check your connection and try again.");
                }
                if (read == 0) break;
                offset += read;
                if (offset > asset.Bytes) throw CorruptDownload();
                await output.WriteAsync(buffer.AsMemory(0, read), token).ConfigureAwait(false);
                if (offset - reported >= 512 * 1024)
                {
                    progress?.Report(new(message, (double)(done + offset) / DownloadBytes));
                    reported = offset;
                }
            }
        }
        if (offset != asset.Bytes) throw CorruptDownload();
        await using (var input = File.OpenRead(partial))
        {
            byte[] hash = await SHA256.HashDataAsync(input, token).ConfigureAwait(false);
            if (Convert.ToHexStringLower(hash) != asset.Sha256)
            {
                await input.DisposeAsync().ConfigureAwait(false);
                File.Delete(partial);
                throw CorruptDownload();
            }
        }
        token.ThrowIfCancellationRequested();
        File.Move(partial, target, true);
        lock (verified) verified[asset.Name] = (File.GetLastWriteTimeUtc(target), true);
    }

    private static InvalidDataException CorruptDownload() =>
        new("The downloaded file did not match the expected speech model. Try downloading it again.");

    // ggml discovers plugins in its directory. Check the complete list against
    // the pinned archive on every launch, including plugins we did not install.
    public string ExtractRuntime()
    {
        Asset asset = assets[0];
        using var file = File.OpenRead(FilePath(asset.Name));
        if (Convert.ToHexStringLower(SHA256.HashData(file)) != asset.Sha256) throw CorruptDownload();
        string baseName = FilePath($"runtime-{asset.Sha256[..16]}");
        for (int attempt = 0; ; attempt++)
        {
            string target = attempt == 0 ? baseName : $"{baseName}-{attempt}";
            if (Directory.Exists(target))
            {
                if (ReadPackage(file, target, install: false)) return target;
                // Preserve anything unexpected. Only load a complete, clean copy.
                continue;
            }
            string temporary = FilePath($"runtime-{Guid.NewGuid():N}.tmp");
            if (OperatingSystem.IsWindows()) Directory.CreateDirectory(temporary);
            else Directory.CreateDirectory(temporary, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            try
            {
                if (!ReadPackage(file, temporary, install: true)) throw CorruptDownload();
                Directory.Move(temporary, target);
                return target;
            }
            finally
            {
                if (Directory.Exists(temporary)) Directory.Delete(temporary, recursive: true);
            }
        }
    }

    private static bool ReadPackage(FileStream file, string directory, bool install)
    {
        if (new DirectoryInfo(directory).LinkTarget != null) return false;
        file.Position = 0;
        using var gzip = new GZipStream(file, CompressionMode.Decompress, leaveOpen: true);
        using var archive = new TarReader(gzip);
        var expected = new HashSet<string>(StringComparer.Ordinal);
        while (archive.GetNextEntry() is { } entry)
        {
            if (entry.EntryType != TarEntryType.RegularFile || entry.DataStream is null)
                return false;
            string name = entry.Name[(entry.Name.IndexOf('/') + 1)..];
            string destination = Path.GetFullPath(name, directory);
            if (!destination.StartsWith(directory + Path.DirectorySeparatorChar, StringComparison.Ordinal) ||
                !expected.Add(destination)) return false;
            if (install)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
                using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write);
                entry.DataStream.CopyTo(output);
            }
            else
            {
                var installed = new FileInfo(destination);
                if (!installed.Exists || installed.LinkTarget != null || installed.Length != entry.Length)
                    return false;
                using var input = installed.OpenRead();
                if (!SHA256.HashData(input).AsSpan().SequenceEqual(SHA256.HashData(entry.DataStream)))
                    return false;
            }
        }
        // Dynamically loaded modules must be in the root. The only expected
        // subdirectory holds notices for third-party libraries.
        return Directory.EnumerateFiles(directory).All(expected.Contains) &&
            Directory.EnumerateDirectories(directory).All(folder =>
                Path.GetFileName(folder) == "licenses" && new DirectoryInfo(folder).LinkTarget == null);
    }
}
