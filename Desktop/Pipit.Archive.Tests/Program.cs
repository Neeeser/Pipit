using Pipit.Archive.Tests;

var root = Path.Combine(Directory.GetCurrentDirectory(), ".build", $"archive-check-{Guid.NewGuid():N}");
Directory.CreateDirectory(root);
try
{
    var tests = new ArchiveTests(root);
    if (args is ["--swift-reader", var executable]) tests.SwiftRoundTrip(executable);
    else if (args.Length != 0) throw new ArgumentException("Pass --swift-reader and the interoperability test executable.");
    else await tests.RunAsync();
}
finally
{
    Directory.Delete(root, recursive: true);
}
