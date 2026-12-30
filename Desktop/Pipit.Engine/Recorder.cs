using System.Text;
using System.Text.Json;
using Pipit.Archive;
using Pipit.Capture;

namespace Pipit.Engine;

public sealed record Bookmark(double Seconds, string Label);

/// The desktop dispatcher owns the session. Audio callbacks and file processing run on their own queues.
public sealed class Recorder(MeetingArchive archive, Profile profile, BrowserSignals browser,
    Func<Preferences> settings, Action<string, Preferences> enqueue, RecordingDevices? hardware = null) : IAsyncDisposable
{
    private readonly RecordingDevices devices = hardware ?? new();
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly CancellationTokenSource shutdown = new();
    private readonly CallPolicy policy = new();
    private readonly List<SpeakerObservation> speakers = [];
    private readonly List<Bookmark> bookmarks = [];
    private readonly HashSet<string> roster = new(StringComparer.OrdinalIgnoreCase);
    private Detected? automatic;
    private string? armingCall;
    private CaptureRequest? selectedApp, stoppedApp;
    private Detected? checking;
    private Preferences? atStart;
    private (string Key, string Id, DateTimeOffset At)? recent;
    private AudioRecorder? engine;
    private IDisposable? recordingHold;
    private DateTimeOffset retryAfter;
    private long generation;

    public Meeting? Current { get; private set; }
    public CaptureStatus? Status => engine?.Status;
    public bool Running => Current != null;
    public bool Starting { get; private set; }
    public bool PausedDetection { get; set; }
    public bool OtherAudio { get; private set; }
    public event Action<Meeting>? Started;
    public event Action<Meeting>? Stopped;
    public event Action<string>? Warning;

    public async Task StartAsync(CaptureMode mode, int? processId = null, string title = "", DateTime? processStartedUtc = null)
    {
        long version = ++generation;
        await gate.WaitAsync(shutdown.Token);
        try
        {
            if (version != generation) return;
            if (Running) throw new InvalidOperationException("Stop the current recording first.");
            Starting = true;
            var started = devices.Now.ToLocalTime();
            var options = settings();
            var request = new CaptureRequest(profile.Staging, mode, processId, processStartedUtc);
            selectedApp = mode == CaptureMode.Application ? request : null;
            var recorder = await devices.Arm(request, shutdown.Token);
            if (version != generation)
            {
                await recorder.DisposeAsync();
                return;
            }
            await CommitAsync(recorder, started, title.Trim(), mode == CaptureMode.MicrophoneOnly ? "in_person" : "manual", null, options);
        }
        finally
        {
            if (!Running) selectedApp = null;
            Starting = false;
            gate.Release();
        }
    }

    private async Task CommitAsync(AudioRecorder recorder, DateTimeOffset started, string title, string source, Detected? call, Preferences options)
    {
        Meeting? meeting = null;
        try
        {
            shutdown.Token.ThrowIfCancellationRequested();
            (meeting, recordingHold) = archive.BeginRecording(title, source, started, call?.Names);
            await recorder.CommitAsync(archive.CheckedPath(meeting.AudioDirectory));
            if (call is { App.IsBrowser: true } && !call.Key.EndsWith('/') && recent is { } prior && call.Key == prior.Key &&
                started - prior.At < TimeSpan.FromMinutes(2))
                Profile.Replace(archive.CheckedPath(Path.Combine(meeting.Directory, "raw", MeetingProcessor.Rejoin)), Encoding.UTF8.GetBytes(prior.Id));
        }
        catch
        {
            try
            {
                await recorder.DisposeAsync();
                if (meeting != null) archive.SetState(meeting, "failed", error: "Recording stopped before the audio could be saved.");
            }
            finally { recordingHold?.Dispose(); recordingHold = null; }
            throw;
        }
        engine = recorder;
        automatic = call;
        atStart = options;
        Current = meeting;
        policy.Reset();
        recent = null;
        speakers.Clear();
        bookmarks.Clear();
        roster.Clear();
        Observe(call);
        Started?.Invoke(meeting);
    }

    private void Observe(Detected? call)
    {
        OtherAudio = call?.OtherAudio ?? false;
        if (call is null || engine is null || engine.Status.Paused) return;
        roster.UnionWith(call.Names);
        double seconds = engine.Status.Duration.TotalSeconds;
        if (speakers.Count == 0 || speakers[^1].Speaker != call.ActiveSpeaker || seconds - speakers[^1].Seconds >= 3)
            speakers.Add(new(seconds, call.ActiveSpeaker));
    }

    private bool Allowed(Preferences prefs, Detected call) =>
        prefs.SetupComplete && prefs.Automatic && !PausedDetection && prefs.EnabledApps.Contains(call.App.Provider) &&
        (!call.App.IsBrowser || prefs.BrowserDetection);

    private async Task CheckAutomaticCallAsync(Detected call)
    {
        if (!Allowed(settings(), call))
        {
            await EndAsync(true);
            return;
        }
        if (ReferenceEquals(checking, call)) return;
        long version = generation;
        Detected? match = null;
        bool scanFailed = false;
        try
        {
            // A failed system audio query must not hide a browser's end-of-call signal.
            if (call.App.IsBrowser)
                match = browser.Current(devices.Now).FirstOrDefault(c => c.Key == call.Key && devices.IsCurrentBrowser(c.App));
            else
            {
                // Stop and Pause must cut the audio at the button press, even
                // when a device query is waiting on the operating system.
                checking = call;
                gate.Release();
                try
                {
                    match = (await devices.Calls(shutdown.Token)).Where(c => !c.IsBrowser)
                        .Select(Detected.Native).FirstOrDefault(c => c.Key == call.Key);
                }
                finally
                {
                    await gate.WaitAsync();
                    if (ReferenceEquals(checking, call)) checking = null;
                }
            }
        }
        catch (Exception error) when (!shutdown.IsCancellationRequested)
        {
            // A temporary failure gets the same grace period as a missing call.
            // Repeated errors cannot leave the microphone recording indefinitely.
            Diagnostics.Record(profile, "detect", error);
            scanFailed = true;
        }
        if (version != generation || !ReferenceEquals(automatic, call) || shutdown.IsCancellationRequested) return;
        if (!Allowed(settings(), call))
        {
            await EndAsync(true);
            return;
        }
        Observe(match);
        if (!policy.ShouldEnd(match != null, devices.Now)) return;
        await EndAsync(scanFailed);
        if (scanFailed)
            Warning?.Invoke("Pipit stopped recording because it couldn’t confirm the call was still active. Start a new recording if the call continues.");
    }

    public async Task TickAsync()
    {
        if (shutdown.IsCancellationRequested || !gate.Wait(0)) return;
        try
        {
            var now = devices.Now;
            if (engine?.Status.Failed == true)
            {
                Warning?.Invoke("Pipit lost access to the recording folder. Check the drive and available space.");
                await EndAsync(true);
                return;
            }
            if (engine?.Status.TargetClosed == true)
            {
                await EndAsync(false);
                return;
            }
            if (automatic != null)
            {
                await CheckAutomaticCallAsync(automatic);
                return;
            }
            var prefs = settings();
            if (Running || !prefs.SetupComplete || !prefs.Automatic || PausedDetection || now < retryAfter) return;

            var version = generation;
            var native = await devices.Calls(shutdown.Token);
            if (version != generation || shutdown.IsCancellationRequested || PausedDetection || settings() != prefs) return;
            now = devices.Now;
            var signals = prefs.BrowserDetection ? browser.Current(now).Where(c => devices.IsCurrentBrowser(c.App)).ToList() : [];
            signals.AddRange(native.Where(c => !c.IsBrowser).Select(Detected.Native));
            // The first successful scan after a manual stop can be delayed by
            // an audio service outage. Remember the chosen process until then.
            if (stoppedApp is { } stopped)
            {
                foreach (var signal in signals.Where(s => s.App.ProcessId == stopped.ProcessId &&
                    (stopped.ProcessStartedUtc == null || s.App.ProcessStartedUtc == stopped.ProcessStartedUtc)))
                    policy.Suppress(signal.Key);
                stoppedApp = null;
            }
            var next = policy.Candidate(signals.Where(c => Allowed(prefs, c)).ToList(), now);
            if (next == null) return;
            armingCall = next.Key;
            Starting = true;
            var started = devices.Now.ToLocalTime();
            var recorder = await devices.Arm(
                new CaptureRequest(profile.Staging, CaptureMode.Application, next.App.ProcessId, next.App.ProcessStartedUtc), shutdown.Token);
            bool adopted = false;
            try
            {
                if (version != generation || !Allowed(settings(), next)) return;
                // An input briefly activated by the meeting app's device settings must leave no files.
                if (!next.App.IsBrowser) await Task.Delay(1000, shutdown.Token);
                bool confirmed = next.App.IsBrowser
                    ? browser.Current(devices.Now).Any(s => s.Key == next.Key && !s.Reconnecting && devices.IsCurrentBrowser(s.App))
                    : (await devices.Calls(shutdown.Token)).Any(c => c.ProcessId == next.App.ProcessId && c.Provider == next.App.Provider);
                if (!confirmed || version != generation || !Allowed(settings(), next) || settings() != prefs) return;
                adopted = true;
                await CommitAsync(recorder, started, next.Title ?? next.App.AppName, next.Source, next, prefs);
            }
            finally { if (!adopted) await recorder.DisposeAsync(); }
        }
        catch (OperationCanceledException) when (shutdown.IsCancellationRequested) { }
        catch (Exception ex)
        {
            Diagnostics.Record(profile, Starting ? "capture" : "detect", ex);
            if (devices.Now >= retryAfter)
            {
                Warning?.Invoke(Starting ? "Pipit couldn’t start recording. Check microphone access and the call’s audio device."
                    : "Pipit couldn’t check the call. You can still start and stop a recording yourself.");
                retryAfter = devices.Now.AddSeconds(15);
            }
        }
        finally { armingCall = null; Starting = false; gate.Release(); }
    }

    public async Task PauseOrResumeAsync()
    {
        await gate.WaitAsync(shutdown.Token);
        try
        {
            if (engine == null) return;
            if (engine.Status.Paused) await engine.ResumeAsync();
            else await engine.PauseAsync();
        }
        finally { gate.Release(); }
    }

    public void Mark(string label)
    {
        if (engine == null || Current == null) return;
        bookmarks.Add(new(engine.Status.Duration.TotalSeconds, label));
        Profile.Replace(archive.CheckedPath(Path.Combine(Current.Directory, "raw", "desktop.markers.json")),
            JsonSerializer.SerializeToUtf8Bytes(bookmarks, JsonSerializerOptions.Web));
    }

    public async Task StopAsync()
    {
        generation++;
        var pending = armingCall;
        var selected = selectedApp;
        await gate.WaitAsync();
        try
        {
            if (pending != null) policy.Suppress(pending);
            if (selected != null && settings().Automatic) stoppedApp = selected;
            await EndAsync(true);
        }
        finally { gate.Release(); }
    }

    private async Task EndAsync(bool manual)
    {
        var meeting = Current;
        if (engine == null || meeting == null) return;
        var recorder = engine;
        if (manual && settings().Automatic) policy.SuppressCurrent(devices.Now);
        if (automatic != null)
        {
            if (manual) policy.Suppress(automatic.Key);
            else recent = (automatic.Key, meeting.Id, devices.Now.ToLocalTime());
        }
        try
        {
            await recorder.StopAsync();
            if (roster.Count > 0) meeting = archive.SetParticipants(meeting, roster);
            if (speakers.Count > 0)
                Profile.Replace(archive.CheckedPath(Path.Combine(meeting.Directory, "raw", "desktop.speakers.json")),
                    JsonSerializer.SerializeToUtf8Bytes(speakers));
            meeting = archive.SetState(meeting, "audio_safe", recorder.Status.Duration.TotalSeconds);
        }
        finally
        {
            engine = null;
            Current = null;
            automatic = null;
            selectedApp = null;
            OtherAudio = false;
            var initial = atStart ?? new Preferences();
            atStart = null;
            recordingHold?.Dispose();
            recordingHold = null;
            enqueue(meeting.Id, initial);
            Stopped?.Invoke(meeting);
        }
    }

    public async ValueTask DisposeAsync()
    {
        shutdown.Cancel();
        try { await StopAsync(); }
        finally { shutdown.Dispose(); }
    }
}
