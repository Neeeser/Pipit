import Accelerate
import CLocalVQE
import Foundation

/// LocalVQE's echo canceller: a delay estimator, a partitioned Kalman filter
/// spanning one second of echo path, and for the full model a learned mask
/// over what the filter leaves.
///
/// The filter-only model is the first stage of the pass Pipit ships. It lines
/// the call audio up on its own (a lead of up to a second), takes the bulk of the
/// echo out linearly, and hands the rest to the neural stage. Measured on the
/// bake-off of 10 October 2026 (`Benchmarks/aec`): alone it leaves 11.6
/// remote words per minute on clips with a nonlinear call audio and 31 on
/// real-device recordings, which the neural stage brings down to 0.2 and 0.6.
///
/// The library reads the model from a path and checks its digest against a
/// list compiled into it, so a model file that is not one it knows is refused
/// at construction.
public final class LocalVQECanceller: EchoCancelling {
    /// Samples per call: the library's hop.
    public let blockFrames: Int
    /// One hop of output delay for the full model; the filter alone emits the
    /// filter's error signal with no delay. The library reports which through
    /// the model it loaded, so this is measured rather than assumed.
    public let latencyFrames: Int
    public var reportedRemovalDB: Double? { nil }

    private let context: localvqe_ctx_t
    private var output: [Float]

    /// Nil when the model could not be loaded: a missing file, a digest the
    /// library does not know, or a rate other than 16 kHz.
    ///
    /// - Parameter threads: the library defaults to four, which is too many
    ///   for a pass that runs beside a live capture. Two is the whole of what
    ///   a 203K-parameter mask needs.
    public init?(model: URL, sampleRate: Int, threads: Int = 2, filterOnlyLatency: Bool) {
        guard sampleRate == 16_000 else { return nil }
        let options = localvqe_options_new()
        guard options != 0 else { return nil }
        defer { localvqe_options_free(options) }
        guard localvqe_options_set_model_path(options, model.path) == 0,
            localvqe_options_set_threads(options, Int32(threads)) == 0
        else { return nil }
        let context = localvqe_new_with_options(options)
        guard context != 0 else { return nil }
        guard localvqe_sample_rate(context) == Int32(sampleRate) else {
            localvqe_free(context)
            return nil
        }
        self.context = context
        blockFrames = Int(localvqe_hop_length(context))
        latencyFrames = filterOnlyLatency ? 0 : blockFrames
        output = [Float](repeating: 0, count: blockFrames)
    }

    deinit { localvqe_free(context) }

    /// How much louder than the microphone a cleaned block may come out
    /// before it is discarded: 3 dB.
    ///
    /// The filter diverges when the person talks while the call audio is
    /// silent or a faint noise floor: it adapts to that floor, and when the
    /// call audio returns it subtracts something far louder than the
    /// microphone. On the AEC Challenge real-device recordings, after 20 s of
    /// talk over call audio at -120 dBFS, the whole pass added sound 6 dB
    /// louder than the microphone on 32 of 100 devices, peaking above full
    /// scale, and on 11 after exact silence. When a block comes out louder than
    /// this, the microphone is passed on as it was for that block and the
    /// network after the filter removes the echo alone. With 3 dB no device
    /// was affected and nothing reached full scale; 6 dB let peaks above full
    /// scale through. The cost is in double talk, where the filter also makes
    /// some blocks louder while it learns: Microsoft's AECMOS rating of the
    /// near-end speech there went from 3.70 to 3.67 on those recordings.
    static let loudestCleanedRatio: Float = 1.4125

    public func process(microphone: inout [Float], reference: [Float]) -> Bool {
        guard microphone.count == blockFrames, reference.count == blockFrames else {
            return false
        }
        let status = microphone.withUnsafeBufferPointer { mic in
            reference.withUnsafeBufferPointer { ref in
                output.withUnsafeMutableBufferPointer { out in
                    localvqe_process_frame_f32(
                        context, mic.baseAddress, ref.baseAddress, Int32(blockFrames),
                        out.baseAddress
                    )
                }
            }
        }
        guard status == 0 else { return false }
        var heard: Float = 0
        var cleaned: Float = 0
        vDSP_rmsqv(microphone, 1, &heard, vDSP_Length(blockFrames))
        vDSP_rmsqv(output, 1, &cleaned, vDSP_Length(blockFrames))
        // Only the filter alone emits each block with no delay, so only there
        // does the output block line up with the microphone block it came from.
        if latencyFrames > 0 || cleaned <= heard * Self.loudestCleanedRatio { microphone = output }
        return true
    }
}
