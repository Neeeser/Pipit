using System.Diagnostics;
using Avalonia.Controls.Notifications;
using Avalonia.Input;
using Avalonia.Styling;
using Avalonia.Platform.Storage;
using PipitDiagnostics = Pipit.Engine.Diagnostics;

namespace Pipit.Desktop;

public sealed partial class MainWindow : Window
{
    private readonly Profile profile;
    private readonly RecordingDevices devices;
    private readonly LocalSpeech speech;
    private readonly Summaries summaries;
    private Preferences prefs;
    private MeetingArchive archive;
    private MeetingProcessor processor;
    private Recorder recorder;
    private readonly BrowserSignals browser = new();
    private readonly ContentControl page = new();
    private readonly ContentControl banner = new() { IsVisible = false };
    private readonly ContentControl recordingBar = new() { IsVisible = false };
    private readonly ContentControl workBar = new() { IsVisible = false };
    private readonly CancellationTokenSource closing = new();
    private readonly Playback playback = new();
    private readonly DispatcherTimer poll = new() { Interval = TimeSpan.FromMilliseconds(1200) };
    private readonly DispatcherTimer tick = new() { Interval = TimeSpan.FromMilliseconds(180) };
    private readonly bool isolated;
    private bool quitting, readyToClose, initialized;
    private TrayIcon? tray;
    private CancellationTokenSource? receiver;
    private CancellationTokenSource? download;
    private bool busy;
    private DateTimeOffset noticeUntil;
    private bool recordingWarning;
    private readonly Dictionary<string, ProcessingUpdate> progress = [];
    private readonly HashSet<Task> tasks = [];
    private string? chosen;
    private enum Section { Setup, Meetings, People, Settings }
    private Section section;
    public bool CanHide => tray != null && prefs.SetupComplete && prefs.KeepRunning;

    public MainWindow(Profile profile, bool isolated = false, RecordingDevices? devices = null, Summaries? summaries = null)
    {
        this.profile = profile;
        this.summaries = summaries ?? new Summaries(profile);
        this.devices = devices ?? new RecordingDevices();
        this.isolated = isolated;
        Title = "Pipit";
        Icon = AppIcon;
        Width = 1024;
        Height = 702;
        MinWidth = 800;
        MinHeight = 560;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        bool settingsError = false;
        try { prefs = profile.Load(); }
        catch (Exception ex)
        {
            PipitDiagnostics.Record(profile, "startup", ex);
            settingsError = true;
            prefs = new();
        }
        if (!isolated && OperatingSystem.IsMacOS())
        {
            try
            {
                if (MeetingArchive.OverlapsMacArchive(prefs.StorageRoot ?? MeetingArchive.DefaultRoot))
                {
                    prefs = new Preferences { StorageRoot = Path.Combine(profile.DirectoryPath, "Archive") };
                    settingsError = true;
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                PipitDiagnostics.Record(profile, "startup", ex);
                prefs = new Preferences { StorageRoot = Path.Combine(profile.DirectoryPath, "Archive") };
                settingsError = true;
            }
        }
        ApplyTheme();
        archive = NewArchive();
        speech = new LocalSpeech(profile.Models, Path.Combine(profile.DirectoryPath, "Voices"));
        (recorder, processor) = CreateServices();
        Content = Rows("Auto,Auto,*,Auto", recordingBar, banner, page, workBar);
        if (!isolated && OperatingSystem.IsWindows()) SetupTray();
        Opened += (_, _) =>
        {
            if (initialized) return;
            initialized = true;
            if (prefs.SetupComplete)
            {
                OpenLibrary();
                StartServices();
            }
            else ShowSetup();
            if (settingsError) Notice("Pipit couldn’t read your settings. Review them before enabling recording.", true);
        };
        Closing += OnClosing;
        KeyDown += Keyboard;
        poll.Tick += (_, _) => Run(recorder.TickAsync, "detect");
        tick.Tick += (_, _) =>
        {
            if (banner.IsVisible && noticeUntil < DateTimeOffset.UtcNow) banner.IsVisible = false;
            if (recorder.Running) UpdateCapture();
            if (playing) Do(UpdatePlayer, "playback");
        };
        tick.Start();
    }

    private MeetingArchive NewArchive() => new(prefs.StorageRoot ??
        (isolated ? Path.Combine(profile.DirectoryPath, "Archive") : MeetingArchive.DefaultRoot));

    private (Recorder, MeetingProcessor) CreateServices()
    {
        Recorder? capture = null;
        var service = new MeetingProcessor(archive, speech, profile, () => prefs,
            () => capture?.Running == true || capture?.Starting == true);
        service.Update += update => Dispatcher.UIThread.Post(() =>
        {
            if (quitting || service != processor) return;
            if (update.Finished)
            {
                progress.Remove(update.Id);
                if (section == Section.Meetings)
                {
                    if (parts.Any(part => part.Meeting.Id == update.Id) && visible != null) Refresh(visible);
                    else Reload(chosen);
                }
                if (prefs.Notify || update.Problem) Notice(update.Message, update.Problem);
            }
            else progress[update.Id] = update;
            ShowProgress();
        });
        capture = new Recorder(archive, profile, browser, () => prefs, service.NewRecording, devices);
        capture.Warning += RecordingWarning;
        capture.Started += RecordingStarted;
        capture.Stopped += RecordingStopped;
        return (capture, service);
    }

    private void StartServices()
    {
        if (!isolated)
        {
            if (prefs.BrowserDetection) Listen();
            poll.Start();
        }
        Run(() => Task.Run(processor.Resume), "archive");
    }

    private void Listen()
    {
        if (isolated || receiver != null) return;
        receiver = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        _ = BrowserHost.ListenAsync(browser, receiver.Token);
    }

    private void ApplyTheme()
    {
        if (Application.Current is { } app)
            app.RequestedThemeVariant = prefs.Appearance switch
            {
                Appearance.Dark => ThemeVariant.Dark,
                Appearance.Light => ThemeVariant.Light,
                _ => ThemeVariant.Default
            };
    }

    private void SetupTray()
    {
        var menu = new NativeMenu();
        void Add(string label, Action action)
        {
            var item = new NativeMenuItem(label);
            item.Click += (_, _) => action();
            menu.Add(item);
        }
        Add("Open Pipit", Reveal);
        Add("Record…", () => { Reveal(); if (prefs.SetupComplete && !recorder.Running) Run(RecordDialog, "capture"); });
        Add("Pause or resume recording", () => Run(recorder.PauseOrResumeAsync, "capture"));
        Add("Stop recording", () => Run(recorder.StopAsync, "capture"));
        Add("Quit Pipit", () => _ = Catch(ExitAsync, "shutdown"));
        tray = new TrayIcon { Icon = Icon, Menu = menu, ToolTipText = "Pipit", IsVisible = true };
        tray.Clicked += (_, _) => Reveal();
    }

    public void Reveal()
    {
        if (!IsVisible) Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
    }

    private void Keyboard(object? sender, KeyEventArgs args)
    {
        if (args.Handled || !prefs.SetupComplete || !page.IsEnabled) return;
        if (args.KeyModifiers is KeyModifiers.Control or KeyModifiers.Meta)
        {
            switch (args.Key)
            {
                case Key.F when section == Section.Meetings: ShowSidebar(true); search.Focus(); search.SelectAll(); break;
                case Key.O: Run(Import, "import"); break;
                case Key.R when !recorder.Running: Run(RecordDialog, "capture"); break;
                case Key.OemComma: ShowSettings(); break;
                case Key.M: OpenLibrary(); break;
                default: return;
            }
        }
        else if (args.Key == Key.Space && args.Source is not (TextBox or Button or ComboBox or Slider) &&
            section == Section.Meetings && canPlay) TogglePlay();
        else return;
        args.Handled = true;
    }

    private void OnClosing(object? sender, WindowClosingEventArgs e)
    {
        if (readyToClose) return;
        e.Cancel = true;
        if (quitting) return;
        if (CanHide && !e.IsProgrammatic)
        {
            Hide();
            return;
        }
        _ = Catch(ExitAsync, "shutdown");
    }

    internal Task<bool> ConfirmRecordingExit()
    {
        Reveal();
        return Confirm("Stop recording and quit?",
            "Pipit will save the audio and finish processing next time you open it.", "Stop and quit");
    }

    public async Task ExitAsync()
    {
        if (quitting) return;
        if (recorder.Running && !await ConfirmRecordingExit()) return;
        if (!SavePendingNotes()) return;
        quitting = true;
        poll.Stop();
        tick.Stop();
        closing.Cancel();
        playback.Dispose();
        CloseLive();
        try { await recorder.DisposeAsync(); }
        catch (Exception ex)
        {
            PipitDiagnostics.Record(profile, "save_failure", ex);
            if (!isolated)
            {
                Reveal();
                await Dialog("Pipit couldn’t finish saving", Hint("Check the meeting folder and available disk space. Open Pipit again to recover any saved audio."), "Quit");
            }
        }
        try { await processor.DisposeAsync(); }
        catch (Exception ex) { PipitDiagnostics.Record(profile, "shutdown", ex); }
        try { await Task.WhenAll(tasks.ToArray()); }
        catch (Exception ex) { PipitDiagnostics.Record(profile, "shutdown", ex); }
        tray?.Dispose();
        receiver?.Dispose();
        readyToClose = true;
        Close();
    }

    private void Run(Func<Task> work, string operation = "ui")
    {
        if (quitting) return;
        var task = Catch(work, operation);
        tasks.Add(task);
        _ = ForgetWhenDone(task);
    }

    private async Task ForgetWhenDone(Task task)
    {
        await task;
        tasks.Remove(task);
    }

    private async Task Catch(Func<Task> work, string operation)
    {
        try { await work(); }
        catch (OperationCanceledException) when (quitting || operation == "models") { }
        catch (Exception ex)
        {
            PipitDiagnostics.Record(profile, operation, ex);
            string safe = ex is LocalModelRequiredException ? ex.Message : operation switch
            {
                "models" => "Couldn’t install speech models. Check your connection and disk space, then retry.",
                "import" => "Couldn’t import the recording. Choose a supported audio file and check available space.",
                "playback" => "Pipit couldn’t play the recording. Check your audio output and the recording file.",
                "capture" => "Recording couldn’t start or continue. Check the microphone permission and audio devices.",
                "voice" => "Pipit couldn’t save this voice. Choose a longer recording and check your speech models.",
                "summary" => "Couldn’t generate the summary. Check the provider, model and connection in Settings.",
                "live" => "Live transcription stopped. The recording can continue without live text.",
                "browser" => "Couldn’t connect the browser. Check its extension settings and try again.",
                "archive" => "Couldn’t update the meeting. Check the folder and try again.",
                _ => "Pipit couldn’t complete the action. Check your settings and try again."
            };
            Notice(safe, true);
        }
    }

    private void Do(Action work, string operation = "ui") => Run(() => { work(); return Task.CompletedTask; }, operation);

    internal void RecordingWarning(string message)
    {
        Notice(message, true);
        recordingWarning = true;
    }

    internal void Notice(string message, bool problem = false)
    {
        // A failed capture can still emit normal stop and processing updates.
        if (!problem && recordingWarning && banner.IsVisible) return;
        recordingWarning = false;
        noticeUntil = problem ? DateTimeOffset.MaxValue : DateTimeOffset.UtcNow.AddSeconds(6);
        banner.Content = Box(Columns("*,Auto", Label(message, 14, problem ? "Red" : "Ink", wrap: true),
            IconButton("Dismiss", "close", () => banner.IsVisible = false)), new Thickness(20, 6), problem ? "SoftRed" : "Select");
        banner.IsVisible = true;
        if (problem && !IsVisible && !quitting) Reveal();
    }

    private void ShowProgress()
    {
        var update = progress.Values.FirstOrDefault();
        workBar.IsVisible = update != null;
        if (update == null) return;
        workBar.Content = Box(Columns("*,240", Label(update.Message, 13),
            new ProgressBar { Minimum = 0, Maximum = 1, Value = update.Progress ?? 0,
                IsIndeterminate = update.Progress == null, Height = 5, VerticalAlignment = VerticalAlignment.Center }),
            new Thickness(20, 10), "Side");
    }

    private async Task<bool> Dialog(string title, Control content, string action, bool danger = false, string cancel = "Cancel",
        IObservable<bool>? enabled = null)
    {
        var dialog = new Window
        {
            Icon = Icon, Title = "Pipit", Width = 470, SizeToContent = SizeToContent.Height,
            MaxHeight = 650, CanResize = false, ShowInTaskbar = false, WindowStartupLocation = WindowStartupLocation.CenterOwner
        };
        var accept = Btn(action, () => dialog.Close(true), danger ? "stop" : "primary");
        accept.IsDefault = !danger;
        if (enabled != null) accept.Bind(IsEnabledProperty, enabled);
        var reject = Btn(cancel, () => dialog.Close(false), "flat");
        reject.IsCancel = true;
        var buttons = Row(10, reject, accept);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        dialog.Content = Box(Stack(19, Heading(title, 20), new ScrollViewer { Content = content, MaxHeight = 390 }, buttons), new Thickness(24));
        return await dialog.ShowDialog<bool>(this);
    }

    private Task<bool> Confirm(string title, string message, string action, bool danger = false) =>
        Dialog(title, Hint(message), action, danger);

    private async Task<string?> Prompt(string title, string prompt, string current, string action = "Save")
    {
        var input = Field(prompt, current);
        input.AttachedToVisualTree += (_, _) => Dispatcher.UIThread.Post(() => { input.Focus(); input.SelectAll(); });
        if (!await Dialog(title, input, action) || string.IsNullOrWhiteSpace(input.Text)) return null;
        return input.Text.Trim();
    }

    private static void OpenPath(string path) => Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
}
