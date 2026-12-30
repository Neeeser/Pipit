namespace Pipit.Speech;

public enum SpeechTrack { Microphone, System }

public sealed record SpeechWord(string Text, double StartSeconds, double EndSeconds);

public sealed record SpeechTurn(
    string Speaker,
    double StartSeconds,
    double EndSeconds,
    string Text,
    IReadOnlyList<SpeechWord> Words,
    SpeechTrack Track,
    string SpeakerId);

public sealed record SpeechResult(IReadOnlyList<SpeechTurn> Turns, double DurationSeconds, string Engine);

public sealed record SpeechRequest(
    string MicrophonePath,
    string? SystemPath = null,
    string LocalSpeaker = "You",
    string? Language = null,
    bool RecognizeVoices = true,
    double MicrophoneOffsetSeconds = 0,
    double SystemOffsetSeconds = 0,
    bool SeparateMicrophoneSpeakers = true);

// Fraction runs from zero to one for the whole operation.
public sealed record SpeechProgress(string Message, double Fraction);

public interface ILocalSpeech
{
    bool IsInstalled { get; }
    long DownloadBytes { get; }
    Task InstallAsync(IProgress<SpeechProgress>? progress = null, CancellationToken cancellationToken = default);
    Task<SpeechResult> TranscribeAsync(SpeechRequest request, IProgress<SpeechProgress>? progress = null,
        CancellationToken cancellationToken = default);
}
