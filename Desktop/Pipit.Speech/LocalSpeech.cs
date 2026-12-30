namespace Pipit.Speech;

public sealed partial class LocalSpeech : ILocalSpeech
{
    private readonly SpeechAssets assets;
    private readonly VoiceProfiles voices;
    private const string Engine = "cohere-transcribe-2-nano-q8-transcribe-cpp-" + SpeechAssets.EngineVersion;

    public LocalSpeech(string assetDirectory, string? voiceDirectory = null)
    {
        assets = new SpeechAssets(assetDirectory);
        // User-trained voices survive a reinstall or removal of downloaded models.
        voices = new VoiceProfiles(voiceDirectory ?? Path.TrimEndingDirectorySeparator(Path.GetFullPath(assetDirectory)) + ".voices");
    }

    public long DownloadBytes => assets.DownloadBytes;
    public bool IsInstalled => assets.IsInstalled;
    public IReadOnlyList<string> KnownVoices => voices.Names;
    public void ForgetVoice(string name) => voices.Forget(name);
    public void RenameVoice(string oldName, string newName) => voices.Rename(oldName, newName);

    public Task RemoveModelsAsync(CancellationToken cancellationToken = default) =>
        assets.RemoveModelsAsync(cancellationToken);

    public Task InstallAsync(IProgress<SpeechProgress>? progress = null, CancellationToken cancellationToken = default) =>
        assets.InstallAsync(progress, cancellationToken);

    public async Task EnrollAsync(string name, string audioPath, IEnumerable<SpeechInterval> intervals,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var selection = intervals.ToList();
        await assets.VerifyAsync(cancellationToken).ConfigureAwait(false);
        await Task.Run(() => voices.Enroll(assets, name, audioPath, selection, cancellationToken), cancellationToken)
            .ConfigureAwait(false);
    }

    public async Task<SpeechResult> TranscribeAsync(SpeechRequest request, IProgress<SpeechProgress>? progress = null,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        progress?.Report(new("Checking speech models", 0));
        await assets.VerifyAsync(cancellationToken).ConfigureAwait(false);
        return await Task.Run(() => Transcribe(request, progress, cancellationToken), cancellationToken)
            .ConfigureAwait(false);
    }

    private sealed record Track(string Path, SpeechTrack Source, string? Owner, double Offset);

    private static IEnumerable<Track> Tracks(SpeechRequest request)
    {
        if (!double.IsFinite(request.MicrophoneOffsetSeconds) || request.MicrophoneOffsetSeconds < 0 ||
            !double.IsFinite(request.SystemOffsetSeconds) || request.SystemOffsetSeconds < 0)
            throw new ArgumentException("Track start times must be zero or later.", nameof(request));
        bool call = !string.IsNullOrWhiteSpace(request.SystemPath);
        string? owner = call || !request.SeparateMicrophoneSpeakers
            ? string.IsNullOrWhiteSpace(request.LocalSpeaker) ? "You" : request.LocalSpeaker.Trim()
            : null;
        yield return new(request.MicrophonePath, SpeechTrack.Microphone, owner, request.MicrophoneOffsetSeconds);
        if (call) yield return new(request.SystemPath!, SpeechTrack.System, null, request.SystemOffsetSeconds);
    }

    private static string? Language(SpeechRequest request)
    {
        string? code = request.Language?.Trim().ToLowerInvariant();
        if (string.IsNullOrWhiteSpace(code) || code == "auto") return null;
        return code is "ar" or "de" or "el" or "en" or "es" or "fr" or "it" or "ja" or "ko" or "nl"
            or "pl" or "pt" or "vi" or "zh" ? code :
            throw new ArgumentException("Choose a supported speech language or use automatic detection.");
    }

    private SpeechResult Transcribe(SpeechRequest request, IProgress<SpeechProgress>? progress,
        CancellationToken token)
    {
        string? language = Language(request);
        var tracks = Tracks(request).ToArray();
        var profiles = request.RecognizeVoices ? voices.Snapshot() : [];
        var result = new List<LabeledWord>();
        double duration = 0;
        using var detector = new ModelSession(assets, SpeechAssets.Detection, token);
        using var recognizer = new ModelSession(assets, SpeechAssets.Speech, token);

        for (int index = 0; index < tracks.Length; index++)
        {
            void Report(string message, double fraction) =>
                progress?.Report(new(message, (index + Math.Clamp(fraction, 0, 1)) / tracks.Length));

            Track track = tracks[index];
            using var wave = new WaveTrack(track.Path);
            long frames = wave.Frames;
            if (frames == 0) continue;
            duration = Math.Max(duration, track.Offset + WaveTrack.Seconds(frames));

            var speech = new List<SpanOfSpeech>();
            List<SpanOfSpeech> speakers;
            using (var separation = track.Owner == null ? new ModelSession(assets, SpeechAssets.Separation, token) : null)
            {
                const int block = WaveTrack.Rate * 30;
                for (long first = 0; first < frames; first += block)
                {
                    token.ThrowIfCancellationRequested();
                    Report(separation == null ? "Finding speech" : "Separating speakers", 0.25 * first / frames);
                    float[] audio = wave.Read(first, Math.Min(block, frames - first));
                    separation?.FeedSpeakers(audio);
                    speech.AddRange(detector.Detect(audio, first));
                }
                speakers = separation?.Speakers(true) ?? [];
            }
            if (speech.Count == 0) continue;
            var names = new Dictionary<int, string>();
            if (profiles.Count > 0 && speakers.Count > 0)
            {
                Report("Recognizing voices", 0.25);
                using var extractor = VoiceProfiles.Open(assets);
                names = VoiceProfiles.Identify(extractor, wave, speakers, profiles, token);
            }

            var words = new List<SpeechWord>();
            foreach (var passage in SpeechTimeline.Passages(speech, frames))
            {
                long first = passage.First;
                while (first < passage.End)
                {
                    token.ThrowIfCancellationRequested();
                    Report("Transcribing", 0.3 + 0.7 * first / frames);
                    // Nano was trained on at most 35 seconds at a time. Place
                    // long stretches on a quiet cut and resume at that sample.
                    float[] audio = wave.Read(first, Math.Min(34 * WaveTrack.Rate, passage.End - first));
                    int count = audio.Length;
                    if (first + count < passage.End)
                    {
                        int tail = 28 * WaveTrack.Rate;
                        count = tail + SpeechTimeline.QuietSplit(audio.AsSpan(tail));
                    }
                    words.AddRange(recognizer.Transcribe(audio.AsSpan(0, count), WaveTrack.Seconds(first), language));
                    first += count;
                }
            }
            result.AddRange(SpeechTimeline.Label(words, track.Source, track.Offset, track.Owner, speakers, names));
        }
        token.ThrowIfCancellationRequested();
        if (duration <= 0) throw new InvalidDataException("There is no audio in this recording.");
        var turns = SpeechTimeline.Assemble(result);
        progress?.Report(new("Transcription complete", 1));
        return new(turns, duration, Engine);
    }
}
