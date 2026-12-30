using Avalonia.Platform.Storage;
using Avalonia.Input;
using Avalonia.Controls.Primitives;
using System.Diagnostics;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private CancellationTokenSource? liveStop;
    private readonly Queue<SpeechTurn> liveTurns = new();
    private Window? liveWindow;
    private StackPanel liveRows = new();
    private ScrollViewer? liveScroll;
    private TextBlock durationLabel = new();
    private TextBlock capturedTitle = new();
    private TextBlock warningLabel = new();
    private ProgressBar micLevel = new();
    private ProgressBar systemLevel = new();
    private Button pause = new();
    private Button record = new();

    private async Task Import()
    {
        if (busy) return;
        var selections = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
        {
            Title = "Import a recording", AllowMultiple = true,
            FileTypeFilter = [new("Recordings") { Patterns = ["*.wav", "*.m4a", "*.aac", "*.mp3", "*.flac", "*.mp4", "*.wma", "*.mov"] },
                FilePickerFileTypes.All]
        });
        if (selections.Count == 0) return;
        busy = true;
        try
        {
            string? id = null;
            foreach (var selection in selections)
            {
                string? path = selection.TryGetLocalPath();
                if (path == null) continue;
                Notice("Importing recording…");
                var imported = await processor.ImportAsync(path, closing.Token);
                id = imported.Id;
            }
            if (id != null) { chosen = id; AllMeetings(); }
        }
        finally { busy = false; }
    }

    private async Task RecordDialog()
    {
        if (isolated && devices.GetType() == typeof(RecordingDevices) || recorder.Running || recorder.Starting || !prefs.SetupComplete) return;
        var name = Field("Meeting title (optional)");
        var names = new List<string> { "In person · Microphone only", "Call · Microphone and all computer audio" };
        var apps = new List<AudioApplication>();
        if (!OperatingSystem.IsMacOS())
        {
            try
            {
                apps.AddRange(await devices.Outputs(closing.Token));
                foreach (var c in browser.Current(devices.Now))
                    if (c.App.ProcessStartedUtc is DateTime started && devices.IsCurrentBrowser(c.App) &&
                        !apps.Any(a => a.ProcessId == c.App.ProcessId))
                        apps.Add(new AudioApplication(c.App.AppName, c.App.ProcessId, started));
                var duplicates = apps.GroupBy(app => app.Name, StringComparer.CurrentCultureIgnoreCase)
                    .Where(group => group.Count() > 1).Select(group => group.Key).ToHashSet(StringComparer.CurrentCultureIgnoreCase);
                names.AddRange(apps.Select(a => "Call · Microphone and " + a.Name +
                    (duplicates.Contains(a.Name) ? $" (process {a.ProcessId})" : "")));
            }
            catch (Exception ex) { Pipit.Engine.Diagnostics.Record(profile, "detect", ex); }
        }
        var choice = Choice("What to record", names, 0);
        var hint = Hint("");
        void Describe()
        {
            hint.Text = choice.SelectedIndex switch
            {
                0 => "Records the room through your microphone.",
                1 => "Records your microphone and audio from all other apps, including notifications.",
                _ => "Records your microphone and audio from the selected app. Other tabs in that app can be heard."
            };
        }
        choice.SelectionChanged += (_, _) => Describe();
        Describe();
        if (!await Dialog("New recording", Stack(14, name, choice, hint, Hint("Tell everyone before recording.")), "Start recording")) return;
        if (recorder.Running || recorder.Starting) return;
        StopPlayer();
        var index = choice.SelectedIndex;
        var mode = index switch { 0 => CaptureMode.MicrophoneOnly, 1 => CaptureMode.AllApplications, _ => CaptureMode.Application };
        Notice("Opening audio devices…");
        var app = index > 1 ? apps[index - 2] : null;
        await recorder.StartAsync(mode, app?.ProcessId, name.Text ?? "", app?.StartedUtc);
    }

    private static ProgressBar Level(string name) => new ProgressBar
    {
        Minimum = 0, Maximum = 1, Width = 74, Height = 6, VerticalAlignment = VerticalAlignment.Center,
        CornerRadius = new CornerRadius(3)
    }.NameControl(name);

    private void RecordingStarted(Meeting meeting)
    {
        StopPlayer();
        banner.IsVisible = false;
        record.IsEnabled = false;
        liveTurns.Clear();
        micLevel = Level("Microphone level");
        systemLevel = Level("Call audio level");
        capturedTitle = Label("Recording", 14, "Red", FontWeight.SemiBold);
        durationLabel = Label("0:00", 14, "Ink", FontWeight.SemiBold);
        warningLabel = Label("", 13, "Red", wrap: true);
        pause = Btn("Pause", () => Run(recorder.PauseOrResumeAsync, "capture"));
        var meters = Row(8, Glyph("mic"), micLevel);
        if (meeting.Source != "in_person") meters.Children.AddRange([Glyph("wave"), systemLevel]);
        var controls = Row(8, pause,
            IconButton("Add bookmark", "mark", () => Do(() =>
            {
                recorder.Mark("Bookmark");
                Notice("Bookmark added.");
            }, "capture")),
            Btn("Live transcript", ShowLive, "", "wave"),
            Btn("Stop", () => Run(recorder.StopAsync, "capture"), "stop", "stop"));
        recordingBar.Content = Box(Stack(5, Columns("Auto,*,Auto",
            Row(10, Glyph("record", "Red", 22), capturedTitle, durationLabel),
            Box(meters, new Thickness(18, 0)), controls), warningLabel),
            new Thickness(22, 12), "SoftRed");
        recordingBar.IsVisible = true;
        if (tray != null) tray.ToolTipText = "Pipit · Recording";
        if (!IsVisible && !isolated) Reveal();
        if (prefs.LiveText && speech.IsInstalled) BeginLive(meeting);
        if (section == Section.Meetings) Reload(meeting.Id);
    }

    private void BeginLive(Meeting meeting)
    {
        liveStop = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        var stop = liveStop;
        var sink = new Progress<SpeechTurn>(turn =>
        {
            if (stop.IsCancellationRequested || recorder.Current?.Id != meeting.Id) return;
            if (liveTurns.Count == 250) liveTurns.Dequeue();
            liveTurns.Enqueue(turn);
            if (liveWindow != null) AddLiveRow(turn);
        });
        Run(async () =>
        {
            try { await speech.ListenAsync(MeetingProcessor.Request(meeting, prefs), sink, stop.Token); }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
            catch
            {
                if (liveWindow != null && liveStop == stop)
                    liveRows.Children.Add(Hint("Live transcription stopped. Reopen this window to retry."));
                throw;
            }
            finally { stop.Dispose(); if (liveStop == stop) liveStop = null; }
        }, "live");
    }

    private void AddLiveRow(SpeechTurn turn)
    {
        if (liveRows.Children.Count == 1 && liveRows.Children[0].Name == "Waiting") liveRows.Children.Clear();
        liveRows.Children.Add(Stack(4, Row(8, Label(turn.Speaker, 13, "Blue", FontWeight.SemiBold),
            Label(Timecode(turn.StartSeconds), 12, "Dim")), Label(turn.Text, 16, wrap: true)));
        if (liveRows.Children.Count > 250) liveRows.Children.RemoveAt(0);
        Dispatcher.UIThread.Post(() => liveScroll?.ScrollToEnd(), DispatcherPriority.Background);
    }

    private void ShowLive()
    {
        if (liveWindow != null) { liveWindow.Activate(); return; }
        if (recorder.Current is not { } meeting) return;
        if (!speech.IsInstalled) { ShowSettings("Transcription"); Notice("Download speech models to use live transcription."); return; }
        if (liveStop == null) BeginLive(meeting);
        liveRows = Stack(17);
        liveScroll = new ScrollViewer { Content = liveRows };
        var pin = Check("Keep on top", true);
        var box = new Window
        {
            Title = "Pipit · Live transcript", Icon = Icon, Width = 490, Height = 390,
            MinWidth = 370, MinHeight = 220, Topmost = true,
            Content = Box(Rows("*,Auto", liveScroll, Columns("*,Auto", pin, Btn("Stop recording",
                () => Run(recorder.StopAsync, "capture"), "stop"))), new Thickness(18))
        };
        pin.IsCheckedChanged += (_, _) => box.Topmost = pin.IsChecked == true;
        liveWindow = box;
        box.Closed += (_, _) => { liveWindow = null; liveScroll = null; };
        if (liveTurns.Count == 0) liveRows.Children.Add(new TextBlock { Name = "Waiting", Text = "Listening for speech…" });
        foreach (var turn in liveTurns) AddLiveRow(turn);
        box.Show();
    }

    private void CloseLive()
    {
        liveStop?.Cancel();
        liveStop = null;
        liveWindow?.Close();
        liveTurns.Clear();
    }

    private void UpdateCapture()
    {
        if (recorder.Status is not { } status) return;
        durationLabel.Text = Timecode(status.Duration.TotalSeconds);
        capturedTitle.Text = status.Paused ? "Paused" : "Recording";
        string action = status.Paused ? "Resume" : "Pause";
        if (!Equals(pause.Content, action))
        {
            pause.Content = action;
            pause.NameControl(action);
        }
        micLevel.Value = status.Paused ? 0 : Math.Sqrt(Math.Max(0, status.MicrophoneLevel));
        systemLevel.Value = status.Paused ? 0 : Math.Sqrt(Math.Max(0, status.SystemLevel));
        warningLabel.Text = status.Warning ?? (recorder.OtherAudio ? "Another tab is playing audio. It may be heard in this recording." : "");
        warningLabel.IsVisible = warningLabel.Text.Length > 0;
        if (tray != null && tray.ToolTipText != "Pipit · " + capturedTitle.Text) tray.ToolTipText = "Pipit · " + capturedTitle.Text;
    }

    private void RecordingStopped(Meeting meeting)
    {
        CloseLive();
        if (tray != null) tray.ToolTipText = "Pipit";
        recordingBar.IsVisible = false;
        record.IsEnabled = true;
        if (section == Section.Meetings && !quitting) Reload(meeting.Id);
        if (prefs.Notify) Notice("Recording stopped. Saving audio…");
    }
}
