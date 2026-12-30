using Pipit.Archive;
using Pipit.Engine;
using Pipit.Speech;

internal static class PipelineChecks
{
    public static void Assignment()
    {
        SpeechTurn remote = new("Speaker 1", 0, 8, "Synthetic", [], SpeechTrack.System, "remote-1");
        var sustained = new SpeakerObservation[] { new(0, "Remote"), new(4, "Remote") };
        var known = remote with { Speaker = "Recognized" };
        var unknown = remote with { Speaker = "Unknown speaker", SpeakerId = "remote-0" };
        var other = remote with { Speaker = "Speaker 2", SpeakerId = "remote-2" };
        var results = new[]
        {
            MeetingProcessor.Assemble([remote], [sustained[0]])[0].Speaker == "Speaker 1",
            MeetingProcessor.Assemble([known], sustained)[0].Speaker == "Recognized",
            MeetingProcessor.Assemble([unknown], sustained)[0].Speaker == "Unknown speaker",
            MeetingProcessor.Assemble([remote, other], sustained)[0].Speaker == "Speaker 1",
            MeetingProcessor.Assemble([remote], sustained)[0].Speaker == "Remote"
        };
        if (results.Contains(false)) throw new Exception($"Speaker evidence: {string.Join(", ", results)}");
    }

    public static void Linking(string root)
    {
        var archive = new MeetingArchive(root);
        var one = archive.SetState(archive.Create("First"), "complete", 1);
        var two = archive.SetState(archive.Create("Next"), "complete", 2);
        var path = Path.Combine(two.Directory, "raw", "desktop.rejoin");
        File.WriteAllText(path, one.Id);
        var updated = archive.AppendRecording(one, two);
        string current = archive.Get(two.Id).Directory;
        if (archive.Recordings(updated).Count != 2 || !File.Exists(Path.Combine(current, "raw", "desktop.rejoin")))
            throw new Exception("The linked recording lost its marker.");
    }
}
