using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Threading;
using Avalonia.VisualTree;
using Pipit.Archive;
using Pipit.CloudSpeech;
using Pipit.Desktop;
using Pipit.Engine;

internal static class SettingsChecks
{
    public static async Task Run(string root)
    {
        var profile = new Profile(root);
        profile.Save(new Preferences { SetupComplete = true });
        var window = new MainWindow(profile, isolated: true);
        var errors = new List<string>();
        static async Task Draw() => await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        T Named<T>(string name) where T : Control => window.GetVisualDescendants().OfType<T>()
            .Single(c => c.IsEffectivelyVisible && AutomationProperties.GetName(c) == name);
        bool Text(string text) => window.GetVisualDescendants().OfType<TextBlock>()
            .Any(c => c.IsEffectivelyVisible && c.Text == text);
        async Task Click(string label)
        {
            Named<Button>(label).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Draw();
        }
        async Task SaveWithoutKey(string message)
        {
            await Click("Save changes");
            var dialog = window.OwnedWindows.SingleOrDefault(w => w.IsVisible);
            if (dialog != null)
            {
                errors.Add("Pipit requested consent before checking for a required key.");
                dialog.Close(false);
                await Draw();
            }
            if (!Text(message)) errors.Add("The missing key prompt was hidden.");
        }
        async Task Respond(bool accept)
        {
            await Click("Save changes");
            var prompt = window.OwnedWindows.SingleOrDefault(w => w.IsVisible);
            if (prompt == null) errors.Add("Saving a valid key skipped the upload confirmation.");
            else prompt.Close(accept);
            await Draw();
        }
        try
        {
            window.Show();
            await Draw();
            await Click("Settings");
            await Click("About");
            if (!Text("Desktop preview  ·  " + DesktopBuild.Version)) errors.Add("The preview version in About was incorrect.");
            await Click("Cloud transcription");
            Named<CheckBox>("Send new recordings to OpenAI automatically").IsChecked = true;
            await SaveWithoutKey("Enter your OpenAI API key to turn on automatic transcription.");
            await Click("Summaries");
            foreach (var provider in new[] { SummaryProvider.OpenAI, SummaryProvider.OpenRouter })
            {
                Named<ComboBox>("Provider").SelectedIndex = (int)provider;
                Named<TextBox>("Model name").Text = "sample";
                await Draw();
                Named<CheckBox>("Write a summary for each new recording").IsChecked = true;
                await SaveWithoutKey($"Enter your {provider} API key to turn on automatic summaries.");
            }
            if (profile.Load() is not { AutoCloudTranscription: false, AutoSummarize: false })
                errors.Add("Automatic uploads were enabled without a key.");

            var summary = Summaries.Endpoint(new Preferences { SummaryProvider = SummaryProvider.OpenRouter });
            var token = Guid.NewGuid().ToString("N");
            Named<TextBox>("Enter an API key to replace the saved one").Text = token;
            await Respond(false);
            if (profile.Key(summary).Length != 0 || profile.Load().AutoSummarize)
                errors.Add("Cancelling still saved summary settings.");
            await Respond(true);
            if (profile.Key(summary) != token || !profile.Load().AutoSummarize ||
                File.ReadAllText(Path.Combine(root, "settings.json")).Contains(token, StringComparison.Ordinal))
                errors.Add("A confirmed key was missing or stored in plain text.");

            var first = new Uri("https://one.example/chat");
            var second = new Uri("https://two.example/chat");
            Named<ComboBox>("Provider").SelectedIndex = (int)SummaryProvider.Compatible;
            Named<TextBox>("Model name").Text = "sample";
            var address = Named<TextBox>("Full chat completions URL");
            address.Text = first.AbsoluteUri;
            await Draw();
            var field = Named<TextBox>("Enter an API key to replace the saved one");
            field.Text = Guid.NewGuid().ToString("N");
            address.Text = second.AbsoluteUri;
            await Draw();
            await Click("Save changes");
            if (profile.Key(second).Length != 0) errors.Add("An unsaved key followed an edited endpoint.");
            if (profile.Key(summary) != token) errors.Add("A server change affected another provider’s key.");

            await Click("Cloud transcription");
            var saved = Guid.NewGuid().ToString("N");
            Named<TextBox>("OpenAI transcription API key").Text = saved;
            Named<CheckBox>("Send new recordings to OpenAI automatically").IsChecked = true;
            await Respond(true);
            if (profile.Key(OpenAITranscriber.Endpoint) != saved || !profile.Load().AutoCloudTranscription)
                errors.Add("Confirmed transcription settings were not saved.");
            Named<TextBox>("OpenAI transcription API key").Text = Guid.NewGuid().ToString("N");
            var settings = Path.Combine(root, "settings.json");
            File.Move(settings, settings + ".backup");
            Directory.CreateDirectory(settings);
            await Click("Save changes");
            if (profile.Key(OpenAITranscriber.Endpoint) != saved) errors.Add("A failed settings save replaced the API key.");
            Directory.Delete(settings);
            File.Move(settings + ".backup", settings);
            Named<CheckBox>("Remove saved transcription key").IsChecked = true;
            await Click("Save changes");
            if (profile.Key(OpenAITranscriber.Endpoint).Length != 0 || profile.Load().AutoCloudTranscription ||
                profile.Key(summary) != token)
                errors.Add("Removing a transcription key changed unrelated credentials or left uploads enabled.");
        }
        finally { await window.ExitAsync(); }
        RegistrationChecks(root, errors);
        if (errors.Count != 0) throw new InvalidOperationException(string.Join(" ", errors));
        Console.WriteLine("Verified settings, API key checks and registration ownership.");
    }

    private static void RegistrationChecks(string root, List<string> errors)
    {
        var profile = new Profile(Path.Combine(root, "Registration"));
        var manifest = Path.Combine(profile.DirectoryPath, "Chrome", "com.pipit.sensor.json");
        Directory.CreateDirectory(Path.GetDirectoryName(manifest)!);
        const string other = """{"name":"unrelated","path":"other.exe"}""";
        File.WriteAllText(manifest, other);
        try { BrowserHost.RegisterWindows(profile, true, (_, _, _) => { }); }
        catch (InvalidOperationException) { }
        if (File.ReadAllText(manifest) != other) errors.Add("Enabling browser detection overwrote another manifest.");
        File.Delete(manifest);
        try { BrowserHost.RegisterWindows(profile, true, (_, _, _) => throw new IOException()); }
        catch (IOException) { }
        if (File.Exists(manifest)) errors.Add("Failed browser registration left a new manifest.");
        BrowserHost.RegisterWindows(profile, true, (_, _, _) => { });
        string previous = File.ReadAllText(manifest);
        var data = System.Text.Json.Nodes.JsonNode.Parse(previous)!;
        data["path"] = Path.Combine(root, "old", OperatingSystem.IsWindows() ? "Pipit.exe" : "Pipit");
        File.WriteAllText(manifest, data.ToJsonString());
        BrowserHost.RegisterWindows(profile, true, (_, _, _) => { });
        if (File.ReadAllText(manifest) != previous) errors.Add("An outdated Pipit manifest was not repaired.");
        string old = $"\"{Path.Combine(root, "old", "Pipit.exe")}\" --background";
        string current = $"\"{Path.Combine(root, "Pipit.exe")}\" --background";
        string? value = "another program";
        foreach (bool enable in new[] { false, true })
        {
            try { SettingsSave.Apply(save => save.SetRegistration(value, current, enable, v => value = v, Profile.PreviousLogin)); }
            catch (InvalidOperationException) { }
            if (value != "another program") errors.Add("Changing startup affected an unrelated application.");
        }
        value = old;
        SettingsSave.Apply(save => save.SetRegistration(value, current, true, v => value = v, Profile.PreviousLogin));
        if (value != current) errors.Add("A stale sign-in registration was not repaired.");
        try
        {
            SettingsSave.Apply(save =>
            {
                save.SetRegistration(value, current, false, v => value = v);
                throw new IOException();
            });
        }
        catch (IOException) { }
        if (value != current) errors.Add("A failed registration update left a partial change.");
        profile.Save(new Preferences());
        try { profile.Save(new Preferences { Automatic = true }, null, null, () => throw new IOException()); }
        catch (IOException) { }
        if (profile.Load().Automatic) errors.Add("Failed key storage left changed settings.");
    }
}
