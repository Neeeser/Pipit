using Avalonia.Platform.Storage;
using System.Diagnostics;
using PipitDiagnostics = Pipit.Engine.Diagnostics;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private ContentControl modelBox = new();
    private SpeechProgress? installing;
    private bool modelError;

    private TextBlock? setupProgress;
    private Preferences? setupDraft;

    private void ShowSetup(bool detection = false)
    {
        section = Section.Setup;
        var draft = setupDraft ??= prefs;
        var fields = Stack(22);
        fields.MaxWidth = 620;
        fields.Margin = new Thickness(32, 28);
        fields.HorizontalAlignment = HorizontalAlignment.Stretch;
        var navigation = Stack(5);
        navigation.Children.Add(Box(Heading("Setup", 21), new Thickness(11, 8, 0, 16)));
        var progress = setupProgress = Hint("");
        progress.Margin = new Thickness(10, 8);
        var automatic = Check("Record supported calls automatically", draft.Automatic);
        var extension = Check("Connect the Pipit browser extension", draft.BrowserDetection);
        var login = Check("Start Pipit when I sign in", draft.StartAtLogin);
        var local = Field("Your speaker label", draft.LocalName);
        Preferences Choices() => draft with
        {
            Automatic = automatic.IsChecked == true && !OperatingSystem.IsMacOS(),
            BrowserDetection = extension.IsChecked == true && !OperatingSystem.IsMacOS(),
            StartAtLogin = login.IsChecked == true && OperatingSystem.IsWindows(),
            LocalName = string.IsNullOrWhiteSpace(local.Text) ? "You" : local.Text.Trim()
        };
        void Go(bool next)
        {
            if (detection == next) return;
            if (detection) setupDraft = Choices();
            ShowSetup(next);
        }
        foreach (var (label, step, icon) in new[] { ("Transcription", false, "wave"), ("Recording", true, "mic") })
        {
            var jump = Btn(label, () => Go(step), step == detection ? "flat selected" : "flat", icon);
            jump.HorizontalAlignment = HorizontalAlignment.Stretch;
            jump.HorizontalContentAlignment = HorizontalAlignment.Left;
            navigation.Children.Add(jump);
        }
        var rail = Box(Rows("Auto,*,Auto", navigation, new Panel(), progress),
            new Thickness(12, 15), "Side", border: new Thickness(0, 0, 1, 0));
        var back = Btn("Back", () => Go(false), "flat", "back");
        back.IsVisible = detection;
        var next = Btn("Continue", () => Go(true), "primary");
        modelBox = new ContentControl();
        if (!detection)
        {
            var bird = Logo(72);
            bird.HorizontalAlignment = HorizontalAlignment.Left;
            fields.Children.Add(Stack(12, bird, Heading("Welcome to Pipit", 24),
                Label("Record a call or import audio. Pipit saves your recordings, transcripts and notes in ordinary folders.", 14, "Dim", wrap: true)));
            fields.Children.Add(Stack(9, Heading("Offline transcription", 17),
                Hint("Download the speech models to turn recordings into text and tell speakers apart. You can record while they download."), modelBox));
            fields.Children.Add(Stack(6, Heading("Meeting folder", 16), Hint(archive.Root)));
        }
        else
        {
            fields.Children.Add(Stack(9, Heading("Choose when to record", 24),
                Hint("Pipit records your microphone and the call app’s audio. Tell everyone before you record.")));
            if (!OperatingSystem.IsMacOS())
            {
                fields.Children.Add(Stack(4, automatic, Hint("Pipit starts recording when it detects a supported call and stops after you leave.")));
                fields.Children.Add(Stack(4, extension, Hint("The extension reads call status, meeting titles and participant names on supported sites. Audio from other tabs in the same browser may be included.")));
            }
            if (OperatingSystem.IsWindows())
            {
                fields.Children.Add(login);
                fields.Children.Add(Stack(9, Heading("Microphone access", 16),
                    Hint("In Windows Settings, allow desktop apps to use the microphone."),
                    Btn("Open microphone privacy settings", () => Do(() => OpenPath("ms-settings:privacy-microphone")), "", "mic")));
            }
            else if (OperatingSystem.IsLinux())
                fields.Children.Add(Stack(6, Heading("Audio devices", 16),
                    Hint("Choose your microphone in Sound settings. To record calls, use PipeWire or PulseAudio.")));
            fields.Children.Add(Stack(7, Label("Your name in transcripts"), local));
            next = Btn("Open Pipit", () => Run(async () =>
            {
                if (!await SaveSettings(Choices() with { SetupComplete = true })) return;
                setupProgress = null;
                setupDraft = null;
                StartServices();
                if (prefs.BrowserDetection) ShowSettings("Browsers");
                else OpenLibrary();
            }, "startup"), "primary");
        }
        UpdateModels();
        var footer = Box(Columns("Auto,*,Auto", back, new Panel(), next),
            new Thickness(24, 14), border: new Thickness(0, 1, 0, 0));
        page.Content = Columns("228,*", rail, Rows("*,Auto", new ScrollViewer { Content = fields }, footer));
    }

    private void UpdateModels()
    {
        if (setupProgress != null)
            setupProgress.Text = download != null ? $"Speech models · {installing?.Fraction ?? 0:P0}" :
                modelError ? "Download interrupted" : speech.IsInstalled ? "Speech models ready" : "";
        if (download != null)
        {
            var bar = new ProgressBar { Maximum = 1, Value = installing?.Fraction ?? 0, Height = 6 };
            var label = Label($"{installing?.Message ?? "Preparing download"}   {installing?.Fraction ?? 0:P0}", 13, "Dim");
            modelBox.Content = Box(Stack(8, Columns("*,Auto", label, Btn("Cancel", () => download?.Cancel(), "flat")), bar),
                new Thickness(16), "Side", 12);
            return;
        }
        bool installed = speech.IsInstalled;
        var description = installed ? "Ready to transcribe offline" :
            modelError ? "Download interrupted" : "Download speech models";
        var button = Btn(installed ? "Verify" : modelError ? "Retry" : "Download", () => Run(Install, "models"),
            installed ? "" : "primary");
        modelBox.Content = Box(Columns("*,Auto", Stack(4, Label(description, 14, installed ? "Green" : "Ink", FontWeight.SemiBold),
            Hint($"{speech.DownloadBytes / 1000000.0:N0} MB  ·  Speech and speakers")), button), new Thickness(16), "Side", 12);
    }

    private async Task Install()
    {
        if (download != null) return;
        using var source = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        download = source;
        installing = null;
        modelError = false;
        UpdateModels();
        try
        {
            double last = -1;
            var reports = new Progress<SpeechProgress>(p =>
            {
                if (download != source || (Math.Abs(last - p.Fraction) < .005 && installing?.Message == p.Message)) return;
                installing = p;
                last = p.Fraction;
                UpdateModels();
            });
            await speech.InstallAsync(reports, source.Token);
            if (prefs.SetupComplete && !quitting) await Task.Run(processor.Resume);
            Notice("Speech models ready. Pipit can transcribe offline.");
        }
        catch
        {
            modelError = true;
            throw;
        }
        finally { download = null; UpdateModels(); }
    }

    private async Task<bool> SaveSettings(Preferences updated, string? category = null, Action? changeKey = null)
    {
        bool changed = updated.StorageRoot != prefs.StorageRoot;
        if (changed && (processor.Busy || recorder.Running || recorder.Starting || busy))
            throw new InvalidOperationException("Wait until the current recording is saved.");
        bool registerBrowser = !isolated && (updated.BrowserDetection != prefs.BrowserDetection ||
            category == "Browsers" && updated.BrowserDetection);
        bool registerLogin = !isolated && OperatingSystem.IsWindows() && (updated.StartAtLogin != prefs.StartAtLogin ||
            category == "Recording" && updated.StartAtLogin);
        try
        {
            profile.Save(updated, registerBrowser ? updated.BrowserDetection : null,
                registerLogin ? updated.StartAtLogin : null, changeKey);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException or
            System.Security.Cryptography.CryptographicException or AggregateException)
        {
            PipitDiagnostics.Record(profile, "save_failure", ex);
            Notice(ex is InvalidOperationException
                ? "Another app already uses this registration. Check your startup and browser settings."
                : "Pipit couldn’t save your settings. Check folder permissions and available space, then try again.", true);
            return false;
        }
        prefs = updated;
        ApplyTheme();
        if (!prefs.BrowserDetection)
        {
            receiver?.Cancel();
            receiver?.Dispose();
            receiver = null;
            browser.Clear();
        }
        else Listen();
        if (changed)
        {
            poll.Stop();
            await recorder.DisposeAsync();
            await processor.DisposeAsync();
            progress.Clear();
            ShowProgress();
            archive = NewArchive();
            (recorder, processor) = CreateServices();
            chosen = null;
            StartServices();
        }
        return true;
    }

    private async Task ChooseRoot()
    {
        if (busy || recorder.Running || recorder.Starting || processor.Busy)
        {
            Notice("Wait until Pipit has saved and processed your meetings, then change the folder.");
            return;
        }
        var result = await StorageProvider.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Choose a Pipit folder" });
        string? path = result.FirstOrDefault()?.TryGetLocalPath();
        if (path == null || path == archive.Root) return;
        if (MeetingArchive.OverlapsMacArchive(path))
        {
            Notice("Choose a separate folder. Pipit for Mac already uses this location.", true);
            return;
        }
        if (!await Confirm("Use this folder?", $"Pipit will look for a Meetings folder in {path}. Your existing files stay where they are.", "Use folder")) return;
        if (!await SaveSettings(prefs with { StorageRoot = path })) return;
        OpenLibrary();
    }
}
