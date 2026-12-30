using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Pipit.Capture.Tests;

[SupportedOSPlatform("macos15.0")]
internal static class MacBridgeTests
{
    // This entry point only exists in the test library. It supplies generated
    // buffers to the same callback as a real device, without asking for access.
    [DllImport("libPipitMacCapture.dylib", EntryPoint = "pipit_mac_test")]
    private static extern int Generate(MacAudioInputFactory.PacketCallback callback, int interleaved);

    public static void Run(string directory)
    {
        try
        {
            MacAudioInputFactory.Create(new CaptureRequest(directory, CaptureMode.Application, 1));
            throw new InvalidOperationException("The Mac recorder accepted a request to isolate one app.");
        }
        catch (PlatformNotSupportedException error) when (error.Message.Contains("all apps", StringComparison.Ordinal)) { }

        foreach (int layout in new[] { 0, 1 })
        {
            List<AudioPacket> packets = [];
            var receive = MacAudioInputFactory.Receiver(InputKind.System, packets.Add);
            long before = RecordingClock.Now;
            if (Generate(receive, layout) != 0)
                throw new InvalidOperationException("The Swift bridge failed its device-free checks.");
            GC.KeepAlive(receive);

            int frames = packets.Sum(p => p.Samples.Length);
            int peak = packets.SelectMany(p => p.Samples).Max(s => Math.Abs((int)s));
            if (frames is < 3740 or > 3840 || peak is < 4700 or > 5400)
                throw new InvalidDataException($"Unexpected mono conversion. Got {frames} frames and a peak of {peak}.");
            if (packets.Any(p => p.Input != InputKind.System) || !packets[0].Discontinuity ||
                packets.Skip(1).Any(p => p.Discontinuity))
                throw new InvalidDataException("The bridge lost the audio source or an interruption.");
            if (Math.Abs(packets[0].Ticks - (before - TimeSpan.TicksPerSecond / 2)) > TimeSpan.TicksPerSecond / 4)
                throw new InvalidDataException("The capture clock is offset.");
            for (int index = 1; index < packets.Count; ++index)
            {
                var previous = packets[index - 1];
                long expected = previous.Ticks + previous.Samples.Length * RecordingClock.TicksPerFrame;
                if (Math.Abs(packets[index].Ticks - expected) > TimeSpan.TicksPerMillisecond * 5)
                    throw new InvalidDataException("The bridge introduced an unexpected gap.");
            }
            string format = layout == 0 ? "planar" : "interleaved";
            Console.WriteLine($"Converted 48 kHz {format} stereo to {frames} mono frames at 16 kHz. Peak {peak}.");
        }
        Console.WriteLine("The Mac bridge passed without opening a device or requesting permission.");
    }
}
