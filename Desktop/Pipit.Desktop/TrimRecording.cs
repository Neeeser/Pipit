using System.Globalization;
using Avalonia.Controls.Primitives;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private static string Seconds(double value) => value.ToString("0.###", CultureInfo.CurrentCulture);

    private async Task<(double Start, double End)?> ChooseRange(Meeting meeting)
    {
        double duration = meeting.DurationSeconds;
        using var audio = new Playback();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
        var range = Label("", 14, weight: FontWeight.SemiBold);
        var status = Hint("");
        var preview = Btn("Preview range", () => { }, "", "play");
        double start = Math.Min(playhead, Math.Max(0, duration - 1)), end = duration;
        var from = Field("Start in seconds", Seconds(start));
        var to = Field("End in seconds", Seconds(end));

        void Stop()
        {
            if (!timer.IsEnabled) return;
            timer.Stop();
            audio.Stop();
            preview.NameControl("Preview range");
            preview.Content = Row(7, Glyph("play", size: 15), Label("Preview range"));
        }

        bool Parse(TextBox field, out double value) =>
            double.TryParse(field.Text, NumberStyles.Float, CultureInfo.CurrentCulture, out value) &&
            double.IsFinite(value) && value >= 0 && value <= duration + .0005;

        void Update()
        {
            Stop();
            bool valid = Parse(from, out start) && Parse(to, out end) && Math.Min(end, duration) > start;
            end = Math.Min(duration, end);
            preview.IsEnabled = valid;
            range.Text = valid ? $"{Timecode(start)} – {Timecode(end)}" : "";
            status.Text = valid ? $"Keep {Seconds(end - start)} of {Seconds(duration)} seconds."
                : "Choose an end after the start, within the recording.";
        }

        Control Edge(string label, TextBox field, double value)
        {
            var slider = new Slider
            {
                Minimum = 0, Maximum = duration, Value = value,
                SmallChange = .1, LargeChange = 1, VerticalAlignment = VerticalAlignment.Center
            }.NameControl(label);
            bool typing = false;
            field.PropertyChanged += (_, args) =>
            {
                if (args.Property != TextBox.TextProperty) return;
                typing = true;
                try { if (Parse(field, out double time)) slider.Value = time; }
                finally { typing = false; }
                Update();
            };
            slider.PropertyChanged += (_, args) =>
            {
                if (args.Property == RangeBase.ValueProperty && !typing) field.Text = Seconds(slider.Value);
            };
            return Stack(4, Label(label, 13, weight: FontWeight.Medium),
                Columns("*,12,88", slider, new Panel(), field));
        }

        timer.Tick += (_, _) => Do(() =>
        {
            if (Playback.AtEnd(audio.Playing, audio.Position, end)) Stop();
            else range.Text = $"{Timecode(Math.Min(audio.Position, end))} – {Timecode(end)}";
            if (!timer.IsEnabled) Update();
        }, "playback");
        preview.Click += (_, _) =>
        {
            if (timer.IsEnabled) { Update(); return; }
            try
            {
                audio.Play(archive.CheckedPath(meeting.RecordingPath), start, 1, end);
                timer.Start();
                preview.NameControl("Stop preview");
                preview.Content = Row(7, Glyph("stop", size: 15), Label("Stop preview"));
            }
            catch (Exception error)
            {
                Engine.Diagnostics.Record(profile, "playback", error);
                status.Text = "Couldn’t play the preview. Check your audio output and the recording.";
            }
        };
        var body = Stack(14, Hint("Choose the part to keep. You can also type the times in seconds."),
            Edge("Start", from, start), Edge("End", to, end),
            Box(Columns("*,Auto", Stack(4, range, status), preview), new Thickness(14), "Side", 10));
        Update();
        try
        {
            bool accepted = await Dialog("Trim recording", body, "Continue", enabled: preview.GetObservable(IsEnabledProperty));
            return accepted && preview.IsEnabled ? (start, end) : null;
        }
        finally { Stop(); }
    }

    private async Task Trim(Meeting meeting)
    {
        bool Ready() => !quitting && !busy && !generating && editable && !damagedTranscript &&
            visible?.Id == meeting.Id && archive.CanTrim(meeting);
        if (!Ready())
        {
            if (generating || busy) Notice("Wait for the current task to finish before trimming.");
            return;
        }
        StopPlayer();
        var selected = await ChooseRange(meeting);
        if (selected is not { } range || !Ready()) return;
        var (from, to) = range;
        if (!await Confirm("Permanently trim this meeting?",
            $"Keep {Seconds(from)} to {Seconds(to)} seconds. Pipit deletes the rest of the audio, any words cut off at either end and the summary. Your notes stay as they are. You can’t undo this.",
            "Trim", true) || !Ready() || !SavePendingNotes()) return;
        busy = true;
        page.IsEnabled = false;
        try
        {
            StopPlayer();
            Notice("Trimming recording…");
            var changed = await archive.TrimAsync(meeting, from, to, AudioFiles.TrimAsync, closing.Token);
            if (visible?.Id == changed.Id)
            {
                playhead = 0;
                Refresh(changed);
            }
            else if (section == Section.Meetings) Reload(chosen);
            Notice("Recording trimmed.");
        }
        finally { busy = false; page.IsEnabled = true; }
    }
}
