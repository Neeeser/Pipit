using System.Threading.Channels;

namespace Pipit.Capture;

public sealed partial class AudioRecorder
{
    private sealed class Source(InputKind kind)
    {
        public InputKind Kind { get; } = kind;
        public WaveTrack Wave { get; } = new();
        public IAudioInput? Input;
        public long LastArrival;
        public long RetryAt;
        public int Generation;
    }

    private string directory;
    private readonly IAudioInputFactory factory;
    private readonly Func<long> now;
    private readonly Source mic = new(InputKind.Microphone);
    private readonly Source? system;
    private readonly Source[] sources;
    private readonly CancellationTokenSource shutdown = new();
    private CancellationTokenSource? reconnecting;
    private long cutoff = long.MaxValue;
    private int stopRequested;
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly PeriodicTimer timer = new(TimeSpan.FromMilliseconds(75));

    // Nothing that waits for disk, a device or the UI belongs on a WASAPI callback.
    // Bound the queue so a stalled drive cannot turn into unbounded memory growth.
    private readonly Channel<AudioPacket> packets = Channel.CreateBounded<AudioPacket>(
        new BoundedChannelOptions(1024) { SingleReader = true });
    private volatile CaptureStatus status = new(TimeSpan.Zero, 0, 0);
    private Task worker = Task.CompletedTask;
    private long epoch;
    private long heldFrames;
    private long lastCheckpoint;
    private long lastDurable;
    private bool committed;
    private bool paused;
    private bool stopped;
    private bool interrupted;
    private bool releaseFailed;
    private bool targetClosed;
    private int dropped;

    private AudioRecorder(CaptureRequest request, IAudioInputFactory factory, Func<long> now)
    {
        this.factory = factory;
        this.now = now;
        directory = Path.GetFullPath(request.Directory);
        system = request.Mode == CaptureMode.MicrophoneOnly ? null : new Source(InputKind.System);
        sources = system is null ? [mic] : [mic, system];
    }

    public partial CaptureStatus Status => status;

    public static partial Task<AudioRecorder> StartAsync(CaptureRequest request, CancellationToken cancellationToken) =>
        CreateAsync(request, false, cancellationToken);

    public static partial Task<AudioRecorder> ArmAsync(CaptureRequest request, CancellationToken cancellationToken) =>
        CreateAsync(request, true, cancellationToken);

    private static Task<AudioRecorder> CreateAsync(CaptureRequest request, bool arm, CancellationToken token)
    {
        Validate(request);
        return Task.Run(() =>
        {
            IAudioInputFactory factory = OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000)
                ? new WindowsAudioInputFactory(request)
                : OperatingSystem.IsLinux() ? new LinuxAudioInputFactory(request)
                : OperatingSystem.IsMacOSVersionAtLeast(15) ? MacAudioInputFactory.Create(request)
                : throw new PlatformNotSupportedException("Recording needs Windows 11, macOS 15 or Linux with PipeWire.");
            return StartWithInputsAsync(request, arm, factory, () => RecordingClock.Now, token);
        }, token);
    }

    private static void Validate(CaptureRequest request)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(request.Directory);
        if (!Enum.IsDefined(request.Mode)) throw new ArgumentOutOfRangeException(nameof(request));
        if (request.Mode == CaptureMode.Application && request.ProcessId is null or <= 0)
            throw new ArgumentException("Select the app playing the call.", nameof(request));
        if (request.Mode != CaptureMode.Application && (request.ProcessId != null || request.ProcessStartedUtc != null))
            throw new ArgumentException("Choose application recording to select a process.", nameof(request));
        if (request.ProcessId is int id && request.ProcessStartedUtc is DateTime started &&
            CallDetector.StartedUtc(id) != started)
            throw new InvalidOperationException("The selected app closed. Choose it again before recording.");
    }

    internal static async Task<AudioRecorder> StartWithInputsAsync(CaptureRequest request, bool arm,
        IAudioInputFactory factory, Func<long> now, CancellationToken token = default)
    {
        Validate(request);
        var recorder = new AudioRecorder(request, factory, now);
        try
        {
            await recorder.StartSourcesAsync(token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            if (!arm) recorder.Commit();
            recorder.worker = Task.Run(recorder.WriteLoopAsync);
            return recorder;
        }
        catch
        {
            await recorder.StopAsync().ConfigureAwait(false);
            throw;
        }
    }

    private async Task StartSourcesAsync(CancellationToken token)
    {
        epoch = now();
        using var opening = CancellationTokenSource.CreateLinkedTokenSource(token);
        await Task.WhenAll(sources.Select(Start)).ConfigureAwait(false);
        lastCheckpoint = lastDurable = now();

        async Task Start(Source source)
        {
            try { await OpenAsync(source, opening.Token).ConfigureAwait(false); }
            catch
            {
                // If either device refuses access, stop waiting on its sibling.
                opening.Cancel();
                throw;
            }
        }
    }

    private async Task OpenAsync(Source source, CancellationToken token)
    {
        int generation = Interlocked.Increment(ref source.Generation);
        source.Input = await factory.OpenAsync(source.Kind, packet =>
        {
            if (Volatile.Read(ref source.Generation) != generation || Volatile.Read(ref cutoff) != long.MaxValue) return;
            if (!packets.Writer.TryWrite(packet)) Interlocked.Exchange(ref dropped, 1);
        }, token).ConfigureAwait(false);
        source.LastArrival = now();
    }

    private async Task CloseAsync(Source source)
    {
        Interlocked.Increment(ref source.Generation);
        var input = source.Input;
        source.Input = null;
        if (input is null) return;
        try { await input.DisposeAsync().ConfigureAwait(false); }
        catch (Exception)
        {
            // Retire both callbacks and still save their last packets, even if
            // a disconnected driver reports an error as its stream closes.
            releaseFailed = true;
        }
    }

    private Task CloseSourcesAsync() => Task.WhenAll(sources.Select(CloseAsync));

    private long FrameAt(long ticks) => heldFrames + RecordingClock.Frames(ticks - epoch);

    private void Drain()
    {
        while (packets.Reader.TryRead(out var packet))
        {
            var source = packet.Input == InputKind.Microphone ? mic : system;
            if (source is null) continue;
            source.LastArrival = now();
            if (packet.Discontinuity && source.Wave.Position != 0) interrupted = true;
            // The first device buffer can straddle Start or Resume. Clip it
            // before applying the ordinary tolerance for timestamp jitter.
            if (packet.Ticks < epoch)
            {
                long skip = 1 + (epoch - packet.Ticks - 1) / RecordingClock.TicksPerFrame;
                if (skip >= packet.Samples.Length) continue;
                source.Wave.Append(heldFrames, packet.Samples.AsSpan((int)skip));
            }
            else source.Wave.Append(FrameAt(packet.Ticks), packet.Samples);
            if (source == mic && source.Wave.Gaps != 0) interrupted = true;
        }
        if (Interlocked.Exchange(ref dropped, 0) != 0) interrupted = true;
    }

    private long Align(long position)
    {
        foreach (var source in sources) position = Math.Max(position, source.Wave.Position);
        foreach (var source in sources) source.Wave.PadTo(position);
        return position;
    }

    private void Commit()
    {
        if (committed) return;
        if (OperatingSystem.IsWindows()) Directory.CreateDirectory(directory);
        else Directory.CreateDirectory(directory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        CheckDirectory(directory);
        var micPath = Path.Combine(directory, "mic.wav");
        var systemPath = Path.Combine(directory, "system.wav");
        if (Path.Exists(micPath) || Path.Exists(systemPath))
            throw new IOException("This folder already contains a recording. Choose a new folder.");
        Drain();
        Align(FrameAt(now()));
        mic.Wave.Commit(micPath);
        system?.Wave.Commit(systemPath);
        committed = true;
        Publish();
    }

    public partial Task CommitAsync(string? directory) => ChangeAsync(() =>
    {
        if (!committed && directory is not null) this.directory = Path.GetFullPath(directory);
        Commit();
        return Task.CompletedTask;
    });

    // A device can take seconds to reconnect. Stop accepting packets at the
    // button press, before queuing work behind an outstanding device operation.
    private long StopAccepting()
    {
        Interlocked.CompareExchange(ref cutoff, now(), long.MaxValue);
        try { Volatile.Read(ref reconnecting)?.Cancel(); }
        catch (ObjectDisposedException) { /* The retry just completed. */ }
        return Volatile.Read(ref cutoff);
    }

    public partial Task PauseAsync()
    {
        if (!committed) return Task.FromException(new InvalidOperationException("Confirm the recording before pausing."));
        long until = StopAccepting();
        return ChangeAsync(async () =>
        {
            if (paused) return;
            await CloseSourcesAsync().ConfigureAwait(false);
            Drain();
            heldFrames = Align(FrameAt(until));
            foreach (var source in sources) source.Wave.Checkpoint(true);
            paused = true;
            Publish();
        });
    }

    public partial Task ResumeAsync() => ChangeAsync(async () =>
    {
        if (!paused) return;
        try
        {
            shutdown.Token.ThrowIfCancellationRequested();
            Volatile.Write(ref cutoff, long.MaxValue);
            await StartSourcesAsync(shutdown.Token).ConfigureAwait(false);
            paused = false;
            Publish();
        }
        catch
        {
            await CloseSourcesAsync().ConfigureAwait(false);
            while (packets.Reader.TryRead(out _)) { }
            throw;
        }
    });

    private Task ChangeAsync(Func<Task> change) => Task.Run(async () =>
    {
        await gate.WaitAsync().ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(stopped, this);
            await change().ConfigureAwait(false);
        }
        finally { gate.Release(); }
    });

    private async Task WriteLoopAsync()
    {
        while (await timer.WaitForNextTickAsync().ConfigureAwait(false))
        {
            await gate.WaitAsync().ConfigureAwait(false);
            try
            {
                if (stopped) continue;
                var current = now();
                bool checkpoint = current - lastCheckpoint >= TimeSpan.TicksPerMillisecond * 250;
                if (checkpoint && factory.TargetClosed)
                {
                    targetClosed = true;
                    await FinishAsync().ConfigureAwait(false);
                    continue;
                }
                if (paused || Volatile.Read(ref cutoff) != long.MaxValue)
                {
                    if (checkpoint) lastCheckpoint = current;
                    continue;
                }
                Drain();
                if (checkpoint)
                {
                    // A quiet app can deliver no buffers for minutes. Keep live readers
                    // moving, with a little room for packets still in the device buffer.
                    bool durable = current - lastDurable >= TimeSpan.TicksPerSecond * 5;
                    foreach (var source in sources)
                    {
                        source.Wave.PadTo(FrameAt(current) - WaveTrack.Rate / 2);
                        source.Wave.Checkpoint(durable);
                    }
                    lastCheckpoint = current;
                    if (durable) lastDurable = current;
                    foreach (var source in sources)
                        await CheckSourceAsync(source, current).ConfigureAwait(false);
                }
                Publish();
            }
            catch (Exception)
            {
                status = status with
                {
                    Failed = true,
                    Warning = "Recording stopped. Check your storage and keep the audio already saved."
                };
                if (!stopped) await FinishAsync().ConfigureAwait(false);
            }
            finally { gate.Release(); }
        }
    }

    private async Task CheckSourceAsync(Source source, long current)
    {
        if (source.Input?.Running == true &&
            (source.Kind != InputKind.Microphone || current - source.LastArrival < 3 * TimeSpan.TicksPerSecond))
            return;
        if (current < source.RetryAt || Volatile.Read(ref cutoff) != long.MaxValue) return;
        interrupted = true;
        source.RetryAt = current + 3 * TimeSpan.TicksPerSecond;
        await CloseAsync(source).ConfigureAwait(false);
        Publish();
        using var retry = CancellationTokenSource.CreateLinkedTokenSource(shutdown.Token);
        retry.CancelAfter(TimeSpan.FromSeconds(2));
        Volatile.Write(ref reconnecting, retry);
        try
        {
            if (Volatile.Read(ref cutoff) == long.MaxValue)
                await OpenAsync(source, retry.Token).ConfigureAwait(false);
        }
        catch (Exception) { /* Keep the other input recording and retry when the device returns. */ }
        finally { Volatile.Write(ref reconnecting, null); }
    }

    private void Publish()
    {
        string? warning = null;
        if (!paused && !stopped)
        {
            if (mic.Input is null) warning = "The microphone disconnected. Pipit is trying to reconnect.";
            else if (system is { Input: null }) warning = "Call audio stopped. Pipit is trying to reconnect.";
            else if (!mic.Wave.HasSignal && mic.Wave.Position > WaveTrack.Rate * 10)
                warning = "The microphone is silent. Check your input device and mute switch.";
            else if (system != null && !system.Wave.HasSignal && system.Wave.Position > WaveTrack.Rate * 15)
                warning = "No call audio yet. Check that the call app is playing sound.";
        }
        if (releaseFailed) warning = "A recording device reported an error while closing. Check your microphone indicator.";
        else if (targetClosed) warning = "The selected app closed. Pipit stopped recording.";
        else if (interrupted && warning is null) warning = "Some audio was interrupted. Check the recording for gaps.";
        status = new CaptureStatus(TimeSpan.FromTicks(mic.Wave.Length * RecordingClock.TicksPerFrame),
            paused || stopped ? 0 : mic.Wave.ReadPeak(),
            paused || stopped ? 0 : system?.Wave.ReadPeak() ?? 0,
            warning, status.Failed, paused)
        { TargetClosed = targetClosed };
    }

    public partial Task StopAsync()
    {
        StopAccepting();
        if (Interlocked.Exchange(ref stopRequested, 1) == 0) shutdown.Cancel();
        return Task.Run(async () =>
        {
            await gate.WaitAsync().ConfigureAwait(false);
            try
            {
                if (!stopped) await FinishAsync().ConfigureAwait(false);
            }
            finally { gate.Release(); }
            await worker.ConfigureAwait(false);
        });
    }

    private async Task FinishAsync()
    {
        stopped = true;
        timer.Dispose();
        long end = paused ? heldFrames : FrameAt(StopAccepting());
        try
        {
            await CloseSourcesAsync().ConfigureAwait(false);
            packets.Writer.TryComplete();
            if (committed && !status.Failed)
            {
                Drain();
                Align(end);
                paused = false;
                Publish();
            }
            else if (targetClosed) Publish();
        }
        finally
        {
            while (packets.Reader.TryRead(out _)) { }
            try { mic.Wave.Dispose(); }
            finally { system?.Wave.Dispose(); }
        }
    }

    public partial async ValueTask DisposeAsync()
    {
        try { await StopAsync().ConfigureAwait(false); }
        finally { shutdown.Dispose(); }
    }

    private static void CheckDirectory(string directory)
    {
        if ((File.GetAttributes(directory) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("Choose the original audio folder. Pipit can’t record or repair audio through a link.");
    }

    public static partial void Recover(string directory)
    {
        if (!Directory.Exists(directory)) return;
        CheckDirectory(directory);
        WaveTrack.Recover(Path.Combine(directory, "mic.wav"));
        WaveTrack.Recover(Path.Combine(directory, "system.wav"));
    }
}
