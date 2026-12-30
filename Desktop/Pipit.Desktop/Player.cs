using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Interactivity;
using System.Text.Json;

namespace Pipit.Desktop;

internal static class RecordingOrder
{
    internal static int At<T>(List<T> recordings, double seconds, Func<T, double> start, Predicate<T> available)
    {
        int index = Math.Max(0, recordings.FindLastIndex(recording => start(recording) <= seconds));
        return recordings.FindIndex(index, available);
    }

    internal static bool CanPlay(MeetingArchive archive, Meeting meeting)
    {
        try { return meeting.DurationSeconds > 0 && File.Exists(archive.CheckedPath(meeting.RecordingPath)); }
        catch (Exception ex) when (ex is IOException or InvalidDataException or UnauthorizedAccessException) { return false; }
    }
}

public sealed partial class MainWindow
{
    private bool canPlay, playing, settingPosition, dragging;
    private double playhead, length, rate = 1;
    private bool lanesExpanded;
    private int partPlaying;
    private Button play = new();
    private TextBlock clock = new();
    private Slider seek = new();

    private bool CanPlayPart(Part part) => RecordingOrder.CanPlay(archive, part.Meeting);

    private Control BuildPlayer(double seconds)
    {
        length = seconds;
        canPlay = length > 0 && parts.Any(CanPlayPart);
        if (!canPlay) return new Panel();
        playhead = Math.Clamp(playhead, 0, length);
        play = Btn("Play", TogglePlay, "flat transport");
        play.Content = Glyph("play", "Surface", 16);
        ToolTip.SetTip(play, "Play");
        play.CornerRadius = new CornerRadius(18);
        play.MinHeight = 0;
        play.Width = play.Height = 32;
        play.Padding = default;
        var slider = seek = new Slider
        {
            Minimum = 0, Maximum = length, Value = playhead,
            SmallChange = 1, LargeChange = 10,
            VerticalAlignment = VerticalAlignment.Center
        }.NameControl("Recording position");
        slider.PropertyChanged += (_, args) =>
        {
            if (args.Property != RangeBase.ValueProperty || settingPosition || seek != slider) return;
            if (dragging)
            {
                clock.Text = Timecode(slider.Value);
                MovePlayheads(slider.Value);
            }
            else Seek(slider.Value, playing);
        };
        clock = Label(Timecode(playhead), 11.5);
        var markers = new List<(string, Action)>();
        foreach (var part in parts)
        {
            if (!CanPlayPart(part)) continue;
            if (parts.Count > 1) markers.Add(($"{Timecode(part.Start)}    {part.Meeting.Title}", () => Seek(part.Start, true)));
            try
            {
                var path = archive.CheckedPath(Path.Combine(part.Meeting.Directory, "raw", "desktop.markers.json"));
                if (!File.Exists(path)) continue;
                var items = JsonSerializer.Deserialize<Bookmark[]>(File.ReadAllBytes(path), JsonSerializerOptions.Web) ?? [];
                foreach (var item in items.Where(b => b != null && b.Seconds >= 0 && b.Seconds <= part.Meeting.DurationSeconds))
                {
                    double start = part.Start + item.Seconds;
                    markers.Add(($"{Timecode(start)}    {item.Label}", () => Seek(start, true)));
                }
            }
            catch (Exception ex) when (ex is JsonException or IOException or InvalidDataException or UnauthorizedAccessException)
            {
                Engine.Diagnostics.Record(profile, "bookmarks", ex);
            }
        }
        var buttons = Row(1, Skip(-15), play, Skip(15));
        var menu = Tool("Bookmarks and recordings", "mark", () => { });
        menu.Click += (_, _) => Menu(menu, [.. markers]);
        menu.IsVisible = markers.Count > 0;
        var speed = Btn("Playback speed", () => { }, "flat tool");
        var label = Label(RateLabel(), 12, weight: FontWeight.Medium);
        speed.Content = label;
        speed.MinWidth = 39;
        ToolTip.SetTip(speed, "Playback speed");
        speed.Click += (_, _) =>
        {
            bool resume = playing;
            StopPlayer();
            rate = rate switch { 1 => 1.25, 1.25 => 1.5, 1.5 => 2, 2 => .75, _ => 1 };
            label.Text = RateLabel();
            if (resume) Seek(playhead, true, explicitSeek: false);
        };
        var scrubber = BuildScrubber(slider);
        var lanes = new ContentControl();
        var expand = Tool("Speaker timelines", "lanes", () => { });
        expand.IsVisible = lines.Count != 0;
        void Display()
        {
            lanes.IsVisible = expand.IsVisible && lanesExpanded;
            expand.Classes.Set("selected", lanes.IsVisible);
            // Both layouts use the same keyboard and accessibility slider.
            scrubber.Opacity = lanes.IsVisible ? 0 : 1;
            scrubber.IsHitTestVisible = !lanes.IsVisible;
            if (lanes.IsVisible && lanes.Content == null) lanes.Content = ExpandedTimeline(slider);
        }
        expand.Click += (_, _) => { lanesExpanded = !lanesExpanded; Display(); };
        Display();
        var trim = Tool("Trim recording", "trim", () => Run(() => Trim(parts[0].Meeting), "archive"));
        trim.IsVisible = editable && !damagedTranscript && parts.Count == 1 && archive.CanTrim(parts[0].Meeting);
        var extras = Row(5);
        foreach (var action in new[] { menu, speed, expand, trim })
        {
            action.CornerRadius = new CornerRadius(15);
            action.MinHeight = 25;
            action.Padding = new Thickness(7, 3);
            action.ColorFrom(BackgroundProperty, "Controls");
            extras.Children.Add(action);
        }
        var timer = Row(3, clock, Label("/ " + Timecode(length), 11.5, "Dim"));
        var controls = Columns("Auto,Auto,*,Auto", buttons, Box(timer, new Thickness(9, 0, 5, 0)),
            scrubber, Box(extras, new Thickness(5, 0, 0, 0)));
        var panel = Box(Stack(4, lanes, controls), new Thickness(10, 6), "Player", 14, new Thickness(1));
        panel.Margin = new Thickness(9, 5, 9, 9);
        return panel;
    }

    private string RateLabel() => rate.ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) + "×";

    private Button Skip(int seconds)
    {
        var button = Tool(seconds < 0 ? "Back 15 seconds" : "Forward 15 seconds", "wave", () => Seek(playhead + seconds, playing));
        var number = Label("15", 8.5, "Dim", FontWeight.SemiBold);
        number.HorizontalAlignment = HorizontalAlignment.Center;
        number.Margin = new Thickness(0, 2, 0, 0);
        button.Content = new Panel { Children = { Glyph(seconds < 0 ? "back15" : "skip15", "Dim", 21), number } };
        button.Padding = default;
        return button;
    }

    private void FinishDrag(Slider slider)
    {
        if (seek != slider || !dragging) return;
        dragging = false;
        Seek(slider.Value, playing);
    }

    private void StopPlayer()
    {
        if (playing)
        {
            playhead = Math.Clamp(parts[partPlaying].Start + playback.Position, 0, length);
            playback.Stop();
            PlayState(false);
        }
        dragging = false;
    }

    private void PlayState(bool value)
    {
        playing = value;
        UpdateFollowButton();
        play.Content = Glyph(value ? "pause" : "play", "Surface", 16);
        string label = value ? "Pause playback" : "Play";
        play.NameControl(label);
        ToolTip.SetTip(play, label);
    }

    private void TogglePlay()
    {
        if (playing) StopPlayer();
        else Seek(playhead >= length ? 0 : playhead, true, explicitSeek: playhead >= length);
    }

    private void Seek(double seconds, bool start, bool explicitSeek = true) => Do(() =>
    {
        if (!canPlay || parts.Count == 0) return;
        StopPlayer();
        if (explicitSeek)
        {
            follow = true;
            UpdateFollowButton();
        }
        playhead = Math.Clamp(seconds, 0, length);
        if (!start || playhead >= length) { SetPosition(); return; }
        partPlaying = RecordingOrder.At(parts, playhead, part => part.Start, CanPlayPart);
        if (partPlaying < 0)
        {
            playhead = length;
            SetPosition();
            Notice("Pipit couldn’t find the rest of the audio. Check the meeting folder.", true);
            return;
        }
        var part = parts[partPlaying];
        if (part.Start > playhead)
        {
            playhead = part.Start;
            Notice("Some audio is missing. Playing the next recording.", true);
        }
        SetPosition();
        playback.Play(archive.CheckedPath(part.Meeting.RecordingPath), playhead - part.Start, rate);
        PlayState(true);
    }, "playback");

    private void SetPosition()
    {
        settingPosition = true;
        try
        {
            seek.Value = playhead;
            clock.Text = Timecode(playhead);
            MovePlayheads(playhead);
            FollowSpeech();
        }
        finally { settingPosition = false; }
    }

    private void UpdatePlayer()
    {
        if (!playing || dragging || quitting) return;
        var part = parts[partPlaying];
        playhead = part.Start + Math.Min(part.Meeting.DurationSeconds, playback.Position);
        if (Playback.AtEnd(playback.Playing, playback.Position, part.Meeting.DurationSeconds))
        {
            bool early = playhead < part.Start + part.Meeting.DurationSeconds - 0.75;
            StopPlayer();
            if (early) { Notice("Playback stopped early. Check the audio file and output device.", true); return; }
            if (partPlaying + 1 < parts.Count)
            {
                Seek(parts[partPlaying + 1].Start, true, explicitSeek: false);
                return;
            }
            playhead = length;
        }
        SetPosition();
    }
}
