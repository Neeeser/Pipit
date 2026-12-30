using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Markup.Xaml;

namespace Pipit.Desktop;

public sealed partial class App : Application
{
    internal static string Instance => "PipitDesktop-" + Convert.ToHexString(
        SHA256.HashData(Encoding.UTF8.GetBytes(Profile.DefaultDirectory)))[..16];

    [STAThread]
    public static int Main(string[] args)
    {
        if (BrowserHost.IsNativeInvocation(args)) return BrowserHost.RelayAsync().GetAwaiter().GetResult();
        var profile = new Profile(Profile.DefaultDirectory);
        using var instance = new Mutex(true, Instance, out var created);
        if (!created)
        {
            try
            {
                using var pipe = new NamedPipeClientStream(".", Instance, PipeDirection.Out, PipeOptions.CurrentUserOnly);
                pipe.Connect(2500);
                pipe.WriteByte(1);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or TimeoutException) { }
            return 0;
        }
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
        {
            if (e.ExceptionObject is Exception error) Diagnostics.Record(profile, "crash", error);
        };
        try
        {
            return BuildAvaloniaApp(args.Contains("--software-rendering")).StartWithClassicDesktopLifetime(args, ShutdownMode.OnExplicitShutdown);
        }
        finally { instance.ReleaseMutex(); }
    }

    public static AppBuilder BuildAvaloniaApp(bool software = false)
    {
        var builder = AppBuilder.Configure<App>().UsePlatformDetect().WithInterFont();
        // Service desktops can enumerate a GPU but cannot create a presentation surface.
        if (OperatingSystem.IsWindows() && (software || !Environment.UserInteractive || InSessionZero()))
            builder.With(new Win32PlatformOptions { RenderingMode = [Win32RenderingMode.Software] });
        return builder;
    }

    private static bool InSessionZero()
    {
        using var process = System.Diagnostics.Process.GetCurrentProcess();
        return process.SessionId == 0;
    }
    public override void Initialize() => AvaloniaXamlLoader.Load(this);

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime lifetime)
        {
            var window = new MainWindow(new Profile(Profile.DefaultDirectory));
            lifetime.MainWindow = window;
            usingShutdown = new();
            _ = ListenForActivation(window, usingShutdown.Token);
            window.Closed += (_, _) =>
            {
                usingShutdown.Cancel();
                lifetime.Shutdown();
            };
            if (lifetime.Args?.Contains("--background") == true && window.CanHide)
                StartInTray(window);
        }
        base.OnFrameworkInitializationCompleted();
    }

    internal static void StartInTray(MainWindow window)
    {
        // Avalonia raises Opened again when the tray restores a hidden window.
        window.Opened += HideOnce;
        void HideOnce(object? sender, EventArgs args)
        {
            window.Opened -= HideOnce;
            Dispatcher.UIThread.Post(window.Hide);
        }
    }

    private CancellationTokenSource? usingShutdown;
    private static async Task ListenForActivation(MainWindow window, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                using var pipe = new NamedPipeServerStream(Instance, PipeDirection.In, 1, PipeTransmissionMode.Byte,
                    PipeOptions.CurrentUserOnly | PipeOptions.Asynchronous);
                await pipe.WaitForConnectionAsync(ct).ConfigureAwait(false);
                Dispatcher.UIThread.Post(window.Reveal);
            }
            catch (OperationCanceledException) { break; }
            catch (IOException) { await Task.Delay(500); }
        }
    }
}
