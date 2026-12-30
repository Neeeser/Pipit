namespace Pipit.Speech;

public sealed partial class LocalSpeech
{
    // The caller stops the live view by cancelling. The final pass always
    // rereads the complete files, including an unfinished last phrase.
    public async Task ListenAsync(SpeechRequest request, IProgress<SpeechTurn> turns, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(turns);
        await assets.VerifyAsync(cancellationToken).ConfigureAwait(false);
        await Task.Run(async () =>
        {
            var token = cancellationToken;
            string? language = Language(request);
            var profiles = request.RecognizeVoices ? voices.Snapshot() : [];
            using var extractor = profiles.Count > 0 ? VoiceProfiles.Open(assets) : null;
            using var detector = new ModelSession(assets, SpeechAssets.Detection, token);
            using var recognizer = new ModelSession(assets, SpeechAssets.Speech, token);
            var tracks = new List<LiveTrack>();
            try
            {
                foreach (var track in Tracks(request)) tracks.Add(new(track, assets, token));
                while (true)
                {
                    token.ThrowIfCancellationRequested();
                    var words = new List<LabeledWord>();
                    foreach (var track in tracks)
                        track.Read(detector, recognizer, language, extractor, profiles, words, token);
                    foreach (var turn in SpeechTimeline.Assemble(words))
                    {
                        token.ThrowIfCancellationRequested();
                        turns.Report(turn);
                    }
                    if (tracks.All(t => !t.Backlogged))
                        await Task.Delay(250, token).ConfigureAwait(false);
                }
            }
            finally
            {
                foreach (var track in tracks) track.Dispose();
            }
        }, cancellationToken).ConfigureAwait(false);
    }

    private sealed class LiveTrack : IDisposable
    {
        private const int Second = WaveTrack.Rate;
        private readonly Track track;
        private readonly WaveTrack wave;
        private readonly ModelSession? separation;
        private Dictionary<int, string> names = [];
        private long processed, checkedThrough, fed, identified;

        public LiveTrack(Track track, SpeechAssets assets, CancellationToken token)
        {
            this.track = track;
            wave = new WaveTrack(track.Path, recording: true);
            try
            {
                if (track.Owner == null) separation = new ModelSession(assets, SpeechAssets.Separation, token, live: true);
            }
            catch
            {
                wave.Dispose();
                throw;
            }
        }

        public bool Backlogged => wave.Frames - processed >= Second * 8;

        public void Read(ModelSession detector, ModelSession recognizer, string? language,
            VoiceEncoder? extractor, Dictionary<string, float[]> profiles,
            List<LabeledWord> output, CancellationToken token)
        {
            long through = Math.Min(wave.Frames, processed + Second * 8);
            if (through <= checkedThrough || through - processed < Second / 4) return;
            checkedThrough = through;
            float[] audio = wave.Read(processed, through - processed);
            if (separation != null && through > fed)
            {
                separation.FeedSpeakers(audio.AsSpan((int)(fed - processed)));
                fed = through;
            }
            var speech = detector.Detect(audio, 0);
            if (speech.Count == 0)
            {
                processed = Math.Max(processed, through - Second / 4);
                return;
            }

            var (first, count) = SpeechTimeline.LivePassage(audio, speech);
            if (first == count)
            {
                processed += count;
                return;
            }
            var words = recognizer.Transcribe(audio.AsSpan(first, count - first),
                WaveTrack.Seconds(processed + first), language);
            processed += count;
            var speakers = separation?.Speakers(false) ?? [];
            if (extractor != null && speakers.Count > 0 && processed - identified >= 5 * Second)
            {
                names = VoiceProfiles.Identify(extractor, wave, speakers, profiles, token);
                identified = processed;
            }
            output.AddRange(SpeechTimeline.Label(words, track.Source, track.Offset, track.Owner, speakers, names));
        }

        public void Dispose()
        {
            separation?.Dispose();
            wave.Dispose();
        }
    }
}
