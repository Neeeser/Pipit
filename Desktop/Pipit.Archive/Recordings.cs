using System.Text.Json.Nodes;

namespace Pipit.Archive;

public sealed partial class MeetingArchive
{
    public partial IReadOnlyList<Meeting> Recordings(Meeting meeting)
    {
        lock (Gate)
        {
            var primary = Current(meeting);
            if (primary.MergedInto != null) primary = Get(primary.MergedInto);
            if (primary.Parts is not { Count: > 0 }) return [primary];
            var ids = primary.Parts.ToHashSet();
            var recordings = Scan().Where(m => ids.Contains(m.Id) && m.MergedInto == primary.Id)
                .OrderBy(m => m.StartedAt).ThenBy(m => m.Id).ToArray();
            if (recordings.Length != ids.Count || !ids.SetEquals(recordings.Select(m => m.Id)))
                throw new InvalidDataException("Pipit cannot find every part of this meeting. Check the recording folders.");
            return [primary, .. recordings];
        }
    }

    public partial Meeting Merge(Meeting first, Meeting second)
    {
        lock (Gate)
        {
            first = Current(first);
            second = Current(second);
            return first.StartedAt > second.StartedAt
                ? AppendRecording(second, first) : AppendRecording(first, second);
        }
    }

    public partial Meeting AppendRecording(Meeting meeting, Meeting completedRecording)
    {
        lock (Gate)
        {
            var primary = Current(meeting);
            if (primary.MergedInto != null) primary = Get(primary.MergedInto);
            var part = Current(completedRecording);
            if (part.Id == primary.Id || part.StartedAt < primary.StartedAt)
                throw new InvalidOperationException("Choose a later recording to add to this meeting.");
            if (part.MergedInto == primary.Id && primary.Parts!.Contains(part.Id)) return primary;
            RequireMovable(primary);
            RequireMovable(part);
            if (part.Parts?.Count > 0)
                throw new InvalidOperationException("Separate the later meeting’s recordings before joining them.");
            return ChangeLink(primary, part, adding: true);
        }
    }

    public partial Meeting Separate(Meeting part)
    {
        lock (Gate)
        {
            part = Current(part);
            if (part.MergedInto == null)
                throw new InvalidOperationException("Choose a recording that belongs to another meeting.");
            var primary = Get(part.MergedInto);
            RequireMovable(primary);
            ChangeLink(primary, part, adding: false);
            return Get(part.Id);
        }
    }

    private void RecoverLinks(Meeting[] all)
    {
        // A link is written on the owner before the child. If the process stopped in
        // between, only repair a unique pair of settled desktop recordings.
        var byId = all.ToLookup(item => item.Id);
        foreach (var primary in all.Where(item => CanEdit(item) && item.MergedInto == null && CanMove(item)))
        {
            try
            {
                var metadata = ReadJson(ReadMetadataPath(primary.Directory));
                if (byId[primary.Id].Count() != 1 || primary.Parts!.SelectMany(id => byId[id]).Any(m => !CanEdit(m))) continue;
                var split = Field(metadata, "desktopPendingSplit");
                var join = Field(metadata, "desktopPendingJoin");
                var candidates = split == null ? primary.Parts! : [split];
                foreach (var id in candidates)
                {
                    if (id == primary.Id || byId[id].Count() != 1) continue;
                    var child = byId[id].Single();
                    if (!CanEdit(child) || !CanMove(child) || child.Parts?.Count > 0 || child.StartedAt < primary.StartedAt) continue;
                    if (split == null && child.MergedInto == null &&
                        all.Count(item => item.Parts!.Contains(id)) == 1)
                        ChangeLink(primary, child, adding: true);
                    else if (split != null && child.MergedInto == primary.Id)
                        ChangeLink(primary, child, adding: false);
                    else if ((split != null && child.MergedInto == null) || (join == id && child.MergedInto == primary.Id))
                    {
                        RefreshMarkdown(primary, separated: split != null);
                        metadata.Remove(split == null ? "desktopPendingJoin" : "desktopPendingSplit");
                        SaveMetadata(primary, metadata);
                    }
                }
            }
            catch (Exception error) when (Unreadable(error))
            {
                // Leave both folders in place. A later launch can retry after access is restored.
            }
        }
    }

    private Meeting ChangeLink(Meeting primary, Meeting part, bool adding)
    {
        // Both sides were checked before starting the operation. During recovery
        // one link may already be written while the other is still missing.
        var owner = Editable(primary, checkParts: false);
        var child = Editable(part, checkParts: false);
        var original = owner.DeepClone();
        var ids = primary.Parts!.Where(id => id != part.Id).ToList();
        string pending = adding ? "desktopPendingJoin" : "desktopPendingSplit";
        owner[pending] = part.Id;
        if (adding)
        {
            ids.Add(part.Id);
            child["mergedIntoMeetingID"] = primary.Id;
        }
        else
        {
            child.Remove("mergedIntoMeetingID");
        }

        owner["absorbedMeetingIDs"] = Values(ids);
        owner.Remove("summaryCoversParts");
        owner.Remove("summaryRewriteGivenUp");
        if (File.Exists(primary.SummaryPath)) owner["summaryNeedsRewrite"] = true;

        // Write the owner first. A crash here leaves two visible, recoverable recordings.
        // The second write commits the link. Moving the directory never rewrites recorded bytes.
        var parent = adding ? Path.Combine(primary.Directory, "Parts") : ParentFor(part, primary.Folder);
        var updated = SaveMetadata(primary, owner);
        try
        {
            Relocate(part, child, parent, Path.GetFileName(part.Directory), adding ? null : primary.Folder);
        }
        catch
        {
            Write(MetadataPath(primary.Directory), original);
            throw;
        }
        RefreshMarkdown(updated, separated: !adding);
        owner.Remove(pending);
        return SaveMetadata(primary, owner);
    }
}
