using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    public partial IReadOnlyList<Person> People(bool includeArchived, CancellationToken cancellationToken)
    {
        lock (Gate)
        {
            var meetings = List(includeArchived: includeArchived, includeParts: true, cancellationToken: cancellationToken);
            var owners = meetings.ToLookup(m => m.Id);
            var people = new Dictionary<string, Dictionary<string, DateTimeOffset>>(Names);
            foreach (var meeting in meetings)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var owner = meeting.MergedInto ?? meeting.Id;
                if (!owners.Contains(owner)) continue;
                IEnumerable<string> names = meeting.Participants;
                try
                {
                    var map = SpeakerMap(meeting.Directory);
                    var entries = Object(map, "entries").Where(entry => entry.Key != "local")
                        .Select(entry => Field(entry.Value, "displayName"));
                    var overrides = ArrayOf(map, "utteranceOverrides").OfType<JsonObject>()
                        .Select(item => Field(item["assignment"], "displayName"));
                    names = names.Concat(entries.Concat(overrides).OfType<string>().ToArray());
                }
                catch (Exception error) when (Unreadable(error)) { }
                foreach (var name in names.Where(name => !Anonymous(name) && !string.IsNullOrWhiteSpace(name) &&
                    !meeting.LocalParticipants.Contains(name, Names)))
                {
                    if (!people.TryGetValue(name, out var seen)) people[name] = seen = [];
                    seen.TryAdd(owner, meeting.StartedAt);
                }
            }
            return people.Select(pair => new Person(pair.Key, pair.Value.Count, pair.Value.Values.Max(),
                pair.Value.OrderByDescending(entry => entry.Value).Select(entry => entry.Key).ToArray()))
                .OrderBy(person => person.Name, Names).ToArray();
        }
    }

    public partial Meeting RenameSpeaker(Meeting meeting, string oldName, string newName)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            var map = SpeakerMap(current.Directory);
            var entries = Object(map, "entries");
            var names = new HashSet<string>(Names);
            var clean = CleanName(newName);
            var found = false;
            var local = false;
            foreach (var (line, name, assignment) in Resolve(Lines(current.Directory), map))
            {
                if (!Names.Equals(name, oldName)) continue;
                found = true;
                local |= line.SpeakerKey == "local";
                if (assignment == null)
                    entries[line.SpeakerKey] = Document(new { displayName = clean, origin = "human" });
                else
                {
                    assignment["displayName"] = clean;
                    assignment["origin"] = "human";
                }
            }
            foreach (var person in ArrayOf(metadata, "participants").OfType<JsonObject>())
            {
                if (Names.Equals(Field(person, "displayName"), oldName))
                {
                    person["displayName"] = clean;
                    person["origin"] = "human";
                    found = true;
                }
                names.Add(Required(person, "displayName"));
            }
            if (!found) throw new InvalidOperationException("This speaker is no longer in the meeting. Reopen the transcript.");
            if (!local && !Anonymous(clean)) names.Add(clean);
            metadata["participants"] = Roster(names, ArrayOf(metadata, "participants"));
            Write(Raw(current.Directory, "speakers.map.json"), map);
            var result = SaveMetadata(current, metadata);
            RefreshMarkdown(result);
            return result;
        }
    }

    public partial void RenamePerson(string oldName, string newName)
    {
        lock (Gate)
        {
            if (Anonymous(oldName))
                throw new InvalidOperationException("Name an unidentified speaker in their own meeting.");
            var clean = CleanName(newName);
            var affected = List(includeArchived: true, includeParts: true)
                .Where(meeting => meeting.Participants.Contains(oldName, Names) ||
                    Turns(meeting.Directory).Any(turn => Names.Equals(turn.Speaker, oldName))).ToArray();
            // A person can appear in both Mac and Desktop recordings. Reject the
            // entire change before the first write if one of them is read-only.
            foreach (var meeting in affected) RequireEditable(meeting);
            foreach (var meeting in affected) RenameSpeaker(meeting, oldName, clean);
        }
    }

    public Meeting RenameTurn(Meeting meeting, TranscriptTurn turn, string newName)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            var metadata = Editable(current);
            var map = SpeakerMap(current.Directory);
            var displayed = Resolve(Lines(current.Directory), map).ToArray();
            var line = displayed.FirstOrDefault(item =>
                item.Line.Track == turn.Track && item.Line.Start == turn.Start && item.Line.End == turn.End &&
                item.Line.Text == turn.Text).Line;
            if (line == null) throw new InvalidOperationException("The transcript has changed. Reopen it and choose the line again.");
            var clean = CleanName(newName);
            var overrides = ArrayOf(map, "utteranceOverrides");
            for (int i = overrides.Count - 1; i >= 0; i--)
            {
                if (overrides[i] is not JsonObject item || !Covers(line, item)) continue;
                // A correction made before a split can still supply the speaker
                // on the other half. Keep it there with that half's timing.
                foreach (var other in displayed.Where(other => other.Line != line &&
                    ReferenceEquals(other.Assignment, item["assignment"])))
                {
                    var retained = item.DeepClone().AsObject();
                    retained["startSeconds"] = other.Line.Start;
                    retained["endSeconds"] = other.Line.End;
                    retained["anchorSeconds"] = (other.Line.Start + other.Line.End) / 2;
                    overrides.Add(retained);
                }
                overrides.RemoveAt(i);
            }
            overrides.Add(Document(new
            {
                track = turn.Track, anchorSeconds = (turn.Start + turn.End) / 2,
                startSeconds = turn.Start, endSeconds = turn.End, createdAt = Now, utteranceID = line.Id,
                chunkID = line.ChunkID, assignment = new { displayName = clean, origin = "human" }
            }));
            if (!Anonymous(clean))
                metadata["participants"] = Roster(current.Participants.Append(clean), ArrayOf(metadata, "participants"));
            Write(Raw(current.Directory, "speakers.map.json"), map);
            var result = SaveMetadata(current, metadata);
            RefreshMarkdown(result);
            return result;
        }
    }

    public void SplitTurn(Meeting meeting, TranscriptTurn turn, double atSeconds)
    {
        lock (Gate)
        {
            var current = Current(meeting);
            Editable(current);
            var map = SpeakerMap(current.Directory);
            var line = Resolve(Lines(current.Directory), map).FirstOrDefault(item =>
                item.Line.Track == turn.Track && item.Line.Start == turn.Start && item.Line.End == turn.End &&
                item.Line.Text == turn.Text).Line;
            if (line?.Words is not { Length: > 1 } words || atSeconds <= words[0].Start || atSeconds > words[^1].Start ||
                !double.IsFinite(atSeconds))
                throw new InvalidOperationException("Choose a word after the first word of this line.");
            map["lineCuts"]!.AsArray().Add(Document(new
            {
                track = line.Track, atSeconds, chunkID = line.ChunkID, createdAt = Now
            }));
            Write(Raw(current.Directory, "speakers.map.json"), map);
            RefreshMarkdown(current);
        }
    }
}
