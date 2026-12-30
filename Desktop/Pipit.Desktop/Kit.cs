global using Avalonia;
global using Avalonia.Controls;
global using Avalonia.Layout;
global using Avalonia.Media;
global using Avalonia.Threading;
global using Pipit.Archive;
global using Pipit.Engine;
global using Pipit.Capture;
global using Pipit.CloudSpeech;
global using Pipit.Speech;
global using static Pipit.Desktop.Kit;
using Avalonia.Automation;
using Avalonia.Controls.Primitives;
using Avalonia.Media.Imaging;
using Avalonia.Platform;

namespace Pipit.Desktop;

internal static class Kit
{
    public static readonly Bitmap Bird = new(AssetLoader.Open(new Uri("avares://Pipit/Assets/Bird.png")));
    public static readonly WindowIcon AppIcon = new(AssetLoader.Open(new Uri("avares://Pipit/Assets/Pipit.ico")));

    public static T ColorFrom<T>(this T control, AvaloniaProperty property, string key) where T : Control
    {
        control.Bind(property, control.GetResourceObservable(key));
        return control;
    }

    public static IBrush Tone(this Control owner, string key) =>
        owner.TryFindResource(key, owner.ActualThemeVariant, out var value) && value is IBrush brush ? brush : Brushes.Transparent;

    public static TextBlock Label(string value, double size = 14, string? color = "Ink", FontWeight? weight = null,
        bool wrap = false)
    {
        var text = new TextBlock
        {
            Text = value, FontSize = size, FontWeight = weight ?? FontWeight.Normal,
            TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
            TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center
        };
        if (color != null) text.ColorFrom(TextBlock.ForegroundProperty, color);
        return text;
    }

    public static TextBlock Heading(string label, double size = 22) => Label(label, size, "Ink", FontWeight.SemiBold, true);
    public static TextBlock Hint(string label) => Label(label, 13, "Dim", wrap: true);
    public static Image Logo(double size = 36) => new() { Source = Bird, Width = size, Height = size, Stretch = Stretch.Uniform };

    public static StackPanel Stack(double space, params Control[] controls)
    {
        var stack = new StackPanel { Spacing = space };
        stack.Children.AddRange(controls);
        return stack;
    }

    public static StackPanel Row(double space, params Control[] controls)
    {
        var row = Stack(space, controls);
        row.Orientation = Orientation.Horizontal;
        row.VerticalAlignment = VerticalAlignment.Center;
        return row;
    }

    public static Grid Columns(string widths, params Control[] cells)
    {
        var grid = new Grid { ColumnDefinitions = new ColumnDefinitions(widths) };
        for (int i = 0; i < cells.Length; i++)
        {
            Grid.SetColumn(cells[i], i);
            grid.Children.Add(cells[i]);
        }
        return grid;
    }

    public static Grid Rows(string heights, params Control[] cells)
    {
        var grid = new Grid { RowDefinitions = new RowDefinitions(heights) };
        for (int i = 0; i < cells.Length; i++)
        {
            Grid.SetRow(cells[i], i);
            grid.Children.Add(cells[i]);
        }
        return grid;
    }

    public static Border Box(Control child, Thickness padding = default, string? background = null, double radius = 0,
        Thickness border = default)
    {
        var box = new Border { Child = child, Padding = padding, CornerRadius = new CornerRadius(radius), BorderThickness = border };
        if (background != null) box.ColorFrom(Border.BackgroundProperty, background);
        if (border != default) box.ColorFrom(Border.BorderBrushProperty, "Line");
        return box;
    }

    public static Border Rule() => Box(new Panel { Height = 1 }, background: "Line");

    public static T NameControl<T>(this T control, string label) where T : Control
    {
        AutomationProperties.SetName(control, label);
        return control;
    }

    public static TextBox Field(string prompt, string? value = null) => new TextBox
    {
        Watermark = prompt, Text = value, HorizontalAlignment = HorizontalAlignment.Stretch
    }.NameControl(prompt);

    public static ComboBox Choice(string prompt, IEnumerable<string> options, int selected)
    {
        return new ComboBox { ItemsSource = options.ToList(), SelectedIndex = selected,
            HorizontalAlignment = HorizontalAlignment.Stretch }.NameControl(prompt);
    }

    public static CheckBox Check(string label, bool value) =>
        new CheckBox { Content = Label(label, wrap: true), IsChecked = value }.NameControl(label);

    public static string Timecode(double seconds)
    {
        var ts = TimeSpan.FromSeconds(Math.Max(0, Math.Floor(seconds)));
        return ts.TotalHours >= 1 ? $"{(int)ts.TotalHours}:{ts.Minutes:00}:{ts.Seconds:00}" : $"{ts.Minutes}:{ts.Seconds:00}";
    }

    public static string SourceName(string source) => source switch
    {
        "google_meet" => "Google Meet", "teams" => "Teams", "slack_huddle" => "Slack huddle",
        "zoom" => "Zoom", "discord" => "Discord", "facetime" => "FaceTime", "in_person" => "In person",
        "imported" => "Imported", "generic_call" => "Call", _ => "Manual recording"
    };

    private static string PathOf(string key) => key switch
    {
        "panel" => "M5 4H19Q22 4 22 7V17Q22 20 19 20H5Q2 20 2 17V7Q2 4 5 4Z M9 4V20",
        "list" => "M3 5H4 M3 12H4 M3 19H4 M9 5H21 M9 12H21 M9 19H21",
        "filter" => "M3 5H21 M6 12H18 M10 19H14",
        "lanes" => "M3 5H14 M8 10H21 M3 15H11 M10 20H17",
        "video" => "M4 5H13Q15 5 15 7V17Q15 19 13 19H4Q2 19 2 17V7Q2 5 4 5Z M15 10L22 6V18L15 14",
        "chat" => "M4 3H15Q17 3 17 5V12Q17 14 15 14H7L2 18V5Q2 3 4 3Z M9 17V18Q9 19 11 19H17L22 22V10Q22 8 20 8",
        "trim" => "M6 3A3 3 0 1 0 6.01 3Z M6 15A3 3 0 1 0 6.01 15Z M8 8L21 20 M8 16L21 4",
        "down" => "M5 9L12 16L19 9",
        "skip15" => "M20 10A9 9 0 1 1 13 4H20 M16 1L20 4L16 7",
        "back15" => "M4 10A9 9 0 1 0 11 4H4 M8 1L4 4L8 7",
        "add" => "M12 4V20 M4 12H20",
        "settings" => "M3 6H9 M14 6H21 M3 12H14 M19 12H21 M3 18H5 M10 18H21 M9 4H14V8H9Z M14 10H19V14H14Z M5 16H10V20H5Z",
        "record" => "M12 3 A9 9 0 1 0 12.01 3Z M12 9 A3 3 0 1 0 12.01 9Z",
        "stop" => "M5 5H19V19H5Z",
        "pause" => "M8 5V19 M16 5V19",
        "play" => "M6 4L19 12L6 20Z",
        "next" => "M8 5L15 12L8 19",
        "back" => "M15 5L8 12L15 19",
        "skip" => "M4 6L12 12L4 18Z M13 6L21 12L13 18Z",
        "rewind" => "M20 6L12 12L20 18Z M11 6L3 12L11 18Z",
        "import" => "M4 14V20H20V14 M12 3V15 M7 10L12 15L17 10",
        "more" => "M3 12H4 M11 12H12 M19 12H20",
        "edit" => "M4 16L16 4L20 8L8 20H4Z M13 7L17 11",
        "folder" => "M2 6Q2 4 4 4H9L12 7H20Q22 7 22 9V18Q22 20 20 20H4Q2 20 2 18Z",
        "people" => "M9 4A3.5 3.5 0 1 0 9.01 4Z M2 20V18Q2 14 9 14Q16 14 16 18V20 M16 5Q21 8 16 11 M18 14Q22 15 22 20",
        "mic" => "M9 6A3 3 0 0 1 15 6V11A3 3 0 0 1 9 11Z M5 11A7 7 0 0 0 19 11 M12 18V22 M9 22H15",
        "wave" => "M3 10V14 M7.5 6V18 M12 3V21 M16.5 8V16 M21 10V14",
        "search" => "M10 3A7 7 0 1 0 10.01 3Z M15 15L21 21",
        "mark" => "M6 4H18V21L12 16L6 21Z",
        "close" => "M5 5L19 19 M5 19L19 5",
        "check" => "M4 12L10 18L20 6",
        "copy" => "M8 8H20V21H8Z M4 16V3H16",
        "calendar" => "M3 6H21V20H3Z M3 10H21 M8 3V7 M16 3V7",
        _ => throw new ArgumentException(nameof(key))
    };

    public static Control Glyph(string key, string color = "Dim", double size = 18)
    {
        var path = new Avalonia.Controls.Shapes.Path
        {
            Data = Geometry.Parse(PathOf(key)), StrokeThickness = key == "more" ? 3.6 : 1.8,
            StrokeLineCap = PenLineCap.Round,
            Width = 24, Height = 24
        };
        if (color == "White") path.Stroke = Brushes.White;
        else path.ColorFrom(Avalonia.Controls.Shapes.Shape.StrokeProperty, color);
        if (key is "play" or "stop") path.Bind(Avalonia.Controls.Shapes.Shape.FillProperty, path.GetObservable(Avalonia.Controls.Shapes.Shape.StrokeProperty));
        return new Viewbox { Child = path, Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center };
    }

    public static Button Btn(string text, Action click, string style = "", string? icon = null, bool iconOnly = false)
    {
        var button = new Button { Content = text }.NameControl(text);
        if (style.Length != 0) button.Classes.AddRange(style.Split(' '));
        if (icon != null)
        {
            var image = Glyph(icon, style is "primary" or "stop" ? "White" : style.Contains("selected") ? "Blue" : "Ink");
            if (iconOnly)
            {
                button.Content = image;
                ToolTip.SetTip(button, text);
            }
            else button.Content = Row(7, image, Label(text, 14, null, FontWeight.Medium));
        }
        button.Click += (_, _) => click();
        return button;
    }

    public static Button IconButton(string text, string icon, Action click) => Btn(text, click, "flat", icon, true);

    public static Button Tool(string name, string icon, Action click, string tone = "Dim")
    {
        var button = Btn(name, click, "flat tool");
        button.Content = Glyph(icon, tone, 17);
        ToolTip.SetTip(button, name);
        return button;
    }

    public static Border Group(params Control[] buttons) =>
        Box(Row(1, buttons), new Thickness(3), "Controls", 9);

    public static string Duration(double seconds)
    {
        if (seconds < 60) return $"{(int)seconds}s";
        var minutes = (long)seconds / 60;
        return minutes < 60 ? $"{minutes}m" : $"{minutes / 60}h {minutes % 60}m";
    }

    public static void Menu(Control control, params (string Text, Action Click)[] items)
    {
        var menu = new ContextMenu();
        foreach (var (title, action) in items)
        {
            var item = new MenuItem { Header = title };
            item.Click += (_, _) => action();
            menu.Items.Add(item);
        }
        menu.Placement = PlacementMode.BottomEdgeAlignedRight;
        menu.Open(control);
    }
}
