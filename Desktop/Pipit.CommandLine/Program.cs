using System.Text;
using Pipit.Archive;
using Pipit.CommandLine;

Console.OutputEncoding = new UTF8Encoding(false);
var result = Commands.Run(args, DesktopPaths.ProfileDirectory, MeetingArchive.DefaultRoot);
Console.Out.Write(result.Output);
Console.Error.Write(result.Error);
return result.Code;
