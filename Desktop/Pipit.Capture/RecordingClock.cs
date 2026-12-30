using System.Diagnostics;

namespace Pipit.Capture;

/// WASAPI stamps the first frame of a packet in 100 ns units on the performance
/// counter clock. Keep the same epoch for both inputs, even through device changes.
internal static class RecordingClock
{
    public const long TicksPerFrame = TimeSpan.TicksPerSecond / WaveTrack.Rate;

    public static long Now => (long)((Int128)Stopwatch.GetTimestamp() * TimeSpan.TicksPerSecond / Stopwatch.Frequency);

    public static long FirstFrame(long stamp, long arrival, int frames)
    {
        if (stamp <= 0 || stamp > arrival + TimeSpan.TicksPerMillisecond * 50 ||
            stamp < arrival - TimeSpan.TicksPerSecond * 5)
            return arrival - frames * TicksPerFrame;
        return stamp;
    }

    public static long Frames(long ticks) => ticks / TicksPerFrame;
}
