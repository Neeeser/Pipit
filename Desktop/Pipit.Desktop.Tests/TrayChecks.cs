using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Threading;
using Avalonia.VisualTree;
using Pipit.Desktop;
using Pipit.Engine;

internal static class TrayChecks
{
    public static async Task Run(string root)
    {
        var profile = new Profile(root);
        profile.Save(new Preferences { SetupComplete = true });
        var window = new MainWindow(profile, isolated: true);
        var errors = new List<string>();
        static async Task Draw() => await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        bool Visible(string text) => window.GetVisualDescendants().OfType<TextBlock>()
            .Any(c => c.IsEffectivelyVisible && c.Text == text);
        try
        {
            App.StartInTray(window);
            window.Show();
            await Draw();
            if (window.IsVisible) errors.Add("Background startup opened the window.");
            window.Reveal();
            await Draw();
            if (!window.IsVisible) errors.Add("Opening Pipit from the tray hid it again.");

            window.Hide();
            try
            {
                var answer = window.ConfirmRecordingExit();
                await Draw();
                var prompt = window.OwnedWindows.SingleOrDefault(w => w.IsVisible);
                if (!window.IsVisible || prompt == null) errors.Add("The quit prompt had no visible owner.");
                prompt?.Close(false);
                if (await answer.WaitAsync(TimeSpan.FromSeconds(3))) errors.Add("Cancel confirmed quit.");
            }
            catch (InvalidOperationException error) { errors.Add(error.Message); }

            window.Hide();
            window.RecordingWarning("Recording folder unavailable.");
            window.Notice("Recording stopped.");
            await Draw();
            if (!window.IsVisible || !Visible("Recording folder unavailable."))
                errors.Add("The stop notification hid a recording error.");
            var dismiss = window.GetVisualDescendants().OfType<Button>()
                .Single(b => b.IsEffectivelyVisible && AutomationProperties.GetName(b) == "Dismiss");
            dismiss.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            window.Notice("Settings saved.");
            await Draw();
            if (!Visible("Settings saved.")) errors.Add("Dismissing a recording warning blocked new updates.");
        }
        finally { await window.ExitAsync(); }
        if (errors.Count != 0) throw new InvalidOperationException(string.Join(" ", errors));
        Console.WriteLine("Verified tray startup, reopening, quit confirmation and recording warnings.");
    }
}
