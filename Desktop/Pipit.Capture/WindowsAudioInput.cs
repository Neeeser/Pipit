using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace Pipit.Capture;

[SupportedOSPlatform("windows10.0.22000")]
internal sealed class WindowsAudioInputFactory : IAudioInputFactory
{
    private readonly int? target;
    private readonly DateTime? created;
    public bool TargetClosed => CallDetector.TargetClosed(target, created);

    public WindowsAudioInputFactory(CaptureRequest request)
    {
        target = request.ProcessId;
        if (target is not int id) return;
        using var process = Process.GetProcessById(id);
        created = request.ProcessStartedUtc ?? process.StartTime.ToUniversalTime();
    }

    public async Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (TargetClosed) throw new InvalidOperationException("The selected app closed. Choose an app again.");
        var builder = new WasapiRecorderBuilder().WithSharedMode()
            .WithFormat(new WaveFormat(WaveTrack.Rate, 16, 1)).WithMmcssThreadPriority("Audio");
        Process? process = null;
        MMDevice? device = null;
        WasapiRecorder? recorder = null;
        try
        {
            if (kind == InputKind.Microphone)
            {
                if (target is int call) device = MeetingMicrophone(call, cancellationToken);
                if (device is not null) builder.WithDevice(device);
                else builder.WithDefaultDeviceStreamRouting();
            }
            else if (target is int id)
            {
                // A PID can be reused after an app exits. Never widen the scope on retry.
                process = Process.GetProcessById(id);
                if (process.HasExited || process.StartTime.ToUniversalTime() != created)
                    throw new InvalidOperationException("The call app closed. Start a new recording when it reopens.");
                builder.WithProcessLoopback((uint)id, ProcessLoopbackMode.IncludeTargetProcessTree);
            }
            else
            {
                builder.WithProcessLoopback((uint)Environment.ProcessId, ProcessLoopbackMode.ExcludeTargetProcessTree);
            }

            var activation = builder.BuildAsync();
            try
            {
                recorder = await activation.WaitAsync(TimeSpan.FromSeconds(20), cancellationToken).ConfigureAwait(false);
            }
            catch
            {
                // WASAPI activation cannot be cancelled. Release a client that arrives after Stop.
                _ = ReleaseLateActivationAsync(activation);
                throw;
            }
            var input = new WindowsAudioInput(recorder, device, process, kind, receive);
            await input.StartAsync(cancellationToken).ConfigureAwait(false);
            return input;
        }
        catch (Exception error)
        {
            if (recorder is not null) await recorder.DisposeAsync().ConfigureAwait(false);
            device?.Dispose();
            process?.Dispose();
            if (error is OperationCanceledException) throw;
            if (kind == InputKind.Microphone &&
                (error is UnauthorizedAccessException || error.HResult == unchecked((int)0x80070005)))
                throw new UnauthorizedAccessException(
                    "Allow microphone access in Windows Settings under Privacy & security, then try again.", error);
            throw new InvalidOperationException(kind == InputKind.Microphone
                ? "Pipit couldn't open the microphone. Check the input in Sound settings and try again."
                : "Pipit couldn't capture call audio. Check that the call app is open and try again.", error);
        }
    }

    private static MMDevice? MeetingMicrophone(int id, CancellationToken token)
    {
        try
        {
            var selected = WindowsProcesses.MicrophoneFor(id, token);
            if (selected is null) return null;
            using var devices = new MMDeviceEnumerator();
            using var current = devices.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Multimedia);
            return current.ID == selected ? null : devices.GetDevice(selected);
        }
        catch (Exception ex) when (ex is CoreAudioException or COMException or InvalidOperationException or Win32Exception)
        {
            return null;
        }
    }

    private static async Task ReleaseLateActivationAsync(Task<WasapiRecorder> activation)
    {
        try { using var stale = await activation.ConfigureAwait(false); }
        catch (Exception) { /* The original caller has already handled the activation failure. */ }
    }
}

[SupportedOSPlatform("windows10.0.22000")]
internal sealed class WindowsAudioInput(WasapiRecorder recorder, MMDevice? device, Process? target,
    InputKind kind, Action<AudioPacket> receive) : IAudioInput
{
    public bool Running => recorder.CaptureState == CaptureState.Capturing && target?.HasExited != true;

    internal async Task StartAsync(CancellationToken token)
    {
        recorder.DataAvailable += OnPacket;
        recorder.StartRecording();
        long started = RecordingClock.Now;
        while (recorder.CaptureState == CaptureState.Starting)
        {
            if (RecordingClock.Now - started > 5 * TimeSpan.TicksPerSecond)
                throw new TimeoutException("The audio device didn't start.");
            await Task.Delay(10, token).ConfigureAwait(false);
        }
        if (!Running) throw new InvalidOperationException("The audio device stopped during setup.");
    }

    private void OnPacket(ReadOnlySpan<byte> data, AudioClientBufferFlags flags, long position, long timestamp)
    {
        if (data.IsEmpty) return;
        if ((flags & AudioClientBufferFlags.TimestampError) != 0) timestamp = 0;
        var stamp = RecordingClock.FirstFrame(timestamp, RecordingClock.Now, data.Length / sizeof(short));
        receive(AudioPacket.Copy(kind, stamp, data,
            discontinuity: (flags & AudioClientBufferFlags.DataDiscontinuity) != 0,
            silent: (flags & AudioClientBufferFlags.Silent) != 0));
    }

    public async ValueTask DisposeAsync()
    {
        recorder.DataAvailable -= OnPacket;
        try { await recorder.DisposeAsync().ConfigureAwait(false); }
        finally
        {
            device?.Dispose();
            target?.Dispose();
        }
    }
}
