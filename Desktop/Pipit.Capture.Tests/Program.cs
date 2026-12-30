using Pipit.Capture.Tests;

if (args is ["--probe-tone"] && OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
{
    await WindowsProbe.PlayTargetAsync();
    return;
}

var directory = Path.Combine(Directory.GetCurrentDirectory(), ".build", $"capture-check-{Guid.NewGuid():N}");
Directory.CreateDirectory(directory);
try
{
    if (args is ["--probe"])
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
            throw new PlatformNotSupportedException("Run the isolated audio check in a Windows 11 desktop session.");
        await WindowsProbe.RunAsync(directory);
    }
    else if (args is ["--mac-bridge"] && OperatingSystem.IsMacOSVersionAtLeast(15))
    {
        MacBridgeTests.Run(directory);
    }
    else if (args is ["--linux-probe"] && OperatingSystem.IsLinux())
    {
        await LinuxProbe.RunAsync(directory);
    }
    else if (args.Length == 0)
    {
        await CaptureTests.RunAsync(directory);
        Console.WriteLine("All capture checks passed.");
    }
    else throw new ArgumentException("Use --probe on Windows, --linux-probe in a Linux guest without audio devices, " +
        "--mac-bridge with the Mac test library, or no option for synthetic tests.");
}
finally { Directory.Delete(directory, true); }
