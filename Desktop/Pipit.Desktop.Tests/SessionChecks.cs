using Pipit.Archive;
using Pipit.Capture;
using Pipit.Engine;

internal sealed class SyntheticDevices : RecordingDevices, IAudioInputFactory
{
    internal sealed class Channel(InputKind kind, Action<AudioPacket> receive) : IAudioInput
    {
        public bool Running { get; private set; } = true;
        public void Send(long at)
        {
            if (Running) receive(new(kind, at, Enumerable.Repeat((short)1000, 1600).ToArray()));
        }
        public ValueTask DisposeAsync() { Running = false; return ValueTask.CompletedTask; }
    }

    private long ticks = TimeSpan.TicksPerDay;
    private readonly List<Channel> open = [];
    public int Active => open.Count(s => s.Running);
    public int Starts { get; private set; }
    public bool Deny { get; set; }
    public bool TargetClosed { get; set; }
    public bool ScanFailed { get; set; }
    public TaskCompletionSource<IReadOnlyList<ActiveCall>>? PendingScan { get; set; }
    public Action? AfterScan { get; set; }
    public Action? AfterArm { get; set; }
    public List<ActiveCall> CallsNow { get; } = [];
    public override DateTimeOffset Now => DateTimeOffset.UnixEpoch.AddYears(60).AddTicks(ticks);
    public override Task<IReadOnlyList<ActiveCall>> Calls(CancellationToken token)
    {
        if (ScanFailed) return Task.FromException<IReadOnlyList<ActiveCall>>(new IOException("Scan failed."));
        if (PendingScan != null) return PendingScan.Task.WaitAsync(token);
        AfterScan?.Invoke();
        return Task.FromResult<IReadOnlyList<ActiveCall>>(CallsNow.ToList());
    }
    public override Task<IReadOnlyList<AudioApplication>> Outputs(CancellationToken token) =>
        Task.FromResult<IReadOnlyList<AudioApplication>>([]);
    public override bool IsCurrentBrowser(ActiveCall browser) => true;
    public override async Task<AudioRecorder> Arm(CaptureRequest request, CancellationToken token)
    {
        Starts++;
        var result = await AudioRecorder.StartWithInputsAsync(request, true, this, () => Interlocked.Read(ref ticks), token);
        AfterArm?.Invoke();
        return result;
    }

    public Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (Deny) throw new UnauthorizedAccessException();
        var channel = new Channel(kind, receive);
        open.Add(channel);
        return Task.FromResult<IAudioInput>(channel);
    }

    public void Advance(int milliseconds)
    {
        for (int i = 0; i < milliseconds / 100; i++)
        {
            foreach (var channel in open.Where(c => c.Running)) channel.Send(ticks);
            Interlocked.Add(ref ticks, TimeSpan.TicksPerMillisecond * 100);
        }
    }
}

internal static class SessionChecks
{
    private static void BrowserState(SyntheticDevices devices, BrowserSignals signals, bool ended = false)
    {
        var app = new ActiveCall("browser", "Browser", 742, true);
        var message = new SensorEvent("state", devices.Now.ToUnixTimeMilliseconds(), 1,
            ended ? "ended" : "in_call", "meet", Url: "https://meet.google.com/abc-abcd-abc");
        if (!signals.Observe(app, message, devices.Now)) throw new Exception("Browser signal was rejected.");
    }

    internal static async Task BrowserStop(string root)
    {
        var prefs = new Preferences { SetupComplete = true, Automatic = true, BrowserDetection = true };
        var signals = new BrowserSignals();
        var devices = new SyntheticDevices();
        var saved = new List<string>();
        await using var recorder = new Recorder(new(root), new(root), signals, () => prefs, (id, _) => saved.Add(id), devices);
        BrowserState(devices, signals);
        await recorder.TickAsync();
        if (!recorder.Running) throw new Exception("Browser call did not start.");
        devices.Advance(1000);
        devices.ScanFailed = true;
        BrowserState(devices, signals, ended: true);
        await recorder.TickAsync();
        devices.Advance(8500);
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || saved.Count != 1)
            throw new Exception("An unrelated device scan error kept recording after the browser call ended.");
    }

    internal static async Task NativeStop(string root)
    {
        var prefs = new Preferences { SetupComplete = true, Automatic = true };
        var devices = new SyntheticDevices();
        devices.CallsNow.Add(new("zoom", "Zoom", 742, false));
        var saved = new List<string>();
        var warnings = new List<string>();
        await using var recorder = new Recorder(new(root), new(root), new(), () => prefs, (id, _) => saved.Add(id), devices);
        recorder.Warning += warnings.Add;
        await recorder.TickAsync();
        if (!recorder.Running) throw new Exception("Native call did not start.");
        devices.ScanFailed = true;
        await recorder.TickAsync();
        devices.Advance(6500);
        await recorder.TickAsync();
        if (!recorder.Running) throw new Exception("A brief scan failure ended the call.");
        devices.ScanFailed = false;
        await recorder.TickAsync();
        devices.Advance(2000);
        devices.ScanFailed = true;
        await recorder.TickAsync();
        if (!recorder.Running) throw new Exception("A successful scan did not reset the grace period.");
        warnings.Clear();
        devices.Advance(8500);
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || saved.Count != 1 || warnings.Count == 0)
            throw new Exception("Repeated scan failures did not stop recording with a warning.");
    }

    internal static async Task DetectionSettings(string root)
    {
        var prefs = new Preferences { SetupComplete = true, Automatic = true, BrowserDetection = true };
        var signals = new BrowserSignals();
        var devices = new SyntheticDevices();
        var archive = new MeetingArchive(root);
        await using var recorder = new Recorder(archive, new(root), signals, () => prefs, (_, _) => { }, devices);
        devices.CallsNow.Add(new("zoom", "Zoom", 742, false));
        devices.AfterScan = () => prefs = prefs with { Automatic = false };
        await recorder.TickAsync();
        if (devices.Starts != 0) throw new Exception("Pipit opened the microphone after automatic recording was disabled.");
        devices.CallsNow.Clear();
        devices.AfterScan = null;
        prefs = prefs with { Automatic = true };
        BrowserState(devices, signals);
        devices.AfterArm = () => prefs = prefs with { BrowserDetection = false };
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || archive.List().Count != 0)
            throw new Exception("Revoking browser access while arming left a recording.");
        devices.AfterArm = null;
        prefs = prefs with { BrowserDetection = true };
        devices.Deny = true;
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || archive.List().Count != 0)
            throw new Exception("Denied device access left a recording.");
    }

    internal static async Task AutomaticConsent(string root)
    {
        foreach (var change in new[] { "automatic", "app", "browser", "pause" })
        {
            var prefs = new Preferences { SetupComplete = true, Automatic = true, BrowserDetection = true };
            var devices = new SyntheticDevices();
            var signals = new BrowserSignals();
            int saved = 0;
            await using var recorder = new Recorder(new(root), new(root), signals, () => prefs, (_, _) => saved++, devices);
            BrowserState(devices, signals);
            await recorder.TickAsync();
            if (!recorder.Running) throw new Exception("No automatic call to stop.");
            devices.Advance(1000);
            if (change == "automatic") prefs = prefs with { Automatic = false };
            if (change == "app") prefs = prefs with { EnabledApps = [] };
            if (change == "browser") prefs = prefs with { BrowserDetection = false };
            if (change == "pause") recorder.PausedDetection = true;
            await recorder.TickAsync();
            if (recorder.Running || devices.Active != 0 || saved != 1)
                throw new Exception($"An automatic recording continued after a settings change ({change}).");
            await recorder.StartAsync(CaptureMode.MicrophoneOnly);
            devices.Advance(1000);
            await recorder.TickAsync();
            if (!recorder.Running) throw new Exception("An automatic setting stopped a manual recording.");
        }
    }

    internal static async Task StopWhileArming(string root)
    {
        var prefs = new Preferences { SetupComplete = true, Automatic = true, BrowserDetection = true };
        var signals = new BrowserSignals();
        var devices = new SyntheticDevices();
        var archive = new MeetingArchive(root);
        await using var recorder = new Recorder(archive, new(root), signals, () => prefs, (_, _) => { }, devices);
        Task? stopping = null;
        devices.AfterArm = () => stopping = recorder.StopAsync();
        BrowserState(devices, signals);
        await recorder.TickAsync();
        await (stopping ?? throw new Exception("No recording to stop."));
        devices.AfterArm = null;
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || devices.Starts != 1 || archive.List().Count != 0)
            throw new Exception("A manual stop while arming restarted the same call.");
    }

    internal static async Task StopDuringManualStart(string root)
    {
        var devices = new SyntheticDevices();
        var archive = new MeetingArchive(root);
        var prefs = new Preferences { SetupComplete = true, Automatic = true };
        await using var recorder = new Recorder(archive, new(root), new(), () => prefs, (_, _) => { }, devices);
        Task? stopping = null;
        devices.AfterArm = () => stopping = recorder.StopAsync();
        await recorder.StartAsync(CaptureMode.MicrophoneOnly);
        await (stopping ?? throw new Exception("No manual recording to stop."));
        if (devices.Active != 0 || archive.List().Count != 0)
            throw new Exception("A cancelled manual start left a recording on disk.");
    }

    internal static async Task DelayedStop(string root)
    {
        var devices = new SyntheticDevices();
        var prefs = new Preferences { SetupComplete = true, Automatic = true };
        await using var recorder = new Recorder(new(root), new(root), new(), () => prefs, (_, _) => { }, devices);
        var call = new ActiveCall("zoom", "Zoom", 742, false);
        devices.CallsNow.Add(call);
        await recorder.StartAsync(CaptureMode.Application, call.ProcessId);
        devices.Advance(1000);
        await recorder.StopAsync();
        devices.ScanFailed = true;
        await recorder.TickAsync();
        devices.Advance(16000);
        devices.ScanFailed = false;
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0)
            throw new Exception("A slow scan restarted the call after an explicit stop.");
        devices.CallsNow.Clear();
        devices.CallsNow.Add(new("teams", "Teams", 955, false));
        await recorder.TickAsync();
        if (!recorder.Running) throw new Exception("Stopping one app blocked another app’s new call.");
    }

    internal static async Task StopDuringScan(string root, bool pause)
    {
        var devices = new SyntheticDevices();
        var prefs = new Preferences { SetupComplete = true, Automatic = true };
        var archive = new MeetingArchive(root);
        var saved = new List<string>();
        await using var recorder = new Recorder(archive, new(root), new(), () => prefs, (id, _) => saved.Add(id), devices);
        devices.CallsNow.Add(new("zoom", "Zoom", 742, false));
        await recorder.TickAsync();
        devices.Advance(1000);
        devices.PendingScan = new(TaskCreationOptions.RunContinuationsAsynchronously);
        var scan = recorder.TickAsync();
        if (scan.IsCompleted) throw new Exception("The test scan did not start.");
        var action = pause ? recorder.PauseOrResumeAsync() : recorder.StopAsync();
        devices.Advance(1300);
        devices.PendingScan.SetResult(devices.CallsNow);
        await Task.WhenAll(action, scan);
        if (devices.Active != 0 || recorder.Running != pause) throw new Exception("The input devices stayed open.");
        if (pause) await recorder.StopAsync();
        var seconds = archive.Get(saved.Single()).DurationSeconds;
        if (Math.Abs(seconds - 1) > .05)
            throw new Exception($"A pending scan recorded {seconds:F2} seconds after a one-second call.");
    }

    public static async Task Run(string root)
    {
        var archive = new MeetingArchive(root);
        var profile = new Profile(root);
        var settings = new Preferences { SetupComplete = true, Automatic = true };
        var devices = new SyntheticDevices();
        var signals = new BrowserSignals();
        var saved = new List<string>();
        await using var recorder = new Recorder(archive, profile, signals, () => settings, (id, _) => saved.Add(id), devices);
        var call = new ActiveCall("zoom", "Zoom", 742, false);
        devices.CallsNow.Add(call);
        devices.AfterArm = () => devices.CallsNow.Clear();
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || archive.List().Count > 0)
            throw new Exception("A call ending during startup was recorded.");
        devices.AfterArm = null;
        devices.CallsNow.Add(call);
        await recorder.StartAsync(CaptureMode.Application, call.ProcessId);
        devices.Advance(1400);
        if (archive.Interrupted().Any(m => m.Id == recorder.Current?.Id))
            throw new Exception("Recovery queued a recording while the microphone was still open.");
        recorder.Mark("Point");
        await recorder.PauseOrResumeAsync();
        if (devices.Active != 0) throw new Exception("Pause kept the devices open.");
        devices.Advance(900);
        await recorder.PauseOrResumeAsync();
        devices.Advance(600);
        await recorder.StopAsync();
        var meeting = archive.Get(saved.Single());
        if (Math.Abs(meeting.DurationSeconds - 2) > 0.05 || !File.Exists(Path.Combine(meeting.Directory, "raw", "desktop.markers.json")))
            throw new Exception($"Manual recording duration or bookmark {meeting.DurationSeconds}");
        await recorder.TickAsync();
        if (recorder.Running) throw new Exception("Automatic capture restarted a manually stopped recording.");
        devices.CallsNow.Clear();
        await recorder.TickAsync();
        devices.Advance(9000);
        await recorder.TickAsync();
        devices.CallsNow.Add(call);
        await recorder.TickAsync();
        if (!recorder.Running || devices.Active != 2) throw new Exception("New call failed to start.");
        devices.Advance(1000);
        devices.CallsNow.Clear();
        await recorder.TickAsync();
        devices.Advance(5000);
        await recorder.TickAsync();
        if (!recorder.Running) throw new Exception("A brief interruption ended recording.");
        devices.Advance(3400);
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || saved.Count != 2) throw new Exception("Call did not stop.");
        await recorder.StartAsync(CaptureMode.Application, call.ProcessId);
        devices.Advance(1200);
        devices.TargetClosed = true;
        for (int i = 0; i < 60 && recorder.Status?.TargetClosed != true; i++) await Task.Delay(50);
        await recorder.TickAsync();
        if (recorder.Running || devices.Active != 0 || saved.Count != 3)
            throw new Exception("Closing the selected app left the microphone or recording open.");
        await BrowserStop(Path.Join(root, "browser"));
        await NativeStop(Path.Join(root, "native"));
        await DetectionSettings(Path.Join(root, "arming"));
        await AutomaticConsent(Path.Join(root, "consent"));
        await StopWhileArming(Path.Join(root, "manual"));
        await StopDuringManualStart(Path.Join(root, "cancel"));
        await DelayedStop(Path.Join(root, "delayed"));
        await StopDuringScan(Path.Join(root, "scan-stop"), pause: false);
        await StopDuringScan(Path.Join(root, "scan-pause"), pause: true);
        Console.WriteLine("Verified call startup, manual stop, device release, pause, bookmarks and reconnect.");
    }
}
