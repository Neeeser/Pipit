using System.Text.Json;
using Pipit.Archive;
using Pipit.Engine;
using Pipit.Speech;

internal static class SpeakerChecks
{
    public static void Run(string root)
    {
        var meetingArchive = new MeetingArchive(root);
        var meeting = meetingArchive.Create("Practice", participants: ["First"]);
        var voices = Directory.CreateDirectory(Path.Combine(root, "Voices"));
        var speech = new LocalSpeech(Path.Combine(root, "Models"), voices.FullName);
        float[] unit = new float[256];
        unit[1] = 1;
        var profiles = new[] { new { Name = "First", Vector = unit }, new { Name = "Second", Vector = unit } };
        File.WriteAllBytes(Path.Join(voices.FullName, "wespeaker-resnet34-lm-ce2c5db3.json"), JsonSerializer.SerializeToUtf8Bytes(profiles));
        bool renamed;
        try { renamed = Speakers.Rename(meetingArchive, speech, "First", "SECOND"); }
        catch (InvalidOperationException) { renamed = false; }
        if (renamed || !meetingArchive.Get(meeting.Id).Participants.Contains("First"))
            throw new Exception("A voice collision changed a meeting.");
        if (!Speakers.Rename(meetingArchive, speech, "First", "Updated") || !speech.KnownVoices.Contains("Updated") ||
            !meetingArchive.Get(meeting.Id).Participants.Contains("Updated")) throw new Exception("Name change lost.");
        TranscriptTurn[] turns = [new(0, 5, "Other", "A"), new(4, 7, "First", "B"),
            new(8, 12, "First", "C"), new(8, 12, "Other", "D", "mic")];
        if (!Speakers.Examples(turns, turns[1]).SequenceEqual([new SpeechInterval(8, 12)]))
            throw new Exception("Saved an overlapping voice.");
        TranscriptTurn[] sharedName = [turns[1] with { SpeakerId = "a" }, turns[2] with { SpeakerId = "b" }];
        if (!Speakers.Examples(sharedName, sharedName[0]).SequenceEqual([new SpeechInterval(4, 7)]))
            throw new Exception("Two different voices with the same name were saved together.");
        foreach (string track in new[] { "mic", "remote" })
        {
            var saved = meetingArchive.SaveTranscript(meetingArchive.Create("Practice"),
                [new TranscriptTurn(0, 8, "Unattributed", "Practice", track, track + "-0")]);
            var named = meetingArchive.RenameSpeaker(saved, "Unattributed", "Host");
            var transcript = meetingArchive.ReadTranscript(named);
            var turn = transcript.Single();
            if (turn.Speaker != "Host" || Speakers.CanEnroll(turn) || Speakers.Examples(transcript, turn).Any())
                throw new Exception("Renaming a track without speaker labels allowed it to train a voice.");
        }
        foreach (string label in new[] { "local", "remote-1", "mic-3" })
            if (!Speakers.CanEnroll(turns[1] with { SpeakerId = label }))
                throw new Exception("A separated voice could not be saved.");
        if (Speakers.CanSave("You") || Speakers.CanSave("Me") || Speakers.CanSave("Speaker 6") || !Speakers.CanSave("Host"))
            throw new Exception("A placeholder can be saved as a voice.");
    }
}
