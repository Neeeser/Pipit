namespace Pipit.Archive;

public static class DesktopPaths
{
    public static string ProfileDirectory
    {
        get
        {
            string data = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData,
                Environment.SpecialFolderOption.DoNotVerify);
            if (!Path.IsPathFullyQualified(data)) throw new DirectoryNotFoundException("Check the application data folder.");
            return Path.Combine(data, "Pipit", "Desktop");
        }
    }
}
