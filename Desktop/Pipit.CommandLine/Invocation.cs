using System.Globalization;

namespace Pipit.CommandLine;

internal sealed class UsageError(string message) : Exception(message);
internal enum Command { Help, Version, Root, List, Show }

internal sealed record Invocation(Command Command, string? Root = null, bool Json = false, string? Id = null,
    string? Title = null, string? Folder = null, DateOnly? Since = null, int? Limit = null, bool Archived = false)
{
    public static Invocation Parse(string[] arguments)
    {
        List<string> words = [];
        Dictionary<string, string> options = [];
        for (int i = 0; i < arguments.Length; i++)
        {
            string arg = arguments[i];
            switch (arg)
            {
                case "-h" or "--help": return new(Command.Help);
                case "--version" or "--json" or "--archived": options[arg] = ""; break;
                case "--root" or "--since" or "--title" or "--limit" or "--folder":
                    if (++i == arguments.Length || string.IsNullOrWhiteSpace(arguments[i]) ||
                        arguments[i].StartsWith("--", StringComparison.Ordinal))
                        throw new UsageError($"{arg} needs a value.");
                    options[arg] = arguments[i];
                    break;
                default:
                    if (arg.StartsWith('-')) throw new UsageError($"Unknown option {arg}.");
                    words.Add(arg);
                    break;
            }
        }

        if (options.ContainsKey("--version")) return new(Command.Version);
        var command = words switch
        {
            [] or ["help"] => Command.Help,
            ["root"] => Command.Root,
            ["meetings", "list"] => Command.List,
            ["meetings", "show", var id] when !string.IsNullOrWhiteSpace(id) => Command.Show,
            ["meetings", "show"] or ["meetings", "show", _] =>
                throw new UsageError("Give a meeting identifier after `meetings show`."),
            _ => throw new UsageError($"Unknown command `{string.Join(' ', words)}`.")
        };
        if (command == Command.Help) return new(command);
        if (command != Command.List && options.Keys.FirstOrDefault(key => key is not ("--root" or "--json")) is { } stray)
            throw new UsageError($"{stray} only applies to `meetings list`.");

        int? limit = null;
        if (options.TryGetValue("--limit", out var count))
        {
            if (!int.TryParse(count, NumberStyles.None, CultureInfo.InvariantCulture, out int value) || value < 1)
                throw new UsageError("--limit takes a whole number above zero.");
            limit = value;
        }
        DateOnly? since = null;
        if (options.TryGetValue("--since", out var day))
        {
            if (!DateOnly.TryParseExact(day, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var date))
                throw new UsageError("Use YYYY-MM-DD for --since.");
            since = date;
        }
        return new(command, options.GetValueOrDefault("--root"), options.ContainsKey("--json"),
            command == Command.Show ? words[2] : null, options.GetValueOrDefault("--title"),
            options.GetValueOrDefault("--folder"), since, limit, options.ContainsKey("--archived"));
    }
}
