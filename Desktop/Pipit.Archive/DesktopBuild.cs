using System.Reflection;

namespace Pipit.Archive;

public static class DesktopBuild
{
    public static string Version { get; } = typeof(DesktopBuild).Assembly
        .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion.Split('+')[0] ?? "development build";
}
