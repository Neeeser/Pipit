using System.Text.Json;

namespace Pipit.Speech;

public readonly record struct SpeechInterval(double StartSeconds, double EndSeconds);

internal sealed class VoiceProfiles(string directory)
{
    private static readonly object Gate = new();
    private const int Dimensions = 256;
    private const string ModelId = "wespeaker-resnet34-lm-ce2c5db3";
    private string Database => Path.Combine(directory, ModelId + ".json");
    private sealed record Profile(string Name, float[] Vector);

    public IReadOnlyList<string> Names => Snapshot().Keys.Order(StringComparer.OrdinalIgnoreCase).ToList();

    internal Dictionary<string, float[]> Snapshot()
    {
        lock (Gate)
        {
            var result = new Dictionary<string, float[]>(StringComparer.OrdinalIgnoreCase);
            if (new DirectoryInfo(directory).LinkTarget != null || new FileInfo(Database).LinkTarget != null)
                throw InvalidProfile();
            if (!File.Exists(Database)) return result;
            Profile[]? profiles;
            try
            {
                using var file = File.OpenRead(Database);
                profiles = JsonSerializer.Deserialize<Profile[]>(file);
            }
            catch (JsonException) { throw InvalidProfile(); }
            if (profiles == null) throw InvalidProfile();
            foreach (var profile in profiles)
            {
                // Matching uses the dot product of unit-length vectors.
                // Reject damaged profiles before a bad score can name a speaker.
                if (profile == null || !ValidName(profile.Name) || profile.Name != profile.Name.Trim() ||
                    profile.Vector is not { Length: Dimensions } ||
                    !(Math.Abs(profile.Vector.Sum(x => (double)x * x) - 1) < 1e-4) ||
                    !result.TryAdd(profile.Name, profile.Vector))
                    throw InvalidProfile();
            }
            return result;
        }
    }

    public void Forget(string name) => Change(profiles => profiles.Remove(name.Trim()));

    public void Rename(string oldName, string newName)
    {
        string name = ValidateName(newName);
        Change(profiles =>
        {
            if (!profiles.Remove(oldName.Trim(), out var vector)) return false;
            if (!profiles.TryAdd(name, vector))
                throw new InvalidOperationException("A voice already has that name. Choose a different name.");
            return true;
        });
    }

    private static bool ValidName(string name) => !string.IsNullOrWhiteSpace(name) && !name.Any(char.IsControl);

    private static string ValidateName(string name) => ValidName(name)
        ? name.Trim() : throw new ArgumentException("Enter a name for this voice.", nameof(name));

    private static InvalidDataException InvalidProfile() =>
        new("Pipit could not read the saved voices. Turn off voice recognition to continue.");

    private void Change(Func<Dictionary<string, float[]>, bool> update)
    {
        lock (Gate)
        {
            var profiles = Snapshot();
            if (!update(profiles)) return;
            if (OperatingSystem.IsWindows()) Directory.CreateDirectory(directory);
            else Directory.CreateDirectory(directory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            string temp = Path.Combine(directory, $"{Guid.NewGuid():N}.tmp");
            try
            {
                var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write };
                if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
                using (var output = new FileStream(temp, options))
                {
                    JsonSerializer.Serialize(output, profiles.Select(pair => new Profile(pair.Key, pair.Value)));
                    output.Flush(true);
                }
                File.Move(temp, Database, overwrite: true);
            }
            finally { File.Delete(temp); }
        }
    }

    public void Enroll(SpeechAssets assets, string label, string file, IReadOnlyList<SpeechInterval> intervals,
        CancellationToken token)
    {
        string name = ValidateName(label);
        using var wave = new WaveTrack(file);
        var spans = new List<SpanOfSpeech>();
        foreach (var interval in intervals.OrderBy(i => i.StartSeconds))
        {
            token.ThrowIfCancellationRequested();
            if (!double.IsFinite(interval.StartSeconds) || !double.IsFinite(interval.EndSeconds) ||
                interval.StartSeconds < 0 || interval.EndSeconds < interval.StartSeconds ||
                interval.EndSeconds > WaveTrack.Seconds(wave.Frames) + 0.05)
                throw new ArgumentException("Choose speech from this recording.", nameof(intervals));
            long start = WaveTrack.Frame(interval.StartSeconds);
            long end = Math.Min(wave.Frames, WaveTrack.Frame(interval.EndSeconds));
            if (spans.Count > 0 && start <= spans[^1].End)
                spans[^1] = spans[^1] with { End = Math.Max(spans[^1].End, end) };
            else if (end > start) spans.Add(new(start, end));
        }
        using var detector = new ModelSession(assets, SpeechAssets.Detection, token);
        var speech = new List<SpanOfSpeech>();
        foreach (var span in spans.OrderByDescending(s => s.Length))
        {
            long count = Math.Min(span.Length, 30 * WaveTrack.Rate);
            if (count < WaveTrack.Rate / 4) continue;
            speech.AddRange(detector.Detect(wave.Read(span.First, count), span.First));
            if (speech.Sum(s => s.Length) >= 20 * WaveTrack.Rate) break;
        }
        using var extractor = Open(assets);
        var vector = Extract(extractor, wave, speech, token)
            ?? throw new InvalidOperationException("Choose at least three seconds of clear speech from one person.");
        token.ThrowIfCancellationRequested();
        Change(profiles =>
        {
            profiles[name] = vector;
            return true;
        });
    }

    internal static VoiceEncoder Open(SpeechAssets assets) =>
        new(assets.FilePath(SpeechAssets.Identity), Dimensions);

    internal static float[]? Extract(VoiceEncoder extractor, WaveTrack wave,
        IEnumerable<SpanOfSpeech> spans, CancellationToken token)
    {
        using var stream = extractor.CreateStream();
        long used = 0;
        foreach (var span in spans.OrderByDescending(s => s.Length))
        {
            token.ThrowIfCancellationRequested();
            long count = Math.Min(Math.Min(span.End, wave.Frames) - span.First, 20 * WaveTrack.Rate - used);
            if (count < WaveTrack.Rate / 4) continue;
            stream.Accept(wave.Read(span.First, count));
            used += count;
            if (used >= 20 * WaveTrack.Rate) break;
        }
        if (used < 3 * WaveTrack.Rate || stream.Finish() is not { } vector) return null;
        double norm = Math.Sqrt(vector.Sum(x => (double)x * x));
        if (!double.IsFinite(norm) || norm <= 1e-9 || vector.Length != Dimensions) return null;
        for (int i = 0; i < vector.Length; i++) vector[i] /= (float)norm;
        return vector;
    }

    // Overlapping voices contaminate the fingerprint. Keep only intervals
    // that the separator attributed to a single speaker.
    internal static IReadOnlyList<SpanOfSpeech> Solo(IReadOnlyList<SpanOfSpeech> spans)
    {
        var changes = spans.Where(s => s.End > s.First).SelectMany(span => new[]
        {
            (Time: span.First, span.Speaker, Add: true), (Time: span.End, span.Speaker, Add: false)
        }).OrderBy(c => c.Time).ThenBy(c => c.Add);
        var active = new Dictionary<int, int>();
        var result = new List<SpanOfSpeech>();
        long last = 0;
        foreach (var change in changes)
        {
            if (active.Count == 1 && change.Time > last)
            {
                int speaker = active.Keys.First();
                if (result.Count > 0 && result[^1].Speaker == speaker && result[^1].End == last)
                    result[^1] = result[^1] with { End = change.Time };
                else result.Add(new(last, change.Time, speaker));
            }
            int count = active.GetValueOrDefault(change.Speaker) + (change.Add ? 1 : -1);
            if (count == 0) active.Remove(change.Speaker);
            else active[change.Speaker] = count;
            last = change.Time;
        }
        return result;
    }

    internal static Dictionary<int, string> Identify(VoiceEncoder extractor, WaveTrack wave,
        IReadOnlyList<SpanOfSpeech> speakers, Dictionary<string, float[]> profiles, CancellationToken token)
    {
        var matches = new List<(int Speaker, string Name, double Score)>();
        foreach (var group in Solo(speakers).GroupBy(span => span.Speaker))
        {
            var vector = Extract(extractor, wave, group, token);
            if (vector is null) continue;
            if (BestMatch(vector, profiles) is { } match) matches.Add((group.Key, match.Name, match.Score));
        }
        // A provisional match must not turn two distinct voices into the same person.
        return matches.GroupBy(m => m.Name).Select(g => g.MaxBy(m => m.Score)).ToDictionary(m => m.Speaker, m => m.Name);
    }

    internal static (string Name, double Score)? BestMatch(float[] vector, Dictionary<string, float[]> profiles)
    {
        // Leave ambiguous voices unnamed. The Mac thresholds were tuned for
        // different weights, so these also need evaluation on real calls.
        var ranked = profiles.Select(p => (Name: p.Key,
            Score: p.Value.Zip(vector, (a, b) => (double)a * b).Sum())).OrderByDescending(p => p.Score).Take(2).ToArray();
        if (ranked.Length == 0 || ranked[0].Score < 0.65 ||
            (ranked.Length > 1 && ranked[0].Score - ranked[1].Score < 0.1))
            return null;
        return ranked[0];
    }
}
