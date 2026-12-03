import AVFoundation
import Accelerate

/// Levels read from a capture buffer on the audio thread.
///
/// Both read the samples where they already lie with vDSP, so nothing is
/// allocated and nothing is copied. Both return nil for an empty buffer and
/// for samples that are not 32-bit float, which no source here produces.
/// Neither says anything about what was captured, and calling either one
/// silence would warn about the wrong thing.
enum BufferLevel {
    /// The largest sample magnitude in the buffer, across every channel.
    static func peak(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        // A deinterleaved buffer publishes one pointer per channel, each with a
        // stride of 1. An interleaved one publishes a single pointer holding
        // every channel, with a stride of the channel count, and reading past
        // that one pointer would run off the end of the allocation.
        let stride = buffer.stride
        let pointers = stride == 1 ? Int(buffer.format.channelCount) : 1
        let samples = vDSP_Length(Int(buffer.frameLength) * stride)
        var highest: Float = 0
        for index in 0..<pointers {
            var runPeak: Float = 0
            vDSP_maxmgv(channels[index], 1, &runPeak, samples)
            highest = max(highest, runPeak)
        }
        return highest
    }

    /// The mean square of the loudest channel.
    ///
    /// Per channel, because a microphone may carry the voice on any one of
    /// several channels, and averaging it with quiet ones would read it as
    /// quieter than it is.
    static func meanSquare(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let channelCount = Int(buffer.format.channelCount)
        let frames = vDSP_Length(buffer.frameLength)
        var highest: Float = 0
        for channel in 0..<channelCount {
            var value: Float = 0
            if buffer.stride == 1 {
                vDSP_measqv(channels[channel], 1, &value, frames)
            } else {
                // Interleaved: every channel lies in the one pointer, offset
                // by its index and spaced by the stride.
                vDSP_measqv(channels[0] + channel, vDSP_Stride(buffer.stride), &value, frames)
            }
            highest = max(highest, value)
        }
        return highest
    }
}
