using Avalonia.Platform.Storage;
using Avalonia.Controls.Primitives;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private void ShowSettings(string category = "Recording")
    {
        if (!LeaveDetail()) return;
        section = Section.Settings;
        string[] categories = OperatingSystem.IsMacOS()
            ? ["Recording", "Transcription", "Cloud transcription", "Summaries", "Storage", "Appearance", "Diagnostics", "About"]
            : ["Recording", "Browsers", "Transcription", "Cloud transcription", "Summaries", "Storage", "Appearance", "Diagnostics", "About"];
        var navigation = Stack(6, Btn("Meetings", OpenLibrary, "flat", "back"),
            Box(Heading("Settings", 24), new Thickness(8, 15, 0, 20)));
        foreach (var name in categories)
        {
            var button = Btn(name, () => ShowSettings(name), name == category ? "flat selected" : "flat");
            button.HorizontalAlignment = HorizontalAlignment.Stretch;
            button.HorizontalContentAlignment = HorizontalAlignment.Left;
            button.Padding = new Thickness(13, 11);
            navigation.Children.Add(button);
        }
        var fields = Stack(19, Heading(category, 27));
        Button? apply = null;
        void Save(Func<Preferences> changes, TextBox? credential = null, CheckBox? forget = null)
        {
            apply = Btn("Save changes", () => Run(async () =>
            {
                var next = changes();
                var replacement = forget?.IsChecked == true ? "" : credential?.Text?.Trim() ?? "";
                Action? changeKey = null;
                bool CheckKey(Uri endpoint, bool required, string missing)
                {
                    if (forget?.IsChecked == true || replacement.Length != 0)
                    {
                        if (replacement.Any(c => c is < '!' or > '~'))
                        {
                            Notice("Check the API key for spaces or extra characters.", true);
                            return false;
                        }
                        changeKey = () => profile.SetKey(endpoint, replacement);
                        return true;
                    }
                    if (!required || profile.HasUsableKey(endpoint)) return true;
                    Notice(missing, true);
                    credential?.Focus();
                    return false;
                }
                if (category == "Cloud transcription")
                {
                    if (!CheckKey(OpenAITranscriber.Endpoint, next.AutoCloudTranscription,
                        "Enter your OpenAI API key to turn on automatic transcription.")) return;
                    if (next.AutoCloudTranscription && (!prefs.AutoCloudTranscription || prefs.CloudModel != next.CloudModel) &&
                        !await Confirm("Send new recordings to OpenAI?", "Pipit will upload the audio from calls and in-person meetings to OpenAI after you stop recording. Get everyone’s permission first. OpenAI charges for transcription.", "Enable uploads")) return;
                }
                if (next.SummaryProvider != SummaryProvider.Disabled && category == "Summaries")
                {
                    if (string.IsNullOrWhiteSpace(next.SummaryModel))
                    {
                        Notice("Enter the model name from your summary provider.", true);
                        return;
                    }
                    if (next.SummaryProvider == SummaryProvider.Ollama) Summaries.LocalModel(next.SummaryModel);
                    Uri destination;
                    try { destination = Summaries.Endpoint(next); }
                    catch (InvalidOperationException)
                    {
                        Notice("Enter the full chat completions address. Use HTTPS for servers on other computers.", true);
                        return;
                    }
                    bool required = next.AutoSummarize && next.SummaryProvider is SummaryProvider.OpenAI or SummaryProvider.OpenRouter;
                    if (next.SummaryProvider != SummaryProvider.Ollama &&
                        !CheckKey(destination, required, $"Enter your {next.SummaryProvider} API key to turn on automatic summaries.")) return;
                    if (next.AutoSummarize && !prefs.AllowsAutomaticSummary(next) &&
                        next.SummaryProvider != SummaryProvider.Ollama &&
                        !await Confirm("Send new transcripts for summaries?",
                            $"Pipit will send the transcript of each new recording to {destination.Host} for a summary. Provider charges may apply.", "Enable summaries"))
                        return;
                }
                if (!await SaveSettings(next, category, changeKey)) return;
                ShowSettings(category);
                Notice("Settings saved.");
            }), "primary");
        }
        void Add(params Control[] items) => fields.Children.AddRange(items);
        switch (category)
        {
            case "Recording":
                var auto = Check("Automatically record calls", prefs.Automatic);
                var login = Check("Start Pipit at sign-in", prefs.StartAtLogin);
                var keep = Check("Keep Pipit in the system tray when I close the window", prefs.KeepRunning);
                var notifications = Check("Show recording and transcript updates in Pipit", prefs.Notify);
                var name = Field("Your name", prefs.LocalName);
                var apps = new Dictionary<string, string> { ["teams"] = "Teams", ["zoom"] = "Zoom", ["slack"] = "Slack huddles",
                    ["discord"] = "Discord", ["meet"] = "Google Meet", ["facetime"] = "FaceTime in the browser" };
                var checkedApps = apps.ToDictionary(a => a.Key, a => Check(a.Value, prefs.EnabledApps.Contains(a.Key)));
                if (!OperatingSystem.IsMacOS())
                {
                    Add(Stack(2, auto, Hint("Records your microphone and the call app’s audio. Tell everyone before you record.")));
                    var list = new WrapPanel();
                    foreach (var item in checkedApps.Values)
                    {
                        item.Width = 205;
                        list.Children.Add(item);
                    }
                    Add(Stack(7, Heading("Apps to record", 16), list,
                        Hint("For browser calls, connect the extension in Browsers. Other tabs in that browser may be audible.")), Rule());
                }
                Add(Stack(7, Label("Your name in transcripts"), name), notifications);
                if (OperatingSystem.IsWindows())
                {
                    Add(keep, login, Btn("Microphone privacy settings", () => Do(() => OpenPath("ms-settings:privacy-microphone")), "", "mic"));
                }
                Save(() => prefs with
                {
                    Automatic = auto.IsChecked == true && !OperatingSystem.IsMacOS(),
                    EnabledApps = checkedApps.Where(a => a.Value.IsChecked == true).Select(a => a.Key).ToArray(),
                    StartAtLogin = login.IsChecked == true, KeepRunning = keep.IsChecked == true,
                    LocalName = string.IsNullOrWhiteSpace(name.Text) ? "You" : name.Text.Trim(),
                    Notify = notifications.IsChecked == true
                });
                break;
            case "Browsers":
                var connect = Check("Connect the Pipit extension", prefs.BrowserDetection);
                Add(Stack(6, connect, Hint("Reads the meeting title, call status and participant names on supported sites. Automatic recording is controlled in Recording.")));
                if (prefs.BrowserDetection)
                {
                    Add(Label(browser.Connected ? "Extension connected" : "Waiting for the extension", 15,
                        browser.Connected ? "Green" : "Dim", FontWeight.Medium), Rule());
                    Add(Heading("Chrome, Edge and Brave", 17), Hint("Open the browser’s Extensions page and turn on Developer mode. Choose Load unpacked and select the folder below. Reload any open meeting tabs."),
                        Btn("Open extension folder", () => Do(() => OpenPath(Path.Combine(AppContext.BaseDirectory, "browser", "Chrome"))), "", "folder"),
                        Heading("Firefox", 17), Hint("Install the signed Pipit extension, then reopen your meeting tabs."),
                        Btn("Open Pipit downloads", () => Do(() => OpenPath("https://github.com/Neeeser/Pipit/releases"))),
                        Btn("Reconnect", () => Do(() => { if (!isolated) BrowserHost.Register(profile, true); ShowSettings("Browsers"); }, "browser")));
                }
                Save(() => prefs with { BrowserDetection = connect.IsChecked == true });
                break;
            case "Transcription":
                modelBox = new ContentControl();
                UpdateModels();
                var live = Check("Transcribe while I record", prefs.LiveText);
                var learn = Check("Recognize saved voices in future meetings", prefs.RememberVoices);
                var echo = Check("Reduce echo from speakers", prefs.RemoveEcho);
                string[] languages = ["Automatic", "English", "Spanish", "French", "German", "Portuguese", "Italian", "Dutch",
                    "Greek", "Polish", "Chinese", "Japanese", "Korean", "Vietnamese", "Arabic"];
                string[] codes = ["", "en", "es", "fr", "de", "pt", "it", "nl", "el", "pl", "zh", "ja", "ko", "vi", "ar"];
                var language = Choice("Language", languages, Math.Max(0, Array.IndexOf(codes, prefs.Language)));
                Add(modelBox, Hint("Cohere Transcribe 2 Nano transcribes speech. Nemotron separates the speakers. Processing runs on this computer."),
                    Stack(8, Label("Spoken language"), language), live, echo,
                    Stack(5, learn, Hint("Save a voice when you name a speaker. You can forget it in People.")));
                if (speech.IsInstalled) Add(Btn("Remove downloaded models…", () => Run(RemoveModels, "models"), "flat"));
                Save(() => prefs with { LiveText = live.IsChecked == true, RememberVoices = learn.IsChecked == true,
                    Language = codes[language.SelectedIndex], RemoveEcho = echo.IsChecked == true });
                break;
            case "Cloud transcription":
                var modelChoice = Choice("OpenAI model", ["gpt-transcribe", "gpt-4o-transcribe-diarize", "whisper-1"],
                    prefs.CloudModel switch { OpenAISpeechModel.Diarize => 1, OpenAISpeechModel.Whisper => 2, _ => 0 });
                var cloudKey = Field("OpenAI transcription API key");
                cloudKey.PasswordChar = '•';
                var forgetKey = Check("Remove saved transcription key", false);
                var autoCloud = Check("Send new recordings to OpenAI automatically", prefs.AutoCloudTranscription);
                var description = Hint("");
                void ShowModel()
                {
                    description.Text = modelChoice.SelectedIndex switch
                    {
                        1 => "Labels speakers by segment. Speaker numbers can change during long recordings. OpenAI plans to retire this model on February 26, 2027.",
                        2 => "Includes word times. OpenAI plans to retire this model on February 26, 2027.",
                        _ => "Text with approximate times for each section. Use offline transcription for word times and speaker names."
                    };
                }
                modelChoice.SelectionChanged += (_, _) => ShowModel();
                ShowModel();
                bool savedCloudKey = profile.HasUsableKey(OpenAITranscriber.Endpoint);
                forgetKey.IsVisible = savedCloudKey;
                Add(Hint("To send one recording, open the meeting menu and choose Transcribe with OpenAI. OpenAI receives the audio and charges for transcription."),
                    Stack(8, Label("OpenAI model"), modelChoice, description),
                    Stack(6, Label(savedCloudKey ? "Replace saved key" : "API key"), cloudKey,
                        Hint(OperatingSystem.IsWindows() ? "Windows protects this key for your account." : "Enter your key each time you open Pipit."), forgetKey),
                    Stack(5, autoCloud, Hint("Applies to new calls and in-person recordings. Live text still uses downloaded models.")));
                Save(() => prefs with
                {
                    AutoCloudTranscription = autoCloud.IsChecked == true && forgetKey.IsChecked != true,
                    CloudModel = modelChoice.SelectedIndex switch
                    {
                        1 => OpenAISpeechModel.Diarize, 2 => OpenAISpeechModel.Whisper, _ => OpenAISpeechModel.Transcribe
                    }
                }, cloudKey, forgetKey);
                break;
            case "Summaries":
                var provider = Choice("Provider", ["Off", "Ollama", "OpenAI", "OpenRouter", "Compatible server"], (int)prefs.SummaryProvider);
                var model = Field("Model name", prefs.SummaryModel);
                var endpoint = Field("Full chat completions URL", prefs.CompatibleEndpoint);
                var key = Field("Enter an API key to replace the saved one");
                key.PasswordChar = '•';
                var clear = Check("Remove saved key", false);
                var automatic = Check("Write a summary for each new recording", prefs.AutoSummarize);
                var info = Hint("");
                var details = Stack(14, endpoint, model, key, clear, automatic, info);
                void UpdateProvider()
                {
                    var choice = (SummaryProvider)provider.SelectedIndex;
                    details.IsVisible = choice != SummaryProvider.Disabled;
                    endpoint.IsVisible = choice == SummaryProvider.Compatible;
                    key.IsVisible = clear.IsVisible = choice != SummaryProvider.Ollama;
                    key.Text = "";
                    clear.IsChecked = false;
                    automatic.IsChecked = choice == prefs.SummaryProvider && prefs.AutoSummarize;
                    model.Text = choice == prefs.SummaryProvider ? prefs.SummaryModel : "";
                    info.Text = choice == SummaryProvider.Ollama
                        ? "Enter the name of a model installed in Ollama. Pipit sends transcript text to Ollama on this computer."
                        : "Pipit sends transcript text to this provider when you request a title or summary. Automatic summaries use transcripts from new recordings. Provider charges may apply." +
                          (OperatingSystem.IsWindows() ? "" : " Enter your key each time you open Pipit.");
                }
                provider.SelectionChanged += (_, _) => UpdateProvider();
                UpdateProvider();
                void Recheck()
                {
                    if (model.Text?.Trim() != prefs.SummaryModel || endpoint.Text?.Trim() != prefs.CompatibleEndpoint)
                        automatic.IsChecked = false;
                }
                model.TextChanged += (_, _) => Recheck();
                endpoint.TextChanged += (_, _) => Recheck();
                endpoint.PropertyChanged += (_, e) =>
                {
                    if (e.Property != TextBox.TextProperty) return;
                    key.Text = "";
                    clear.IsChecked = false;
                };
                Preferences SummarySettings() => prefs with
                {
                    SummaryProvider = (SummaryProvider)provider.SelectedIndex, CompatibleEndpoint = endpoint.Text?.Trim() ?? "",
                    SummaryModel = model.Text?.Trim() ?? "", AutoSummarize = provider.SelectedIndex > 0 && automatic.IsChecked == true && clear.IsChecked != true
                };
                Add(provider, details);
                Save(SummarySettings, key, clear);
                break;
            case "Storage":
                Add(Heading("Meeting folder", 17), Hint(archive.Root),
                    Row(8, Btn("Open folder", () => Do(() => { Directory.CreateDirectory(archive.Root); OpenPath(archive.Root); }), "", "folder"),
                        Btn("Change folder…", () => Run(ChooseRoot, "archive"))),
                    Rule(), Heading("Trash", 17), Hint("Restore removed meetings to your library."));
                var removed = archive.TrashedMeetings();
                foreach (var m in removed)
                    Add(Columns("*,Auto", Label(m.Title), Btn("Restore", () => Do(() =>
                    {
                        archive.Restore(m.Directory);
                        ShowSettings("Storage");
                        Notice("Meeting restored.");
                    }, "archive"))));
                if (removed.Count == 0) Add(Hint("Trash is empty."));
                break;
            case "Appearance":
                var theme = Choice("Theme", ["Use system setting", "Light", "Dark"], (int)prefs.Appearance);
                Add(Stack(6, Label("Theme"), theme));
                Save(() => prefs with { Appearance = (Appearance)theme.SelectedIndex });
                break;
            case "Diagnostics":
                Add(Hint("Review the system details and recent error categories before sharing them with support."),
                    new TextBox { Text = Pipit.Engine.Diagnostics.Report(profile, speech.IsInstalled), IsReadOnly = true,
                        AcceptsReturn = true, Height = 280, TextWrapping = TextWrapping.Wrap },
                    Btn("Save report…", () => Run(ExportReport), "", "import"));
                break;
            case "About":
                Add(Logo(100), Heading("Pipit", 23), Hint("Desktop preview  ·  " + DesktopBuild.Version),
                    Btn("Check for releases", () => Do(() => OpenPath("https://github.com/Neeeser/Pipit/releases"))),
                    Btn("Model licenses", () => Do(() => OpenPath(Path.Combine(AppContext.BaseDirectory, "ModelNotices.txt")))),
                    Hint("Use the keyboard to find meetings (Ctrl+F), start a recording (Ctrl+R) or import audio (Ctrl+O)."));
                break;
        }
        if (apply != null) Add(apply);
        var right = Box(fields, new Thickness(42, 36));
        right.MaxWidth = 740;
        page.Content = Columns("245,*", Box(new ScrollViewer { Content = navigation }, new Thickness(20, 22), "Side", border: new Thickness(0, 0, 1, 0)),
            new ScrollViewer { Content = right });
    }

    private async Task RemoveModels()
    {
        if (!await Confirm("Remove speech models?", "Transcription will wait until you download the models again. Saved recordings, transcripts and voices stay on this computer.", "Remove", true)) return;
        if (busy || download != null || processor.Busy || recorder.Starting || recorder.Running)
        {
            Notice("Wait until recording, transcription and downloads have finished.");
            return;
        }
        await speech.RemoveModelsAsync(closing.Token);
        UpdateModels();
    }

    private async Task ExportReport()
    {
        var file = await StorageProvider.SaveFilePickerAsync(new FilePickerSaveOptions
        {
            SuggestedFileName = "pipit-diagnostics.json", Title = "Save report"
        });
        if (file?.TryGetLocalPath() is string path)
            await File.WriteAllTextAsync(path, Pipit.Engine.Diagnostics.Report(profile, speech.IsInstalled));
    }
}
