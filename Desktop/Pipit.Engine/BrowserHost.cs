using System.Buffers.Binary;
using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using Pipit.Capture;

namespace Pipit.Engine;

public static class BrowserHost
{
    private const string Host = "com.pipit.sensor";
    private const string Origin = "chrome-extension://lcgklngllaakialhbekpihnjlciiijoc/";
    private const string Firefox = "sensor@pipit.app";
    private const int MaxBytes = 1024 * 1024;

    // Distinguish installations on the same computer. Both peers also check the OS-reported executable.
    private static string PipeName
    {
        get
        {
            var path = Environment.ProcessPath + Profile.DefaultDirectory;
            if (OperatingSystem.IsWindows()) path = path.ToUpperInvariant();
            return "pipit-" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(path)))[..24];
        }
    }

    public static bool IsNativeInvocation(string[] args) =>
        args.Length > 0 && (args[0] == Origin || args[0] == Origin[..^1] || (args.Length >= 2 && args[1] == Firefox &&
            Path.GetFileName(args[0]) == Host + ".json"));

    public static void Register(Profile profile, bool enable) =>
        SettingsSave.Apply(save => Register(profile, enable, save));

    internal static void Register(Profile profile, bool enable, SettingsSave save)
    {
        if (OperatingSystem.IsWindows())
        {
            RegisterWindows(profile, enable, (name, manifest, add) =>
            {
                if (OperatingSystem.IsWindows()) save.Register(name, "", manifest, add);
            }, save);
            return;
        }
        if (!OperatingSystem.IsLinux()) throw new PlatformNotSupportedException();
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (!Path.IsPathFullyQualified(home)) throw new DirectoryNotFoundException("Check your home folder.");
        foreach (var location in new[] { ".config/google-chrome/NativeMessagingHosts", ".config/chromium/NativeMessagingHosts",
                     ".config/microsoft-edge/NativeMessagingHosts", ".config/BraveSoftware/Brave-Browser/NativeMessagingHosts",
                     ".config/vivaldi/NativeMessagingHosts", ".mozilla/native-messaging-hosts" })
        {
            var file = Path.Combine(home, location, Host + ".json");
            if (enable) WriteManifest(file, location.StartsWith(".mozilla", StringComparison.Ordinal), save);
            else if (OwnsManifest(file)) save.Write(file, null);
        }
    }

    internal static void RegisterWindows(Profile profile, bool enable, Action<string, string, bool> update) =>
        SettingsSave.Apply(save => RegisterWindows(profile, enable, update, save));

    private static void RegisterWindows(Profile profile, bool enable, Action<string, string, bool> update, SettingsSave save)
    {
        foreach (bool firefox in new[] { false, true })
        {
            string file = Path.Combine(profile.DirectoryPath, firefox ? "Firefox" : "Chrome", Host + ".json");
            if (enable) WriteManifest(file, firefox, save);
            else if (!OwnsManifest(file)) continue;
            string[] browsers = firefox ? ["Mozilla"] :
                [@"Google\Chrome", "Chromium", @"Microsoft\Edge", @"BraveSoftware\Brave-Browser", "Vivaldi"];
            foreach (string browser in browsers)
                update($@"Software\{browser}\NativeMessagingHosts\{Host}", file, enable);
            if (!enable && OwnsManifest(file)) save.Write(file, null);
        }
    }

    private static void WriteManifest(string file, bool firefox, SettingsSave save)
    {
        if (File.Exists(file) && !OwnsManifest(file, firefox))
            throw new InvalidOperationException("Another program already uses this browser host.");
        save.Write(file, Manifest(firefox));
    }

    // Different portable copies share the profile. A newer registration may now
    // point at a different executable even though the manifest filename matches.
    private static bool OwnsManifest(string file, bool? replacing = null)
    {
        var info = new FileInfo(file);
        if (!info.Exists || info.Length > 16 * 1024 || info.Attributes.HasFlag(FileAttributes.ReparsePoint)) return false;
        try
        {
            using var json = JsonDocument.Parse(File.ReadAllBytes(file));
            var data = json.RootElement;
            var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
            if (data.ValueKind != JsonValueKind.Object || !data.TryGetProperty("name", out var name) ||
                name.ValueKind != JsonValueKind.String || name.GetString() != Host || !data.TryGetProperty("path", out var path) ||
                path.ValueKind != JsonValueKind.String || path.GetString() is not string executable) return false;
            if (string.Equals(executable, Environment.ProcessPath, comparison)) return true;
            if (replacing is not bool firefox || !Path.IsPathFullyQualified(executable)) return false;
            return string.Equals(Path.GetFileName(executable), OperatingSystem.IsWindows() ? "Pipit.exe" : "Pipit", comparison) &&
                data.TryGetProperty("type", out var type) && type.ValueKind == JsonValueKind.String && type.GetString() == "stdio" &&
                data.TryGetProperty(firefox ? "allowed_extensions" : "allowed_origins", out var allowed) &&
                allowed.ValueKind == JsonValueKind.Array && allowed.GetArrayLength() == 1 && allowed[0].ValueKind == JsonValueKind.String &&
                allowed[0].GetString() == (firefox ? Firefox : Origin);
        }
        catch (JsonException) { return false; }
    }

    private static byte[] Manifest(bool firefox)
    {
        var path = Environment.ProcessPath ?? throw new InvalidOperationException();
        const string description = "Pipit meeting detection";
        return firefox
            ? JsonSerializer.SerializeToUtf8Bytes(new { name = Host, description, path, type = "stdio", allowed_extensions = new[] { Firefox } })
            : JsonSerializer.SerializeToUtf8Bytes(new { name = Host, description, path, type = "stdio", allowed_origins = new[] { Origin } });
    }

    private static bool TransportError(Exception ex) => ex is IOException or TimeoutException or OperationCanceledException
        or JsonException or InvalidDataException or UnauthorizedAccessException or Win32Exception or ArgumentException
        or InvalidOperationException;

    public static async Task<int> RelayAsync()
    {
        using var input = Console.OpenStandardInput();
        using var output = Console.OpenStandardOutput();
        using var stopped = new CancellationTokenSource();
        Process? desktop = null;
        try { return await RelayAsync(input, output, Forward, TimeSpan.FromMinutes(1), stopped.Token); }
        finally { desktop?.Dispose(); }

        async Task<bool> Forward(byte[] bytes, CancellationToken ct)
        {
            using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.InOut,
                PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            await client.ConnectAsync(1500, ct);
            if (TrustedPeer(client, server: true) is not int pid) throw new IOException();
            if (desktop == null)
            {
                // The browser can leave stdin open indefinitely. Release the executable
                // when the app quits so an idle extension cannot block an update.
                desktop = Process.GetProcessById(pid);
                desktop.Exited += (_, _) =>
                {
                    try { stopped.Cancel(); }
                    catch (ObjectDisposedException) { /* The browser disconnected at the same time. */ }
                };
                desktop.EnableRaisingEvents = true;
            }
            if (desktop.Id != pid || desktop.HasExited) throw new IOException();
            await WriteFrame(client, bytes, ct);
            var reply = new byte[1];
            await client.ReadExactlyAsync(reply, ct);
            return reply[0] == 1;
        }
    }

    internal static async Task<int> RelayAsync(Stream input, Stream output,
        Func<byte[], CancellationToken, Task<bool>> forward, TimeSpan idle, CancellationToken stopped)
    {
        try
        {
            bool ready = false;
            while (true)
            {
                // A Windows console stream can block inside its read even after
                // cancellation. Leave that read on a worker until the process ends.
                var read = Task.Run(() => ReadFrame(input, stopped), stopped);
                byte[] bytes;
                while (true)
                {
                    try
                    {
                        bytes = await read.WaitAsync(ready ? idle : TimeSpan.FromSeconds(10), stopped);
                        break;
                    }
                    catch (TimeoutException) when (ready && !read.IsCompleted)
                    {
                        // Chromium and Firefox send a single hello for the lifetime
                        // of their native port. Never replay the previous meeting.
                        using var pingTimeout = CancellationTokenSource.CreateLinkedTokenSource(stopped);
                        pingTimeout.CancelAfter(TimeSpan.FromSeconds(4));
                        var ping = JsonSerializer.SerializeToUtf8Bytes(new
                        {
                            type = "hello",
                            protocol = 2,
                            sentAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
                        });
                        if (!await forward(ping, pingTimeout.Token)) return 1;
                    }
                }
                using var message = JsonDocument.Parse(bytes);
                bool hello = message.RootElement.TryGetProperty("type", out var type) && type.GetString() == "hello";
                if (!ready && !hello) return 1;
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stopped);
                timeout.CancelAfter(TimeSpan.FromSeconds(4));
                bool connected = await forward(bytes, timeout.Token);
                if (hello)
                {
                    await WriteFrame(output, JsonSerializer.SerializeToUtf8Bytes(new { type = "ack", connected }), timeout.Token);
                    if (!connected) return 1;
                    ready = true;
                }
            }
        }
        catch (OperationCanceledException) when (stopped.IsCancellationRequested) { return 0; }
        catch (EndOfStreamException) { return 0; }
        catch (Exception ex) when (TransportError(ex)) { return 1; }
    }

    public static async Task ListenAsync(BrowserSignals receiver, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                using var pipe = new NamedPipeServerStream(PipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                await pipe.WaitForConnectionAsync(ct).ConfigureAwait(false);
                if (TrustedPeer(pipe, server: false) is not int pid || CallDetector.BrowserForHost(pid) is not { } browser)
                    continue;
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeout.CancelAfter(TimeSpan.FromSeconds(2));
                var bytes = await ReadFrame(pipe, timeout.Token);
                var message = JsonSerializer.Deserialize<SensorEvent>(bytes, JsonSerializerOptions.Web);
                bool accepted = message != null && receiver.Observe(browser, message, DateTimeOffset.UtcNow);
                await pipe.WriteAsync(new byte[] { accepted ? (byte)1 : (byte)0 }, timeout.Token);
            }
            catch (Exception ex) when (TransportError(ex))
            {
                if (!ct.IsCancellationRequested) await Task.Delay(150, CancellationToken.None);
            }
        }
    }

    public static async Task<byte[]> ReadFrame(Stream input, CancellationToken ct)
    {
        byte[] header = new byte[4];
        await input.ReadExactlyAsync(header, ct);
        int count = BinaryPrimitives.ReadInt32LittleEndian(header);
        if (count is < 1 or > MaxBytes) throw new InvalidDataException();
        var body = new byte[count];
        await input.ReadExactlyAsync(body, ct);
        return body;
    }

    private static async Task WriteFrame(Stream output, byte[] body, CancellationToken ct)
    {
        byte[] header = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(header, body.Length);
        await output.WriteAsync(header, ct);
        await output.WriteAsync(body, ct);
        await output.FlushAsync(ct);
    }

    private static int? TrustedPeer(PipeStream pipe, bool server)
    {
        var handle = pipe.SafePipeHandle;
        int pid;
        if (OperatingSystem.IsWindows())
        {
            if (!(server ? GetNamedPipeServerProcessId(handle, out pid) : GetNamedPipeClientProcessId(handle, out pid)))
                return null;
        }
        else if (OperatingSystem.IsLinux())
        {
            uint size = 12;
            if (getsockopt(handle, 1, 17, out var identity, ref size) != 0 || size != 12) return null;
            pid = identity.Process;
        }
        else return null;
        using var peer = Process.GetProcessById(pid);
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (peer.MainModule?.FileName is not string executable || !string.Equals(executable, Environment.ProcessPath, comparison))
            return null;
        // A framework-dependent DLL run with the shared dotnet host has no private executable identity.
        return Path.GetFileNameWithoutExtension(executable).Equals("dotnet", StringComparison.OrdinalIgnoreCase) ? null : pid;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PeerIdentity { public int Process, User, Group; }
    [DllImport("kernel32.dll")] private static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out int pid);
    [DllImport("kernel32.dll")] private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out int pid);
    [DllImport("libc")] private static extern int getsockopt(SafePipeHandle fd, int level, int name, out PeerIdentity identity, ref uint size);
}
