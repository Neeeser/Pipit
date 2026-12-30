import AVFoundation
import Foundation
import PipitCore

/// Compiled only for --mac-bridge. Check the missing-purpose failure in a
/// command-line host, then run generated stereo through both sides of the ABI.
@_cdecl("pipit_mac_test")
public func exerciseBridge(_ callback: @escaping PacketCallback, _ interleaved: Int32) -> Int32 {
    guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") == nil,
        prepareCapture(0) == 1, prepareCapture(1) == 1, openCapture(0, callback) == nil,
        openCapture(1, callback) == nil, openCapture(2, callback) == nil
    else { return 1 }
    guard PacketSink.pcm(.nan) == 0, PacketSink.pcm(2) == .max, PacketSink.pcm(-2) == .min else { return 2 }
    let sink = PacketSink(callback: callback)
    sink.captureDidRestart(track: .remote, reason: .watchdog(gapSeconds: 4), restartCount: 1)
    guard
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: interleaved != 0
        )
    else { return 3 }
    let origin = HostTime.now - 0.5
    for block in 0..<24 {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480),
            let channels = buffer.floatChannelData
        else {
            sink.finish()
            return 4
        }
        buffer.frameLength = 480
        for frame in 0..<480 {
            let signal = Float(0.3 * sin(2 * Double.pi * Double(frame) / 48))
            channels[0][frame * buffer.stride] = signal
            if buffer.stride == 1 {
                channels[1][frame] = 0
            } else {
                channels[0][frame * buffer.stride + 1] = 0
            }
        }
        let packet = AudioBufferPacket(buffer: buffer, hostTime: origin + Double(block) / 100)
        sink.submit(packet)
        if block == 23 {
            sink.finish()
            sink.submit(packet)
        }
    }
    sink.finish()
    return 0
}
