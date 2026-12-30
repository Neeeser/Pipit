namespace Pipit.Capture;

public enum CaptureMode { MicrophoneOnly, Application, AllApplications }

public sealed record CaptureRequest(string Directory, CaptureMode Mode, int? ProcessId = null,
    DateTime? ProcessStartedUtc = null);

public sealed record AudioApplication(string Name, int ProcessId, DateTime StartedUtc);

public sealed record CaptureStatus(TimeSpan Duration, float MicrophoneLevel, float SystemLevel,
    string? Warning = null, bool Failed = false, bool Paused = false)
{
    /// The selected process exited. Both inputs have stopped, and the recording can be saved.
    public bool TargetClosed { get; init; }
}

public sealed record ActiveCall(string Provider, string AppName, int ProcessId, bool IsBrowser,
    string? WindowTitle = null)
{
    public DateTime? ProcessStartedUtc { get; init; }
}

public static partial class CallDetector
{
    /// A browser using its microphone might be dictating. Confirm with the extension before auto-start.
    public static partial Task<IReadOnlyList<ActiveCall>> ScanAsync(CancellationToken cancellationToken = default);

    /// Manual selection includes any application playing audio. No meeting or microphone evidence is required.
    public static partial Task<IReadOnlyList<AudioApplication>> OutputApplicationsAsync(CancellationToken cancellationToken = default);

    /// Resolves an authenticated native host's browser to the process that owns its audio helpers.
    public static partial ActiveCall? BrowserForHost(int hostProcessId);

    /// Reject stale browser events if the browser exited and its process ID was reassigned.
    public static partial bool IsCurrentBrowser(ActiveCall app);
}

public sealed partial class AudioRecorder : IAsyncDisposable
{
    /// Writes 16 kHz, mono, signed 16-bit PCM to mic.wav and, for calls, system.wav.
    /// Each file can be read during capture with FileShare.ReadWrite.
    public static partial Task<AudioRecorder> StartAsync(CaptureRequest request, CancellationToken cancellationToken = default);

    /// Holds up to 15 seconds in memory. Stopping before commit discards the audio without writing files.
    public static partial Task<AudioRecorder> ArmAsync(CaptureRequest request, CancellationToken cancellationToken = default);
    public partial Task CommitAsync(string? directory = null);

    /// Levels are linear peaks from zero to one.
    public partial CaptureStatus Status { get; }
    public partial Task PauseAsync();
    public partial Task ResumeAsync();
    public partial Task StopAsync();
    public partial ValueTask DisposeAsync();

    /// Fixes the lengths of interrupted WAVs. Call after an unclean exit, before processing the meeting.
    public static partial void Recover(string directory);
}
