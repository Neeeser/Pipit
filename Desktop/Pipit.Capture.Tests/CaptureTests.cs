using System.Buffers.Binary;
using System.Runtime.InteropServices;

namespace Pipit.Capture.Tests;

internal static class CaptureTests
{
    private sealed class FakeInput(InputKind kind, Action<AudioPacket> receive) : IAudioInput
    {
        public bool Running { get; set; } = true;
        public bool Disposed { get; private set; }
        public bool FailClose { get; set; }
        public void Push(long at, short[] samples, bool gap = false) => receive(new(kind, at, samples, gap));

        public ValueTask DisposeAsync()
        {
            Disposed = true;
            Running = false;
            if (FailClose) throw new IOException("Synthetic device failure on close.");
            return ValueTask.CompletedTask;
        }
    }

    private sealed class Devices : IAudioInputFactory
    {
        public long Now = TimeSpan.TicksPerDay;
        public FakeInput Mic { get; private set; } = null!;
        public FakeInput? System { get; private set; }
        public TaskCompletionSource<IAudioInput>? PendingMic;
        public bool RefuseMic { get; set; }
        public bool RefuseSystem { get; set; }
        public bool TargetClosed { get; set; }
        public long Clock() => Interlocked.Read(ref Now);
        public void Advance(int frames) => Interlocked.Add(ref Now, RecordingClock.TicksPerFrame * frames);

        public Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            if (kind == InputKind.Microphone && PendingMic is { } pending)
                return pending.Task.WaitAsync(token);
            if ((kind == InputKind.Microphone && RefuseMic) || (kind == InputKind.System && RefuseSystem))
                throw new UnauthorizedAccessException("Synthetic denial.");
            var input = new FakeInput(kind, receive);
            if (kind == InputKind.Microphone) Mic = input;
            else System = input;
            return Task.FromResult<IAudioInput>(input);
        }

        public Task<AudioRecorder> Start(string directory, bool armed = false, bool remote = true)
        {
            var mode = remote ? CaptureMode.AllApplications : CaptureMode.MicrophoneOnly;
            return AudioRecorder.StartWithInputsAsync(new(directory, mode), armed, this, Clock);
        }
    }

    private static void Require(bool value, string reason)
    {
        if (!value) throw new InvalidOperationException(reason);
    }

    private static async Task ThrowsAsync<T>(Func<Task> operation) where T : Exception
    {
        try { await operation(); }
        catch (T) { return; }
        throw new InvalidOperationException($"Expected {typeof(T).Name}.");
    }

    private static async Task EventuallyAsync(Func<bool> condition, string reason)
    {
        for (int attempt = 0; attempt < 50 && !condition(); attempt++) await Task.Delay(40);
        Require(condition(), reason);
    }

    public static async Task RunAsync(string directory)
    {
        WaveHeaderAndRecovery(directory);
        Detection();
        await ScopeChecksAsync(directory);
        await ReviewChecksAsync(directory);
        await DeviceShutdownAsync(directory);
        TimestampFallback();
        await PrivacyBoundaryAsync(directory);
        await ValidateScopeAsync(directory);
        await PreRollAsync(directory);
        await SynchronizeAndPauseAsync(directory);
        await RecoveryAsync(directory);
        await PublishLiveAudioAsync(directory);
        await AbortAsync(directory);
    }

    private static short[] Read(string path)
    {
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        var data = new byte[file.Length];
        file.ReadExactly(data);
        Require(data.AsSpan(0, 4).SequenceEqual("RIFF"u8), "Missing RIFF signature.");
        Require(BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(4)) == data.Length - 8, "Wrong RIFF length.");
        Require(BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(24)) == WaveTrack.Rate, "Wrong rate.");
        Require(BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(22)) == 1, "Expected mono audio.");
        Require(BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(34)) == 16, "Expected signed PCM.");
        Require(BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(40)) == data.Length - WaveTrack.HeaderLength,
            "The header does not include the latest samples.");
        return MemoryMarshal.Cast<byte, short>(data.AsSpan(WaveTrack.HeaderLength)).ToArray();
    }

    private static void WaveHeaderAndRecovery(string root)
    {
        var folder = Directory.CreateDirectory(Path.Combine(root, "recovery")).FullName;
        var path = Path.Combine(folder, "mic.wav");
        using (var wave = new WaveTrack())
        {
            wave.Append(0, [32767, 0, -32768]);
            Require(wave.ReadPeak() == 1 && wave.ReadPeak() == 0, "Meter should peak once at full scale.");
            wave.Commit(path);
        }
        using (var extra = new FileStream(path, FileMode.Append))
            extra.Write([15, 0, 16, 0, 7]);
        AudioRecorder.Recover(folder);
        Require(Read(path).SequenceEqual<short>([32767, 0, -32768, 15, 16]),
            "Recovery lost complete samples or retained an incomplete sample.");
        var first = File.ReadAllBytes(path);
        AudioRecorder.Recover(folder);
        Require(first.SequenceEqual(File.ReadAllBytes(path)), "Recovery changed a finished WAV.");
        var alien = new byte[96];
        File.WriteAllBytes(path, alien);
        try { AudioRecorder.Recover(folder); throw new InvalidOperationException("Accepted an unknown audio format."); }
        catch (InvalidDataException) { }
        Require(File.ReadAllBytes(path).SequenceEqual(alien), "Recovery rewrote unknown audio.");
    }

    private static void Detection()
    {
        AppProcess[] apps = [
            new(1, 0, "ms-teams"), new(2, 1, "msedgewebview2"), new(3, 2, "msedgewebview2"),
            new(4, 0, "Slack"), new(5, 4, "slack"), new(6, 0, "Discord"),
            new(7, 0, "zoom"), new(8, 7, "CptHost"), new(9, 0, "obs64"),
            new(10, 0, "chrome"), new(11, 10, "chrome"), new(12, 10, "cmd"),
            new(13, 12, "pipit-nativehost"), new(14, 9, "pipit-nativehost"),
            new(15, 0, "chrome"), new(16, 0, "msedgewebview2")
        ];
        var tree = apps.ToDictionary(a => a.Id);
        DateTime created = DateTime.UnixEpoch;
        var found = CallDetector.Resolve(tree, [2, 3, 4, 6, 8, 9, 11, 16], [2, 5, 7, 9, 15, 16], _ => created);
        Require(found.All(call => call.ProcessStartedUtc == created), "Call identity lost the process creation time.");
        Require(found.Select(call => call.ProcessId).SequenceEqual([1, 4, 7, 10]),
            "Expected Teams, Slack, Zoom and one browser. Mic-only desktop apps and unrelated processes must be ignored.");
        Require(found.Select(call => call.Provider).SequenceEqual(["teams", "slack", "zoom", "browser"]),
            "App identifiers changed.");
        var browser = found[^1] with { ProcessStartedUtc = null };
        Require(CallDetector.BrowserParent(tree, 13, (_, _) => true) == browser, "A browser using a command interpreter was lost.");
        Require(CallDetector.BrowserParent(tree, 14, (_, _) => true) is null, "An unrelated parent was trusted as a browser.");
        Require(!CallDetector.IsCurrentBrowser(browser) && !CallDetector.IsCurrentBrowser(found[0]),
            "Only an authenticated browser event can trigger a browser recording.");
        Require(CallDetector.Resolve(tree, [6], [6], _ => created).Single().Provider == "discord", "Missed a two-way Discord call.");
        Require(CallDetector.Resolve(tree, [9], [9], _ => created).Count == 0, "Another recorder started a meeting.");
        var reused = new AppProcess(Environment.ProcessId, 0, "zoom");
        Require(CallDetector.Resolve(new Dictionary<int, AppProcess> { [reused.Id] = reused }, [reused.Id], [reused.Id]).Count == 0,
            "A reused process ID was accepted as a live meeting app.");
        var choices = CallDetector.OutputApplications(tree, [9, 7, 10, 11, 6, 9, 17], pid => pid == 6 ? null : created);
        Require(choices.SequenceEqual([new AudioApplication("Chrome", 10, created),
            new AudioApplication("obs64", 9, created), new AudioApplication("Zoom", 7, created)]),
            "Manual choices should include arbitrary players and group browser helpers without changing call detection.");
    }

    private static async Task ScopeChecksAsync(string root)
    {
        List<string> failures = [];
        var parent = new AppProcess(Environment.ProcessId, 0, "chrome");
        var host = new AppProcess(int.MaxValue, parent.Id, "pipit");
        var processes = new[] { parent, host }.ToDictionary(p => p.Id);
        if (CallDetector.BrowserParent(processes, host.Id) != null)
            failures.Add("The process name alone was trusted as a browser.");

        var occupied = Path.Combine(root, "occupied");
        Directory.CreateDirectory(Path.Combine(occupied, "system.wav"));
        try { await using var unused = await new Devices().Start(occupied); }
        catch (Exception error) when (error is UnauthorizedAccessException or IOException) { }
        if (File.Exists(Path.Combine(occupied, "mic.wav")))
            failures.Add("A conflicting system path left an unrequested microphone recording behind.");

        if (!OperatingSystem.IsWindows())
        {
            var folder = Path.Combine(root, "private");
            await using var recording = await new Devices().Start(folder);
            await recording.StopAsync();
            const UnixFileMode exposed = UnixFileMode.GroupRead | UnixFileMode.OtherRead;
            if ((File.GetUnixFileMode(folder) & exposed) != 0 ||
                (File.GetUnixFileMode(Path.Combine(folder, "mic.wav")) & exposed) != 0)
                failures.Add("A new meeting exposed audio to other users.");
            var link = Path.Combine(root, "redirected");
            Directory.CreateSymbolicLink(link, folder);
            try { AudioRecorder.Recover(link); failures.Add("Recovery followed a linked audio folder."); }
            catch (IOException) { }
        }
        Require(failures.Count == 0, string.Join(" ", failures));
    }

    private sealed class CheckedFile(string file) : FileStream(file, FileMode.CreateNew)
    {
        public bool FlushedToDisk;
        public override void Flush(bool flushToDisk)
        {
            base.Flush(flushToDisk);
            FlushedToDisk = flushToDisk;
        }
    }

    private static async Task ReviewChecksAsync(string root)
    {
        List<string> failures = [];
        string path = Path.Combine(root, "checkpoint.wav");
        using (var file = new CheckedFile(path))
        using (var track = new WaveTrack(_ => file))
        {
            track.Commit(path);
            track.Append(0, [1, 2, 3]);
            track.Checkpoint(false);
            track.Checkpoint(true);
            if (!file.FlushedToDisk) failures.Add("The last checkpoint was never flushed to disk.");
        }
        if (CallDetector.MeetingTitle("teams", "Chat | Recall notes | Microsoft Teams") != null ||
            CallDetector.MeetingTitle("zoom", "Meeting notes | Chat") != null ||
            CallDetector.MeetingTitle("teams", "Meet | Weekly review | Microsoft Teams") != "Weekly review")
            failures.Add("Meeting titles leaked a private chat or lost the meeting name.");

        var apps = new[] { new AppProcess(1, 0, "chrome"), new AppProcess(2, 1, "chrome") }.ToDictionary(p => p.Id);
        var reused = new AppProcess(Environment.ProcessId, 0, "zoom");
        if (CallDetector.OutputApplications(new Dictionary<int, AppProcess> { [reused.Id] = reused }, [reused.Id]).Count != 0)
            failures.Add("A stale process name identified the wrong app in the manual recording picker.");
        apps[3] = new(3, 0, "custom-player");
        var sources = new Dictionary<int, string?> { [2] = "desktop", [3] = "headset" };
        if (CallDetector.MicrophoneDevice(apps, sources, 3) != "headset" ||
            CallDetector.MicrophoneDevice(apps, sources, 1) != "desktop")
            failures.Add("The selected app's microphone was ignored.");
        sources[1] = "other";
        if (CallDetector.MicrophoneDevice(apps, sources, 1) != null)
            failures.Add("Pipit guessed between conflicting microphone devices.");
        if (CallDetector.OutputStream(apps, new Dictionary<int, int> { [7] = 1, [8] = 2 }, 1) != null ||
            CallDetector.OutputStream(apps, new Dictionary<int, int> { [7] = 2, [8] = 3 }, 1) != 7)
            failures.Add("Ambiguous application streams were accepted.");

        var devices = new Devices();
        await using (var recorder = await devices.Start(Path.Combine(root, "silent-call")))
        {
            devices.Mic.Push(devices.Clock(), [1]);
            devices.Advance(20 * WaveTrack.Rate);
            await EventuallyAsync(() => recorder.Status.Duration.TotalSeconds >= 19, "The clock did not advance.");
            if (recorder.Status.Warning?.Contains("call audio", StringComparison.OrdinalIgnoreCase) != true)
                failures.Add("The remote track was silent without a warning.");
        }

        await using (var recorder = await devices.Start(Path.Combine(root, "stopping")))
        {
            devices.PendingMic = new(TaskCreationOptions.RunContinuationsAsynchronously);
            devices.Mic.Running = false;
            devices.Advance(WaveTrack.Rate);
            await EventuallyAsync(() => devices.Mic.Disposed, "The disconnected device stayed open.");
            var stopping = recorder.StopAsync();
            if (await Task.WhenAny(stopping, Task.Delay(500)) != stopping)
                failures.Add("Stop waited for an unrelated pending microphone retry.");
            devices.PendingMic.TrySetCanceled();
            await stopping;
            Require(devices.System!.Disposed, "Stop left the other source open.");
        }
        Require(failures.Count == 0, string.Join(" ", failures));
    }

    private static void TimestampFallback()
    {
        const long now = TimeSpan.TicksPerDay;
        const int samples = 160;
        long estimate = now - TimeSpan.TicksPerMillisecond * 10;
        foreach (long invalid in new[] { 0L, now + TimeSpan.TicksPerSecond, now - 10 * TimeSpan.TicksPerSecond })
            Require(RecordingClock.FirstFrame(invalid, now, samples) == estimate, "Invalid packet timestamp was trusted.");
        Require(RecordingClock.FirstFrame(now - 1, now, samples) == now - 1, "Valid hardware timestamp was lost.");
    }

    private static async Task DeviceShutdownAsync(string root)
    {
        List<string> problems = [];
        var pending = new Devices { RefuseSystem = true, PendingMic = new(TaskCreationOptions.RunContinuationsAsynchronously) };
        var opening = pending.Start(Path.Combine(root, "partial-start"));
        if (await Task.WhenAny(opening, Task.Delay(600)) != opening)
        {
            problems.Add("An audio device stayed pending after the other one refused access.");
            pending.PendingMic.TrySetCanceled();
        }
        await ThrowsAsync<UnauthorizedAccessException>(() => opening);

        foreach (bool pause in new[] { false, true })
        {
            var devices = new Devices();
            var folder = Path.Combine(root, pause ? "pause-close" : "stop-close");
            await using var recorder = await devices.Start(folder);
            devices.Mic.FailClose = true;
            devices.Mic.Push(devices.Clock(), [31, 32]);
            devices.System!.Push(devices.Clock(), [41]);
            devices.Advance(400);
            try
            {
                if (pause) await recorder.PauseAsync();
                else await recorder.StopAsync();
            }
            catch (IOException) { problems.Add("Device shutdown prevented finalizing the recording."); }
            if (pause && !recorder.Status.Paused) problems.Add("A device failure prevented Pause.");
            if (!devices.Mic.Disposed || !devices.System.Disposed) problems.Add("A device stayed open.");
            await recorder.StopAsync();
            var mic = Read(Path.Combine(folder, "mic.wav"));
            var system = Read(Path.Combine(folder, "system.wav"));
            if (mic.Length != 400 || system.Length != 400 || mic[1] != 32 || system[0] != 41)
                problems.Add("Closing a failed device lost queued audio.");
            if (recorder.Status.Warning == null) problems.Add("A device failure was hidden.");
        }

        var target = new Devices();
        var request = new CaptureRequest(Path.Combine(root, "app-exit"), CaptureMode.Application, Environment.ProcessId);
        await using (var recorder = await AudioRecorder.StartWithInputsAsync(request, false, target, target.Clock))
        {
            target.Mic.Push(target.Clock(), [2]);
            target.System!.Push(target.Clock(), [3]);
            target.TargetClosed = true;
            target.Advance(WaveTrack.Rate);
            await EventuallyAsync(() => recorder.Status.Duration > TimeSpan.Zero, "Capture stopped advancing.");
            if (!recorder.Status.TargetClosed || !target.Mic.Disposed || !target.System.Disposed)
                problems.Add("The microphone stayed open after the selected process exited.");
            target.Advance(WaveTrack.Rate);
            await recorder.StopAsync();
            if (recorder.Status.Duration != TimeSpan.FromSeconds(1))
                problems.Add("The recording continued past app exit.");
        }
        Require(problems.Count == 0, string.Join(" ", problems));
    }

    private static async Task PrivacyBoundaryAsync(string root)
    {
        List<string> problems = [];
        byte[] staleBuffer = [0x1a, 0x4f, 0x88, 0xd3];
        var data = AudioPacket.Copy(InputKind.Microphone, 10000, staleBuffer, discontinuity: true, silent: true);
        if (!data.Discontinuity || !data.Samples.SequenceEqual<short>([0, 0]))
            problems.Add("A WASAPI buffer marked silent retained old samples.");
        var devices = new Devices();
        string folder = Path.Combine(root, "boundaries");
        await using var recording = await devices.Start(folder);
        devices.Mic.Push(devices.Clock() - RecordingClock.TicksPerFrame, [90, 1, 2]);
        devices.Advance(160);
        await recording.PauseAsync();
        devices.Advance(WaveTrack.Rate);
        await recording.ResumeAsync();
        devices.System!.Push(devices.Clock() - 2 * RecordingClock.TicksPerFrame, [91, 92, 3, 4]);
        devices.Advance(160);
        await recording.StopAsync();
        var mic = Read(Path.Combine(folder, "mic.wav"));
        var system = Read(Path.Combine(folder, "system.wav"));
        if (mic[0] != 1 || mic[1] != 2 || system[160] != 3 || system[161] != 4 || Math.Max(mic.Max(), system.Max()) != 4)
            problems.Add("Audio before start or resume reached the recording.");
        foreach (bool pause in new[] { true, false })
        {
            var source = new Devices();
            var path = Path.Combine(root, pause ? "pause-retry" : "stop-retry");
            await using var pending = await source.Start(path);
            source.PendingMic = new(TaskCreationOptions.RunContinuationsAsynchronously);
            source.Mic.Running = false;
            source.Advance(WaveTrack.Rate);
            await EventuallyAsync(() => source.Mic.Disposed, "The synthetic device was not retired.");
            var closing = pause ? pending.PauseAsync() : pending.StopAsync();
            source.System!.Push(source.Clock(), [150]);
            source.Advance(WaveTrack.Rate);
            if (await Task.WhenAny(closing, Task.Delay(600)) != closing)
                problems.Add("A pending device kept capture open during " + (pause ? "pause." : "stop."));
            source.PendingMic.TrySetCanceled();
            await closing;
            await pending.StopAsync();
            var final = Read(Path.Combine(path, "system.wav"));
            if (final.Length != WaveTrack.Rate || final.Max() != 0)
                problems.Add("Audio after " + (pause ? "Pause" : "Stop") + " was recorded while another device reconnected.");
        }
        Require(problems.Count == 0, string.Join(" ", problems));
    }

    private static async Task ValidateScopeAsync(string root)
    {
        await ThrowsAsync<ArgumentException>(() => AudioRecorder.StartAsync(new(root, CaptureMode.Application)));
        await ThrowsAsync<ArgumentException>(() => AudioRecorder.StartAsync(new(root, CaptureMode.Application, -1)));
        await ThrowsAsync<ArgumentException>(() => AudioRecorder.StartAsync(new(root, CaptureMode.AllApplications, 1)));
        await ThrowsAsync<ArgumentException>(() => AudioRecorder.StartAsync(new(root, (CaptureMode)48)));
        var stale = new Devices();
        Require(!CallDetector.TargetClosed(Environment.ProcessId, CallDetector.StartedUtc(Environment.ProcessId)) &&
                CallDetector.TargetClosed(Environment.ProcessId, DateTime.UnixEpoch) &&
                CallDetector.TargetClosed(int.MaxValue, DateTime.UnixEpoch) &&
                !CallDetector.TargetClosed(null, null), "App exit detection ignored the selected process identity.");
        var selection = new CaptureRequest(Path.Combine(root, "exited"), CaptureMode.Application,
            Environment.ProcessId, DateTime.UnixEpoch);
        await ThrowsAsync<InvalidOperationException>(async () =>
        {
            await using var unexpected = await AudioRecorder.StartWithInputsAsync(selection, true, stale, stale.Clock);
        });
        Require(stale.Mic == null && stale.System == null, "A reused process ID opened an audio source.");
        var devices = new Devices { RefuseSystem = true };
        string path = Path.Combine(root, "denied");
        await ThrowsAsync<UnauthorizedAccessException>(() => devices.Start(path));
        Require(devices.Mic.Disposed && !Directory.Exists(path), "A failed start left the mic open or wrote files.");
    }

    private static async Task PreRollAsync(string root)
    {
        var devices = new Devices();
        var scratch = Path.Combine(root, "candidate");
        var meeting = Path.Combine(root, "confirmed");
        await using var recorder = await devices.Start(scratch, armed: true);
        for (short second = 1; second <= 17; second++)
        {
            devices.Mic.Push(devices.Clock(), Enumerable.Repeat(second, WaveTrack.Rate).ToArray());
            if (second >= 14)
                devices.System!.Push(devices.Clock(), Enumerable.Repeat((short)-second, WaveTrack.Rate).ToArray());
            devices.Advance(WaveTrack.Rate);
        }
        Require(!Directory.Exists(scratch), "Armed capture created a meeting before confirmation.");
        await recorder.CommitAsync(meeting);
        await recorder.StopAsync();
        var mic = Read(Path.Combine(meeting, "mic.wav"));
        var remote = Read(Path.Combine(meeting, "system.wav"));
        Require(mic.Length == 15 * WaveTrack.Rate && mic.Length == remote.Length && mic[0] == 3 && mic[^1] == 17,
            "Pre-roll was not exactly the most recent 15 seconds.");
        Require(remote[0] == 0 && remote[WaveTrack.Rate * 11] == -14 && remote[^1] == -17,
            "The late remote start did not align with microphone pre-roll.");
        Require(!Directory.Exists(scratch), "Commit wrote to the candidate folder.");
    }

    private static async Task SynchronizeAndPauseAsync(string root)
    {
        var devices = new Devices();
        string folder = Path.Combine(root, "pause");
        await using var recorder = await devices.Start(folder);
        var old = devices.Mic;
        devices.Mic.Push(devices.Clock(), [1, 2, 3]);
        devices.Advance(1600);
        devices.System!.Push(devices.Clock(), [4, 5, 6]);
        devices.Advance(1600);
        await recorder.PauseAsync();
        Require(recorder.Status.Paused && old.Disposed && devices.System.Disposed,
            "Pause must close both inputs.");
        old.Push(devices.Clock(), [100, 101]);
        devices.Advance(60 * WaveTrack.Rate);
        devices.RefuseMic = true;
        await ThrowsAsync<UnauthorizedAccessException>(recorder.ResumeAsync);
        Require(recorder.Status.Paused && devices.System.Disposed, "Failed resume left capture running.");
        devices.RefuseMic = false;
        await recorder.ResumeAsync();
        old.Push(devices.Clock(), [102, 103]);
        devices.Mic.Push(devices.Clock(), [7, 8, 9]);
        devices.Advance(800);
        await Task.WhenAll(recorder.StopAsync(), recorder.StopAsync());
        var mic = Read(Path.Combine(folder, "mic.wav"));
        var remote = Read(Path.Combine(folder, "system.wav"));
        Require(mic.Length == 4000 && mic.Length == remote.Length && mic[3200] == 7 && remote[1600] == 4,
            "Pause or a missing packet shifted the tracks.");
        Require(mic.Max() == 9, "Audio from a retired or paused source leaked into the recording.");
        Require(recorder.Status.Duration == TimeSpan.FromMilliseconds(250), "Paused time counted as captured audio.");
    }

    private static async Task RecoveryAsync(string root)
    {
        var devices = new Devices();
        string folder = Path.Combine(root, "device");
        await using var recorder = await devices.Start(folder);
        var old = devices.Mic;
        old.Push(devices.Clock(), [1]);
        old.Running = false;
        devices.Advance(WaveTrack.Rate);
        await EventuallyAsync(() => old.Disposed && old != devices.Mic, "The disconnected mic was not replaced.");
        devices.Mic.Push(devices.Clock(), [2]);
        devices.System!.Push(devices.Clock(), [3]);
        devices.Advance(500);
        await recorder.StopAsync();
        var mic = Read(Path.Combine(folder, "mic.wav"));
        Require(mic[0] == 1 && mic[WaveTrack.Rate] == 2, "Device replacement shifted resumed audio.");
        Require(recorder.Status.Warning != null && !recorder.Status.Failed, "A recovered dropout needs a warning.");
    }

    private static async Task PublishLiveAudioAsync(string root)
    {
        var devices = new Devices();
        string folder = Path.Combine(root, "live");
        await using var recorder = await devices.Start(folder, remote: false);
        devices.Mic.Push(devices.Clock(), Enumerable.Repeat((short)123, WaveTrack.Rate).ToArray());
        devices.Advance(WaveTrack.Rate);
        var path = Path.Combine(folder, "mic.wav");
        await EventuallyAsync(() => recorder.Status.Duration.TotalSeconds >= 1, "Live audio did not reach disk.");
        Require(Read(path).Length == WaveTrack.Rate && !File.Exists(Path.Combine(folder, "system.wav")),
            "In-person mode must expose a readable microphone file only.");
        await recorder.StopAsync();
        var original = File.ReadAllBytes(path);
        await ThrowsAsync<IOException>(() => devices.Start(folder));
        Require(File.ReadAllBytes(path).SequenceEqual(original), "Starting a meeting overwrote existing audio.");
    }

    private static async Task AbortAsync(string root)
    {
        var devices = new Devices();
        string folder = Path.Combine(root, "aborted");
        await using var recorder = await devices.Start(folder, armed: true);
        devices.Mic.Push(devices.Clock(), [1, 2, 3]);
        await recorder.StopAsync();
        Require(!Directory.Exists(folder), "An abandoned candidate left files behind.");
        Require(devices.Mic.Disposed && devices.System!.Disposed, "Discard left an input open.");
    }
}
