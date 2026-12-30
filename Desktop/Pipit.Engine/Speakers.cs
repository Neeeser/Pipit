using Pipit.Archive;
using Pipit.Speech;

namespace Pipit.Engine;

public static class Speakers
{
    // A renamed track can still contain several people if the model didn't separate them.
    public static bool CanEnroll(TranscriptTurn turn) => turn.SpeakerId is not ("mic-0" or "remote-0");

    public static bool CanSave(string name) => !name.StartsWith("Speaker ", StringComparison.OrdinalIgnoreCase) &&
        !string.IsNullOrWhiteSpace(name) && name.Trim().ToUpperInvariant() is not
            ("UNKNOWN SPEAKER" or "UNATTRIBUTED" or "YOU" or "ME" or "PARTICIPANT" or "SPEAKER");

    public static bool Rename(MeetingArchive archive, LocalSpeech speech, string previous, string name)
    {
        var entries = speech.KnownVoices;
        if (!string.Equals(previous, name, StringComparison.OrdinalIgnoreCase) &&
            entries.Contains(name, StringComparer.OrdinalIgnoreCase)) return false;
        bool learned = entries.Contains(previous, StringComparer.OrdinalIgnoreCase);
        if (learned) speech.RenameVoice(previous, name);
        try { archive.RenamePerson(previous, name); }
        catch
        {
            if (learned) speech.RenameVoice(name, previous);
            throw;
        }
        return true;
    }

    public static IEnumerable<SpeechInterval> Examples(IReadOnlyList<TranscriptTurn> turns, TranscriptTurn speaker)
    {
        if (!CanEnroll(speaker)) yield break;
        // A second person speaking into the same channel can teach the recognizer the wrong voice.
        bool Selected(TranscriptTurn t) => t.Speaker == speaker.Speaker && t.SpeakerId == speaker.SpeakerId;
        var others = turns.Where(t => t.Track == speaker.Track && !Selected(t))
            .OrderBy(t => t.Start).ToArray();
        int i = 0;
        foreach (var turn in turns.Where(t => t.Track == speaker.Track && Selected(t)).OrderBy(t => t.Start))
        {
            while (i < others.Length && others[i].End <= turn.Start) i++;
            if (i == others.Length || turn.End <= others[i].Start) yield return new SpeechInterval(turn.Start, turn.End);
        }
    }
}
