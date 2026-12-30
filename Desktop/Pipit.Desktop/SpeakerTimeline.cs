using Avalonia.Input;
using System.Globalization;

namespace Pipit.Desktop;

internal sealed record SpeechSpan(double From, double To, int Color);

// One drawing per timeline keeps a long meeting from creating thousands of visual children.
internal sealed class SpeakerTimeline : Control
{
    private readonly SpeechSpan[] spans;
    private readonly double duration;

    public SpeakerTimeline(double duration, IEnumerable<SpeechSpan> spans)
    {
        this.duration = duration;
        this.spans = [.. spans];
        Height = 11;
        VerticalAlignment = VerticalAlignment.Center;
        IsHitTestVisible = false;
        ActualThemeVariantChanged += (_, _) => InvalidateVisual();
    }

    public override void Render(DrawingContext context)
    {
        if (duration <= 0 || Bounds.Width <= 0) return;
        var tones = new IBrush?[8];
        context.DrawRectangle(this.Tone("Track"), null, new Rect(Bounds.Size), 4, 4);
        using var dim = context.PushOpacity(.63);
        double scale = Bounds.Width / duration;
        foreach (var span in spans)
        {
            double from = Math.Clamp(span.From * scale, 0, Bounds.Width);
            double to = Math.Clamp(span.To * scale, from, Bounds.Width);
            if (from == to) continue;
            var ink = tones[span.Color] ??= this.Tone($"Voice{span.Color}");
            context.DrawRectangle(ink, null, new Rect(from, 0, Math.Max(.65, to - from), Bounds.Height), 3, 3);
        }
    }
}

internal sealed class TimelineRuler : Control
{
    private static readonly double[] Steps = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200];
    private readonly double duration;

    public TimelineRuler(double duration)
    {
        this.duration = duration;
        Height = 21;
        IsHitTestVisible = false;
        ActualThemeVariantChanged += (_, _) => InvalidateVisual();
    }

    public override void Render(DrawingContext context)
    {
        if (duration <= 0 || Bounds.Width <= 0) return;
        double minimum = 64 * duration / Bounds.Width;
        double interval = Steps.FirstOrDefault(s => s >= minimum, duration);
        var dim = this.Tone("Dim");
        var line = new Pen(this.Tone("Line"));
        double baseline = Bounds.Height - .5;
        context.DrawLine(line, new Point(0, baseline), new Point(Bounds.Width, baseline));
        for (double time = 0; time < duration; time += interval)
        {
            double x = time / duration * Bounds.Width;
            var text = new FormattedText(Timecode(time), CultureInfo.CurrentCulture, FlowDirection.LeftToRight,
                new Typeface(FontFamily.Default), 10.5, dim);
            if (x + text.Width / 2 > Bounds.Width) break;
            context.DrawLine(line, new Point(x + .5, baseline), new Point(x + .5, baseline - 5));
            context.DrawText(text, new Point(Math.Max(0, x - text.Width / 2), baseline - 6 - text.Height));
        }
    }
}

internal sealed class Playhead(bool expanded = false) : Control
{
    private double fraction;
    public void Move(double position)
    {
        if (fraction == position) return;
        fraction = Math.Clamp(position, 0, 1);
        InvalidateVisual();
    }

    public override void Render(DrawingContext context)
    {
        var brush = this.Tone("Ink");
        var x = Bounds.Width * fraction;
        var top = expanded ? 1 : Bounds.Height / 2 - 10;
        var height = expanded ? Math.Max(1, Bounds.Height - 2) : 20;
        context.DrawRectangle(brush, null, new Rect(x - 1, top, 2, height), 1, 1);
        context.DrawEllipse(brush, null, new Point(x, top + 1), 3.75, 3.75);
    }
}

public sealed partial class MainWindow
{
    private Playhead needle = new();
    private Playhead? laneNeedle;

    private void MovePlayheads(double seconds)
    {
        needle.Move(seconds / length);
        laneNeedle?.Move(seconds / length);
    }

    private Control BuildScrubber(Slider slider)
    {
        var track = new SpeakerTimeline(length, lines.Select(SpanFor));
        laneNeedle = null;
        needle = new Playhead { IsHitTestVisible = false };
        needle.Move(playhead / length);
        slider.Opacity = 0;
        slider.Height = 32;
        slider.MinWidth = 0;
        slider.MinHeight = 0;
        var surface = Box(new Panel { Children = { slider, track, needle, SeekSurface(slider) } }, new Thickness(5, 0), radius: 7);
        surface.BorderThickness = new Thickness(1);
        slider.GotFocus += (_, _) => surface.BorderBrush = surface.Tone("Blue");
        slider.LostFocus += (_, _) => surface.BorderBrush = Brushes.Transparent;
        return surface;
    }

    private Border SeekSurface(Slider slider)
    {
        var touch = new Border { Background = Brushes.Transparent, Cursor = new Cursor(StandardCursorType.Hand) };
        void PointTo(PointerEventArgs e)
        {
            if (touch.Bounds.Width > 0)
                slider.Value = length * Math.Clamp(e.GetPosition(touch).X / touch.Bounds.Width, 0, 1);
        }
        touch.PointerPressed += (_, e) =>
        {
            if (!e.GetCurrentPoint(touch).Properties.IsLeftButtonPressed) return;
            slider.Focus();
            dragging = true;
            e.Pointer.Capture(touch);
            PointTo(e);
            e.Handled = true;
        };
        touch.PointerMoved += (_, e) => { if (dragging && e.Pointer.Captured == touch) PointTo(e); };
        touch.PointerReleased += (_, e) =>
        {
            if (e.Pointer.Captured != touch) return;
            PointTo(e);
            e.Pointer.Capture(null);
            FinishDrag(slider);
        };
        touch.PointerCaptureLost += (_, _) => FinishDrag(slider);
        return touch;
    }

    private SpeechSpan SpanFor(Line line) => new(line.Start, line.End, speakerColors[line.Speaker]);

    private Control ExpandedTimeline(Slider slider)
    {
        var names = Stack(0);
        var tracks = Stack(0);
        var totals = Stack(0);
        const double rowHeight = 22;
        foreach (var group in lines.GroupBy(l => l.Speaker, StringComparer.OrdinalIgnoreCase))
        {
            var voice = group.Key;
            string total = Timecode(group.Sum(l => l.End - l.Start));
            var jump = Btn($"Next turn in timeline by {voice}", () => JumpToSpeaker(voice), "flat");
            jump.Content = Label(voice, 11.5, $"Voice{speakerColors[voice]}", FontWeight.Medium);
            jump.HorizontalContentAlignment = jump.HorizontalAlignment = HorizontalAlignment.Right;
            jump.Padding = new Thickness(4, 0);
            jump.MaxWidth = 140;
            jump.MinHeight = 0;
            jump.Height = rowHeight;
            ToolTip.SetTip(jump, $"Next turn by {voice}");
            names.Children.Add(jump);
            tracks.Children.Add(new Border { Height = rowHeight, Child = new SpeakerTimeline(length, group.Select(SpanFor)) });
            totals.Children.Add(new Border
            {
                Height = rowHeight, HorizontalAlignment = HorizontalAlignment.Right, Child = Label(total, 11, "Dim")
            });
        }
        laneNeedle = new Playhead(expanded: true) { IsHitTestVisible = false };
        laneNeedle.Move(playhead / length);
        var touch = SeekSurface(slider).NameControl("Speaker timeline position");
        var chart = Box(new Panel { Children = { tracks, laneNeedle, touch } }, radius: 5);
        chart.BorderThickness = new Thickness(1);
        slider.GotFocus += (_, _) => chart.BorderBrush = chart.Tone("Blue");
        slider.LostFocus += (_, _) => chart.BorderBrush = Brushes.Transparent;
        var ruler = new TimelineRuler(length) { Margin = new Thickness(1, 0) };
        var chartColumn = Stack(0, ruler, chart);
        var nameColumn = Box(names, new Thickness(0, ruler.Height + 1, 6, 1));
        var timeColumn = Box(Stack(0,
            new Border { Height = ruler.Height + 1, Child = Label("Talk time", 10.5, "Dim") }, totals),
            new Thickness(9, 0, 6, 1));
        return new ScrollViewer { MaxHeight = 150, Content = Columns("Auto,*,Auto", nameColumn, chartColumn, timeColumn) };
    }
}
