using Avalonia.Controls.Documents;
using Avalonia.Controls.Templates;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private ListBox? visibleLines;
    private TextBox find = new();
    private Line? highlight;
    private bool follow = true;
    private Button? backToPlaying;

    private void UpdateFollowButton()
    {
        if (backToPlaying != null) backToPlaying.IsVisible = playing && !follow && !find.IsVisible;
    }
    private int highlightedWord = -1;
    private readonly Dictionary<Line, TextBlock> displayed = [];

    private Control TranscriptView()
    {
        if (visible == null) return new Panel();
        find = Field("Find in transcript");
        find.IsVisible = false;
        if (lines.Count == 0)
        {
            var m = visible;
            bool ready = m.State == "complete";
            bool retry = m.State is "failed" or "audio_safe";
            bool running = m.State == "recording";
            var message = damagedTranscript ? "Transcript unavailable" : running ? "Recording in progress" : ready ? "No speech detected"
                : retry ? "Recording saved" : "Preparing transcript…";
            string detail = damagedTranscript ? "You can still open the notes and summary or play the recording." : running ? "You can take notes while Pipit records." :
                m.Error ?? (ready ? "You can play the recording or add notes." :
                !m.IsDesktopRecording ? "Open this meeting in the app that recorded it to finish processing." :
                retry && !speech.IsInstalled ? "Download the speech models to transcribe this meeting." :
                retry ? "You can start transcription again." : "You can take notes while you wait.");
            Control? button = running && recorder.Current?.Id == m.Id ? Btn("Live transcript", ShowLive, "primary") :
                retry && m.IsDesktopRecording ? Btn(speech.IsInstalled ? "Retry transcription" : "Speech models",
                    () => Run(() => TranscribeAgain(m), "archive"), "primary") : null;
            return Empty(m.State == "failed" ? "Processing stopped" : message, detail, button);
        }
        var list = visibleLines = new ListBox
        {
            Background = Brushes.Transparent, BorderThickness = default, Padding = new Thickness(18, 0, 15, 12),
            ItemsSource = lines,
            ItemTemplate = new FuncDataTemplate<Line>((line, _) => line == null ? null : TurnView(line)),
            AutoScrollToSelectedItem = false
        };
        list.Classes.Add("transcript");
        list.KeyDown += (_, args) =>
        {
            if (args.Key == Key.Enter && args.Source is not Button && list.SelectedItem is Line line && canPlay)
            {
                Seek(line.Start, true);
                args.Handled = true;
            }
        };
        var matches = Label("", 12, "Dim");
        var bar = Box(Columns("*,Auto,Auto", find, Box(matches, new Thickness(10, 0)),
            IconButton("Close find", "close", ToggleFind)), new Thickness(24, 10, 24, 0));
        bar.IsVisible = false;
        find.PropertyChanged += (_, e) =>
        {
            if (e.Property == IsVisibleProperty) bar.IsVisible = find.IsVisible;
        };
        find.TextChanged += (sender, _) =>
        {
            if (list != visibleLines || sender != find) return;
            string query = find.Text?.Trim() ?? "";
            var filtered = query.Length == 0 ? lines : lines.Where(l =>
                l.Turn.Text.Contains(query, StringComparison.CurrentCultureIgnoreCase) ||
                l.Turn.Speaker.Contains(query, StringComparison.CurrentCultureIgnoreCase)).ToList();
            list.ItemsSource = filtered;
            matches.Text = filtered.Count == 1 ? "1 match" : $"{filtered.Count} matches";
            highlight = null;
        };
        find.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape) { ToggleFind(); e.Handled = true; }
        };
        backToPlaying = Btn("Back to playing", () =>
        {
            follow = true;
            if (highlight != null) list.ScrollIntoView(highlight);
            UpdateFollowButton();
        }, "primary");
        backToPlaying.HorizontalAlignment = HorizontalAlignment.Center;
        backToPlaying.VerticalAlignment = VerticalAlignment.Bottom;
        backToPlaying.Margin = new Thickness(0, 0, 0, 8);
        void ManualScroll()
        {
            if (playing && follow) { follow = false; UpdateFollowButton(); }
        }
        list.AddHandler(PointerWheelChangedEvent, (_, _) => ManualScroll(), RoutingStrategies.Tunnel);
        list.AddHandler(PointerPressedEvent, (_, e) =>
        {
            if (e.Source is Control control && control.FindAncestorOfType<Avalonia.Controls.Primitives.ScrollBar>() != null)
                ManualScroll();
        }, RoutingStrategies.Tunnel);
        list.AddHandler(KeyDownEvent, (_, e) =>
        {
            if (e.Key is Key.PageUp or Key.PageDown or Key.Home or Key.End or Key.Up or Key.Down) ManualScroll();
        }, RoutingStrategies.Tunnel);
        UpdateFollowButton();
        return Rows("Auto,*", bar, new Panel { Children = { list, backToPlaying } });
    }

    private void ToggleFind()
    {
        if (visibleLines == null) return;
        find.IsVisible = !find.IsVisible;
        UpdateFollowButton();
        if (find.IsVisible) { find.Focus(); find.SelectAll(); }
        else find.Text = "";
    }

    private Control TurnView(Line line)
    {
        var t = line.Turn;
        string voice = $"Voice{speakerColors[line.Speaker]}";
        var speaker = Btn(t.Speaker, () => Run(() => Correct(line, true), "archive"), "flat");
        speaker.Padding = new Thickness(0);
        speaker.MinHeight = 18;
        speaker.MaxWidth = 196;
        speaker.HorizontalAlignment = HorizontalAlignment.Left;
        speaker.Content = Label(line.Speaker, 13, voice, FontWeight.SemiBold);
        speaker.Focusable = speaker.IsHitTestVisible = editable;
        ToolTip.SetTip(speaker, $"Name speaker · {t.Speaker}");
        var time = Btn(Timecode(line.Start), () => Seek(line.Start, true), "flat");
        time.Content = Label($"{Timecode(line.Start)} – {Timecode(line.End)}", 11.5, "Dim");
        time.MinHeight = 18;
        time.Padding = default;
        bool playable = canPlay && CanPlayPart(line.Part);
        time.IsEnabled = playable;
        var more = Tool("Speaker options", "more", () => { });
        more.Classes.Add("turnOptions");
        more.MinHeight = 18;
        more.Padding = default;
        more.Click += (_, _) =>
        {
            var items = new List<(string, Action)>();
            if (editable)
            {
                items.Add(("Name this speaker…", () => Run(() => Correct(line, true), "archive")));
                items.Add(("Change speaker for this line…", () => Run(() => Correct(line, false), "archive")));
            }
            items.Add(("Copy line", () => Run(async () => { if (Clipboard != null) await Clipboard.SetTextAsync(t.Text); })));
            double at = playhead - line.Part.Start;
            if (editable && t.Words is { Count: > 1 } words && at > words[0].Start && at <= words[^1].Start)
                items.Add(("Split at playback position", () => Do(() =>
                {
                    archive.SplitTurn(line.Part.Meeting, t, at);
                    Refresh(visible!);
                }, "archive")));
            if (editable && prefs.RememberVoices && speech.IsInstalled && Speakers.CanEnroll(t))
                items.Add(("Save voice…", () => Run(() => SaveVoice(line), "voice")));
            Menu(more, [.. items]);
        };
        var text = Label(t.Text, 14, wrap: true);
        text.LineHeight = 19;
        text.AttachedToVisualTree += (_, _) =>
        {
            displayed[line] = text;
            if (highlight == line) HighlightWord(line, text);
        };
        text.DetachedFromVisualTree += (_, _) =>
        {
            if (displayed.GetValueOrDefault(line) == text) displayed.Remove(line);
        };
        if (playable)
        {
            text.Cursor = new Cursor(StandardCursorType.Hand);
            text.Tapped += (_, e) =>
            {
                int index = text.TextLayout.HitTestPoint(e.GetPosition(text)).TextPosition;
                double seconds = t.Start;
                if (t.Words != null)
                {
                    int from = 0;
                    foreach (var word in t.Words)
                    {
                        int found = t.Text.IndexOf(word.Text.Trim(), from, StringComparison.OrdinalIgnoreCase);
                        if (found < 0 || found > index) break;
                        seconds = word.Start;
                        from = found + word.Text.Trim().Length;
                    }
                }
                Seek(line.Part.Start + seconds, true);
                e.Handled = true;
            };
        }
        var name = Columns("*,Auto", Row(17, speaker, time), more);
        return Box(Stack(2, name, text), new Thickness(8, 7, 7, 8));
    }

    private void HighlightWord(Line line, TextBlock block)
    {
        if (line.Turn.Words is not { Count: > 0 } words)
        {
            if (block.TextDecorations == null && block.Tone($"Voice{speakerColors[line.Speaker]}") is ISolidColorBrush tint)
                block.TextDecorations = [new TextDecoration
                {
                    Location = TextDecorationLocation.Underline, Stroke = new SolidColorBrush(tint.Color, .36),
                    StrokeThicknessUnit = TextDecorationUnit.Pixel, StrokeThickness = 2,
                    StrokeOffsetUnit = TextDecorationUnit.Pixel, StrokeOffset = 2
                }];
            return;
        }
        var seconds = playhead - line.Part.Start;
        int index = -1;
        for (int i = 0; i < words.Count; i++)
            if (words[i].Start <= seconds && words[i].End > seconds) { index = i; break; }
        if (index == highlightedWord && block.Inlines?.Count > 0) return;
        highlightedWord = index;
        string text = line.Turn.Text;
        int from = 0;
        block.Inlines?.Clear();
        block.Text = text;
        for (int i = 0; i <= index; i++)
        {
            string word = words[i].Text.Trim();
            int found = text.IndexOf(word, from, StringComparison.OrdinalIgnoreCase);
            if (found < 0) return;
            from = found + word.Length;
            if (i != index) continue;
            var active = new Run(text[found..from]) { FontWeight = FontWeight.SemiBold };
            active.Bind(TextElement.ForegroundProperty, block.GetResourceObservable($"Voice{speakerColors[line.Speaker]}"));
            block.Text = null;
            block.Inlines = [new Run(text[..found]), active, new Run(text[from..])];
        }
    }

    private void FollowSpeech()
    {
        if (find.IsVisible && visibleLines != null) return;
        int low = 0, high = lines.Count;
        while (low < high)
        {
            int i = (low + high) / 2;
            if (lastEnd[i] <= playhead) low = i + 1;
            else high = i;
        }
        var line = low < lines.Count && lines[low].Start <= playhead ? lines[low] : null;
        if (line != highlight)
        {
            if (highlight != null && displayed.TryGetValue(highlight, out var old))
            {
                old.TextDecorations = null;
                old.Inlines?.Clear();
                old.Text = highlight.Turn.Text;
            }
            highlight = line;
            highlightedWord = -1;
            MarkSpeaker(line?.Speaker);
            if (visibleLines is { } list)
            {
                list.SelectedIndex = line == null ? -1 : low;
                if (line != null && follow) list.ScrollIntoView(low);
            }
        }
        if (line != null && displayed.TryGetValue(line, out var block)) HighlightWord(line, block);
    }
}
