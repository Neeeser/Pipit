namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private readonly Dictionary<string, int> speakerColors = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, Button> speakerButtons = new(StringComparer.OrdinalIgnoreCase);
    private bool editable;

    private static Border SourceIcon(string source)
    {
        var (glyph, ink, background) = source switch
        {
            "google_meet" or "facetime" => ("video", "Video", "VideoWash"),
            "slack_huddle" => ("chat", "Voice1", "Tint1"),
            "zoom" => ("video", "Voice5", "Tint5"),
            "teams" or "discord" => ("people", "Voice2", "Tint2"),
            "in_person" => ("mic", "Voice0", "Tint0"),
            "imported" => ("import", "Voice4", "Tint4"),
            _ => ("wave", "Voice5", "Tint5")
        };
        var badge = Box(Glyph(glyph, ink, 17), background: background, radius: 7);
        badge.Width = badge.Height = 27;
        badge.HorizontalAlignment = HorizontalAlignment.Left;
        badge.VerticalAlignment = VerticalAlignment.Center;
        return badge;
    }

    private static Border Monogram(string name, int size, int color)
    {
        string letters = string.Concat(name.Split(' ', StringSplitOptions.RemoveEmptyEntries).Take(2)
            .Select(w => System.Globalization.StringInfo.GetNextTextElement(w).ToUpperInvariant()));
        var content = Label(letters, size * .46, $"Voice{color}", FontWeight.SemiBold);
        content.HorizontalAlignment = HorizontalAlignment.Center;
        var icon = Box(color == 0 || name.StartsWith("Speaker ", StringComparison.Ordinal)
            ? Glyph("wave", $"Voice{color}", size * .68) : content, background: $"Tint{color}", radius: size);
        icon.Width = icon.Height = size;
        icon.VerticalAlignment = VerticalAlignment.Center;
        return icon;
    }

    private Control MeetingHeader(Meeting meeting, double duration)
    {
        editable = parts.All(p => archive.CanEdit(p.Meeting));
        collapse = Tool(sidebar.IsVisible ? "Hide meetings" : "Show meetings", "panel", () => ShowSidebar(!sidebar.IsVisible));
        collapse.HorizontalAlignment = HorizontalAlignment.Left;
        detailTabs.Clear();
        foreach (View view in Enum.GetValues<View>())
        {
            var tab = Btn(view.ToString(), () => SelectTab(view), "flat tool");
            tab.Padding = new Thickness(10, 4);
            detailTabs.Add(view, tab);
        }
        var segment = Group([.. detailTabs.Values]);
        segment.VerticalAlignment = VerticalAlignment.Center;
        var menu = Tool("Meeting actions", "more", () => { });
        menu.Click += (_, _) => Do(() => MeetingMenu(menu, meeting), "archive");
        var folder = Tool("Move to folder", "folder", () => Run(() => MoveMeeting(meeting), "archive"));
        folder.IsVisible = editable;
        folder.IsEnabled = CanOrganize(meeting);
        var tools = Group(folder, Tool("Find in transcript", "search", () =>
        {
            if (activeTab != View.Transcript) SelectTab(View.Transcript);
            if (activeTab == View.Transcript) ToggleFind();
        }), menu);
        tools.VerticalAlignment = VerticalAlignment.Center;
        tools.HorizontalAlignment = HorizontalAlignment.Right;
        var toolbar = Columns("*,Auto,*", collapse, segment, tools);
        toolbar.Height = 52;
        var title = Label(meeting.Title, 23, weight: FontWeight.Bold);
        ToolTip.SetTip(title, meeting.Title);
        Control heading = title;
        if (editable)
        {
            var rename = Btn("Rename meeting", () => Run(() => RenameMeeting(meeting), "archive"), "flat");
            rename.Content = title;
            rename.Padding = default;
            rename.HorizontalContentAlignment = HorizontalAlignment.Left;
            rename.MinHeight = 0;
            ToolTip.SetTip(rename, "Rename meeting");
            heading = rename;
        }
        var move = Btn("Meeting folder", () => Run(() => MoveMeeting(meeting), "archive"), "flat");
        var folderName = Label(meeting.Folder ?? "No folder", 11.5, "Dim", FontWeight.Medium);
        folderName.MaxWidth = 127;
        move.Content = Row(5, Glyph("folder", "Dim", 13), folderName, Glyph("down", "Dim", 11));
        move.Padding = new Thickness(8, 3);
        move.MinHeight = 22;
        move.CornerRadius = new CornerRadius(16);
        move.ColorFrom(BackgroundProperty, "Controls");
        move.IsEnabled = CanOrganize(meeting);
        ToolTip.SetTip(move, meeting.Folder ?? "Move to folder");
        var when = Label($"{meeting.StartedAt.LocalDateTime:MMM d, yyyy} at {meeting.StartedAt.LocalDateTime:h:mm tt} · {Timecode(duration)}",
            12, "Dim");
        ToolTip.SetTip(when, SourceName(meeting.Source));
        var meta = Columns("Auto,10,*", move, new Panel(), when);
        var info = Stack(6, heading, meta);
        if (!editable) info.Children.Add(Hint("Read-only meeting. Open it in Pipit on your Mac to make changes."));
        var chips = SpeakerChips(meeting);
        if (chips != null) info.Children.Add(Box(chips, new Thickness(0, 4, 0, 0)));
        return Stack(0, Box(toolbar, new Thickness(10, 0)), Box(info, new Thickness(26, 5, 24, 13)));
    }

    private bool CanOrganize(Meeting meeting) => editable && !busy && meeting.State is "complete" or "audio_safe" or "failed";

    private Control? SpeakerChips(Meeting meeting)
    {
        speakerButtons.Clear();
        speakerColors.Clear();
        var speakers = lines.Select(l => l.Speaker).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        var local = lines.FirstOrDefault(l => l.Turn.SpeakerId == "local")?.Speaker;
        int color = 1;
        foreach (string name in speakers)
            speakerColors[name] = name == local ? 0 : 1 + (color++ - 1) % 7;
        var names = speakers.Concat(meeting.Participants).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        if (names.Length == 0) return null;
        var list = new WrapPanel();
        foreach (var name in names.Take(4))
        {
            bool timed = speakerColors.TryGetValue(name, out var index);
            if (!timed) index = 1 + (color++ - 1) % 7;
            var label = Label(name, 12, "Ink", FontWeight.Medium);
            label.MaxWidth = 108;
            var body = Row(5, Monogram(name, 20, index), label);
            var pill = Btn(timed ? $"Next turn by {name}" : name, () => JumpToSpeaker(name), "flat");
            pill.Content = body;
            pill.MinHeight = 26;
            pill.Padding = new Thickness(3, 2, 8, 2);
            pill.CornerRadius = new CornerRadius(16);
            pill.Margin = new Thickness(0, 2, 6, 1);
            pill.BorderThickness = new Thickness(1);
            pill.BorderBrush = Brushes.Transparent;
            pill.ActualThemeVariantChanged += (_, _) => { if (pill.IsLoaded) MarkSpeaker(highlight?.Speaker); };
            pill.ColorFrom(BackgroundProperty, "Controls");
            pill.Focusable = pill.IsHitTestVisible = timed;
            if (timed)
            {
                ToolTip.SetTip(pill, $"Jump to the next time {name} speaks");
                speakerButtons.Add(name, pill);
            }
            list.Children.Add(pill);
        }
        if (names.Length > 4)
        {
            var extra = Btn($"+{names.Length - 4}", () => { }, "flat tool");
            extra.NameControl("More participants");
            ToolTip.SetTip(extra, string.Join(", ", names.Skip(4)));
            var menu = new ContextMenu { Placement = PlacementMode.BottomEdgeAlignedRight };
            foreach (var name in names.Skip(4))
            {
                var item = new MenuItem { Header = name, IsEnabled = speakerColors.ContainsKey(name) };
                if (item.IsEnabled) item.Click += (_, _) => JumpToSpeaker(name);
                menu.Items.Add(item);
            }
            extra.ContextMenu = menu;
            extra.Click += (_, _) => menu.Open(extra);
            list.Children.Add(extra);
        }
        return list;
    }

    private void JumpToSpeaker(string speaker)
    {
        if (activeTab != View.Transcript) SelectTab(View.Transcript);
        if (activeTab != View.Transcript || visibleLines == null) return;
        var turns = lines.Where(l => string.Equals(l.Speaker, speaker, StringComparison.OrdinalIgnoreCase));
        var next = turns.FirstOrDefault(l => l.Start > playhead + .05) ?? turns.FirstOrDefault();
        if (next == null) return;
        if (find.IsVisible) ToggleFind();
        visibleLines.ItemsSource = lines;
        if (canPlay) Seek(next.Start, playing && CanPlayPart(next.Part));
        else { playhead = next.Start; FollowSpeech(); }
        visibleLines.ScrollIntoView(next);
    }

    private void MarkSpeaker(string? active)
    {
        foreach (var (name, pill) in speakerButtons)
        {
            var current = name == active;
            var index = speakerColors[name];
            var border = current ? pill.Tone($"Voice{index}") : Brushes.Transparent;
            pill.BorderBrush = border;
            pill.Background = pill.Tone(current ? $"Tint{index}" : "Controls");
        }
    }
}
