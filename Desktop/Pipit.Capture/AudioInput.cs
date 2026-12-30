using System.Runtime.InteropServices;

namespace Pipit.Capture;

internal enum InputKind { Microphone, System }

internal readonly record struct AudioPacket(InputKind Input, long Ticks, short[] Samples, bool Discontinuity = false)
{
    // A WASAPI packet marked silent has a duration but no usable sample data.
    internal static AudioPacket Copy(InputKind input, long ticks, ReadOnlySpan<byte> data,
        bool discontinuity, bool silent = false) =>
        new(input, ticks, silent ? new short[data.Length / sizeof(short)] : MemoryMarshal.Cast<byte, short>(data).ToArray(),
            discontinuity);
}

internal interface IAudioInput : IAsyncDisposable
{
    bool Running { get; }
}

internal interface IAudioInputFactory
{
    bool TargetClosed => false;
    Task<IAudioInput> OpenAsync(InputKind kind, Action<AudioPacket> receive, CancellationToken cancellationToken);
}
