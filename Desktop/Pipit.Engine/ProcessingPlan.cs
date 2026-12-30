using Pipit.CloudSpeech;

namespace Pipit.Engine;

// Requests to send content off the device live only in the running app.
// Recovery and installing speech models must not send earlier meetings to a new service.
internal sealed record ProcessingPlan(string Id, Preferences? AtStart = null, OpenAISpeechModel? Confirmed = null)
{
    internal OpenAISpeechModel? Upload(Preferences current) => Confirmed ??
        (AtStart is { AutoCloudTranscription: true } && current.AutoCloudTranscription &&
            AtStart.CloudModel == current.CloudModel ? current.CloudModel : null);

    internal bool Summarize(Preferences current) => AtStart?.AllowsAutomaticSummary(current) == true;
}
