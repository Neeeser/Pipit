using System.Diagnostics;
using Avalonia;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;
using Pipit.Archive;
using Pipit.Desktop;
using Pipit.Engine;

internal static class PlaybackChecks
{
    private sealed class SlowCleanup : Process
    {
        public readonly TaskCompletionSource Started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Finished = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                Started.TrySetResult();
                Resume.Task.Wait(TimeSpan.FromSeconds(4));
            }
            base.Dispose(disposing);
            Finished.TrySetResult();
        }
    }

    public static async Task Run(string root)
    {
        List<string> issues = [];
        List<(double Start, bool Ready)> parts = [(0, false), (20, true), (25, false), (40, true), (65, false)];
        int At(double seconds) => RecordingOrder.At(parts, seconds, part => part.Start, part => part.Ready);
        if (At(0) != 1 || At(23) != 1 || At(25) != 3 || At(39) != 3 || At(40) != 3 || At(65) != -1)
            issues.Add("Missing audio blocked another recording or restarted a previous one.");
        var archive = new MeetingArchive(Path.Combine(root, "playback"));
        var meeting = archive.Create("Playback") with { DurationSeconds = 2 };
        if (RecordingOrder.CanPlay(archive, meeting)) issues.Add("Missing audio was marked playable.");
        File.WriteAllBytes(meeting.RecordingPath, new byte[128]);
        if (!RecordingOrder.CanPlay(archive, meeting)) issues.Add("Local audio was hidden.");
        try
        {
            if (RecordingOrder.CanPlay(archive, meeting with { Directory = root }))
                issues.Add("The player allowed an audio file from outside the archive.");
        }
        catch (InvalidDataException) { issues.Add("An inaccessible recording blocked the transcript."); }
        string path = Path.Combine(root, "file with spaces.m4a");
        string[] args = Playback.FfplayArguments(path, 1.25, 1.5, 3.75);
        int option = Array.IndexOf(args, "-protocol_whitelist");
        if (option < 0 || option > Array.IndexOf(args, "-i") || args[option + 1] != "file,pipe")
            issues.Add("The player accepted network protocols.");
        if (args[^1] != path || args[Array.IndexOf(args, "-ss") + 1] != "1.25" ||
            args[Array.IndexOf(args, "-t") + 1] != "2.5" || args[Array.IndexOf(args, "-af") + 1] != "atempo=1.5")
            issues.Add("Playback changed the file path, speed or selected range.");
        var command = OperatingSystem.IsWindows()
            ? new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/d /c exit 0")
            : new ProcessStartInfo("/usr/bin/true");
        command.UseShellExecute = false;
        command.CreateNoWindow = true;
        var helper = new SlowCleanup { StartInfo = command };
        helper.Start();
        await helper.WaitForExitAsync();
        var release = Task.Run(() => Playback.ReleaseProcess(helper));
        try
        {
            await helper.Started.Task.WaitAsync(TimeSpan.FromSeconds(3));
            if (await Task.WhenAny(release, Task.Delay(500)) != release)
                issues.Add("Releasing the audio tool blocked the player controls.");
        }
        finally { helper.Resume.TrySetResult(); }
        await Task.WhenAll(release, helper.Finished.Task).WaitAsync(TimeSpan.FromSeconds(3));
        if (issues.Count != 0) throw new InvalidOperationException(string.Join(" ", issues));
        Console.WriteLine("Verified linked playback, local media arguments and prompt player cleanup.");
    }

    public static async Task Lanes(Window window)
    {
        if (Environment.GetCommandLineArgs().Contains("--native-ui")) return;
        IEnumerable<T> Visible<T>() where T : Control => window.GetVisualDescendants().OfType<T>().Where(c => c.IsEffectivelyVisible);
        T Named<T>(string name) where T : Control => Visible<T>().Single(c => AutomationProperties.GetName(c) == name);
        var slider = Named<Slider>("Recording position");
        var expand = Named<Button>("Speaker timelines");
        double original = slider.Value;
        expand.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(120);
        if (!Visible<TextBlock>().Any(t => t.Text == "Talk time"))
            throw new InvalidOperationException("The expanded timeline is missing the talk time column.");
        var lanes = Named<Border>("Speaker timeline position");
        var start = lanes.TranslatePoint(new Point(lanes.Bounds.Width * .25, 8), window)!.Value;
        var end = lanes.TranslatePoint(new Point(lanes.Bounds.Width * .64, lanes.Bounds.Height - 8), window)!.Value;
        window.MouseDown(start, MouseButton.Left);
        window.MouseMove(end);
        window.MouseUp(end, MouseButton.Left);
        await Task.Delay(80);
        if (Math.Abs(slider.Value - slider.Maximum * .64) > .5 ||
            Visible<Button>().Any(b => AutomationProperties.GetName(b) == "Pause playback"))
            throw new InvalidOperationException("Dragging across speakers did not seek precisely while paused.");
        slider.Value = original;
        expand.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(80);
        Console.WriteLine("Verified exact seeking across speaker timelines.");
    }
}
