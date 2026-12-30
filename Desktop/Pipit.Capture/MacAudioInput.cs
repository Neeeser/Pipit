using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Pipit.Capture;

[SupportedOSPlatform("macos15.0")]
internal sealed class MacAudioInputFactory : IAudioInputFactory
{
    private const string Library = "libPipitMacCapture.dylib";
    private const string BundleRequired = "Open Pipit Desktop.app to give Pipit permission to record.";
    private const string MicPermission =
        "Allow Pipit Desktop to use the microphone in System Settings > Privacy & Security > Microphone.";

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void PacketCallback(nint buffer, int count, long age, int gap);

    [DllImport(Library, EntryPoint = "pipit_mac_prepare")]
    private static extern int Prepare(int includeSystem);

    [DllImport(Library, EntryPoint = "pipit_mac_open")]
    private static extern nint Open(int input, PacketCallback callback);

    [DllImport(Library, EntryPoint = "pipit_mac_running")]
    private static extern int IsRunning(nint handle);

    [DllImport(Library, EntryPoint = "pipit_mac_close")]
    private static extern void Close(nint handle);

    private MacAudioInputFactory() { }

    public static MacAudioInputFactory Create(CaptureRequest request)
    {
        // Never expand a request for one application to every sound on the Mac.
        if (request.Mode == CaptureMode.Application)
            throw new PlatformNotSupportedException(
                "Pipit Desktop on Mac can record the microphone alone or include sound from all apps.");
        if (!File.Exists(Path.Combine(AppContext.BaseDirectory, Library)))
            throw new PlatformNotSupportedException(BundleRequired);
        return Prepare(request.Mode == CaptureMode.AllApplications ? 1 : 0) switch
        {
            0 => new MacAudioInputFactory(),
            1 => throw new PlatformNotSupportedException(BundleRequired),
            _ => throw new UnauthorizedAccessException(MicPermission)
        };
    }

    public async Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken cancellationToken)
    {
        var opening = Task.Run(() => new Input(kind, receive), cancellationToken);
        try { return await opening.WaitAsync(cancellationToken).ConfigureAwait(false); }
        catch (OperationCanceledException)
        {
            // A permission prompt can outlive the recording. Close a late
            // handle as soon as the operating system returns it.
            _ = CloseLateAsync(opening);
            throw;
        }
    }

    private static async Task CloseLateAsync(Task<Input> opening)
    {
        try { await (await opening.ConfigureAwait(false)).DisposeAsync().ConfigureAwait(false); }
        catch (Exception) { /* The cancelled input failed to open. */ }
    }

    internal static PacketCallback Receiver(InputKind kind, Action<AudioPacket> receive) =>
        (buffer, count, age, gap) =>
        {
            long now = RecordingClock.Now;
            if (buffer == 0 || count <= 0) return;
            var samples = new short[count];
            Marshal.Copy(buffer, samples, 0, samples.Length);
            receive(new AudioPacket(kind, RecordingClock.FirstFrame(now - age, now, count), samples, gap != 0));
        };

    private sealed class Input : IAudioInput
    {
        private readonly Lock gate = new();
        private readonly PacketCallback callback;
        private nint handle;

        public Input(InputKind kind, Action<AudioPacket> receive)
        {
            callback = Receiver(kind, receive);
            handle = Open(kind == InputKind.Microphone ? 0 : 1, callback);
            if (handle == 0)
                throw new IOException(kind == InputKind.Microphone
                    ? $"Pipit couldn’t open your microphone. Check your input device. {MicPermission}"
                    : "Pipit couldn’t open system audio. Start the call and allow Pipit Desktop in System Settings > Privacy & Security > Screen & System Audio Recording, or record the microphone only.");
        }

        public bool Running
        {
            get { lock (gate) return handle != 0 && IsRunning(handle) != 0; }
        }

        public ValueTask DisposeAsync() => new(Task.Run(() =>
        {
            lock (gate)
            {
                if (handle == 0) return;
                Close(handle);
                handle = 0;
                GC.KeepAlive(callback);
            }
        }));
    }
}
