using Pipit.Capture;

namespace Pipit.Engine;

public class RecordingDevices
{
    public virtual Task<IReadOnlyList<ActiveCall>> Calls(CancellationToken token) => CallDetector.ScanAsync(token);
    public virtual Task<IReadOnlyList<AudioApplication>> Outputs(CancellationToken token) => CallDetector.OutputApplicationsAsync(token);
    public virtual bool IsCurrentBrowser(ActiveCall browser) => CallDetector.IsCurrentBrowser(browser);
    public virtual Task<AudioRecorder> Arm(CaptureRequest request, CancellationToken token) => AudioRecorder.ArmAsync(request, token);
    public virtual DateTimeOffset Now => DateTimeOffset.UtcNow;
}
