import Accelerate
import Foundation

/// Removes the call audio from the microphone while the meeting records, so the
/// live transcript does not hear everyone twice on a call taken on speakers.
///
/// Both tracks arrive as 16 kHz samples placed on one timeline by host time.
/// The microphone is cleaned a block at a time once the remote track's audio for
/// that block has arrived, or once the microphone is `maximumWaitSeconds`
/// ahead of it, when the missing call audio is treated as silence: a tap that
/// stalls must not stop the microphone's live text.
///
/// Host time aligns the tracks. If the microphone hears a sound before
/// the remote track delivers it, the filter can look ahead in that track
/// without moving the microphone timestamps.
///
/// Not thread-safe: driven from one queue.
public final class LiveEchoRemover {
    public static let maximumWaitSeconds = 0.5
    /// A gap longer than this, from a paused recording, starts each stream
    /// again at the new position instead of cleaning minutes of silence.
    public static let restartGapSeconds = 2.0
    private static var restartGap: Int { Int(restartGapSeconds * LiveTrackResampler.sampleRate) }

    private let canceller: any EchoCancelling
    private let block: Int
    private let leadFrames: Int
    private var chosenLead: Int?
    private var earlyMatch: Int?
    private var micProbe: [Float] = []
    private var remoteProbe: [Float] = []
    /// Microphone samples not cleaned yet, starting at `micStart`.
    private var mic: [Float] = []
    private var micStart = 0
    /// Remote samples from `referenceStart`, kept until the microphone has
    /// been cleaned past them.
    private var reference: [Float] = []
    private var referenceStart = 0

    public init(canceller: any EchoCancelling, leadFrames: Int = 0) {
        self.leadFrames = max(0, leadFrames)
        self.canceller = canceller
        block = canceller.blockFrames
    }

    /// The shipped canceller at the live sample rate.
    public convenience init() throws {
        self.init(
            canceller: try EchoModels.shippedCanceller(sampleRate: Int(LiveTrackResampler.sampleRate)),
            leadFrames: Int(EchoModels.referenceLeadSeconds * LiveTrackResampler.sampleRate)
        )
    }

    /// A remote packet may be the first packet after a pause. Deliver the
    /// last microphone samples while their reference is still available.
    @discardableResult
    public func addReference(_ samples: [Float], start: Int) -> (samples: [Float], start: Int)? {
        let previous = flushBeforeGap(at: start)
        if reference.isEmpty || start - (referenceStart + reference.count) > Self.restartGap {
            if start - (referenceStart + reference.count) > Self.restartGap { resetProbe() }
            reference = []
            referenceStart = start
        }
        let end = referenceStart + reference.count
        if start > end {
            reference += [Float](repeating: 0, count: start - end)
        } else if start < end {
            // Overlap after a resync: keep what is already there.
            let skip = end - start
            guard skip < samples.count else { return previous }
            reference += samples[skip...]
            return previous
        }
        reference += samples
        return previous
    }

    /// Adds microphone samples starting at timeline index `start`, and returns
    /// whatever could be cleaned so far, with the index of its first sample.
    public func addMicrophone(_ samples: [Float], start: Int) -> (samples: [Float], start: Int)? {
        let previous = flushBeforeGap(at: start)
        if mic.isEmpty {
            if start - micStart > Self.restartGap { resetProbe() }
            micStart = start
        }
        let end = micStart + mic.count
        if start > end { mic += [Float](repeating: 0, count: start - end) }
        if start >= end {
            mic += samples
        } else if end - start < samples.count {
            mic += samples[(end - start)...]
        }
        // The two sides of a pause need separate timestamps. If the old
        // tail went out now, the next packet or flush will drain this one.
        return previous ?? drain(force: false)
    }

    private func flushBeforeGap(at start: Int) -> (samples: [Float], start: Int)? {
        guard !mic.isEmpty, start - (micStart + mic.count) > Self.restartGap else { return nil }
        return flush()
    }

    /// Cleans everything held, padding the call audio with silence, for the end
    /// of the recording.
    public func flush() -> (samples: [Float], start: Int)? {
        drain(force: true)
    }

    private func resetProbe() {
        chosenLead = nil
        earlyMatch = nil
        micProbe.removeAll(keepingCapacity: true)
        remoteProbe.removeAll(keepingCapacity: true)
    }

    /// Moving an already delayed reference can let the first remote sentence
    /// through while the filter learns. Look for the same waveform on both
    /// tracks and advance the reference only if the microphone heard it first.
    private func probe(_ input: [Float], _ played: ArraySlice<Float>) {
        micProbe += input
        remoteProbe += played
        let width = 2_048
        let margin = 1_920
        guard micProbe.count >= width + 2 * margin else { return }
        defer {
            micProbe.removeAll(keepingCapacity: true)
            remoteProbe.removeAll(keepingCapacity: true)
        }
        let center = Array(micProbe[margin..<(margin + width)])
        let power = vDSP.sumOfSquares(center)
        guard power > 0.0001, vDSP.sumOfSquares(remoteProbe) > 0.0001 else { return }
        var products = [Float](repeating: 0, count: 2 * margin + 1)
        let count = vDSP_Length(products.count)
        vDSP_conv(remoteProbe, 1, center, 1, &products, 1, count, vDSP_Length(width))
        guard let peak = products.indices.max(by: { abs(products[$0]) < abs(products[$1]) }) else { return }
        let other = vDSP.sumOfSquares(remoteProbe[peak..<(peak + width)])
        guard other > 0.0001, abs(products[peak]) > 0.35 * sqrt(power * other) else { return }
        let advance = peak - margin
        guard advance > 0, advance <= leadFrames else {
            chosenLead = 0
            return
        }
        // A brief overlap can look like an early echo. Wait for two
        // matches within 3 ms of each other before shifting the reference.
        if let earlyMatch, abs(earlyMatch - advance) <= 48 {
            chosenLead = leadFrames
        }
        earlyMatch = advance
    }

    private func drain(force: Bool) -> (samples: [Float], start: Int)? {
        let start = micStart
        var out: [Float] = []
        let wait = Int(Self.maximumWaitSeconds * LiveTrackResampler.sampleRate)
        while mic.count >= block || (force && !mic.isEmpty) {
            let blockEnd = micStart + block
            let referenceEnd = referenceStart + reference.count
            let required = blockEnd + (chosenLead ?? leadFrames)
            guard force || referenceEnd >= required || micStart + mic.count - blockEnd >= wait else { break }
            var chunk = Array(mic.prefix(block))
            let real = chunk.count
            if real < block { chunk += [Float](repeating: 0, count: block - real) }
            var played = [Float](repeating: 0, count: block)
            let aligned = micStart - referenceStart
            if leadFrames > 0, chosenLead == nil, aligned >= 0, aligned + block <= reference.count {
                probe(chunk, reference[aligned..<(aligned + block)])
            } else if chosenLead == nil && !micProbe.isEmpty {
                resetProbe()
            }
            let from = aligned + (chosenLead ?? 0)
            for offset in 0..<block {
                let index = from + offset
                if index >= 0, index < reference.count { played[offset] = reference[index] }
            }
            if !canceller.process(microphone: &chunk, reference: played) {
                // A refused block passes through rather than leaving a hole.
                chunk = Array(mic.prefix(block)) + [Float](repeating: 0, count: block - real)
            }
            out += chunk.prefix(real)
            mic.removeFirst(real)
            micStart += real
        }
        // The call audio before the microphone's position is no longer needed.
        let keepFrom = micStart - referenceStart
        if keepFrom > 0 {
            let drop = min(keepFrom, reference.count)
            reference.removeFirst(drop)
            referenceStart += drop
        }
        return out.isEmpty ? nil : (out, start)
    }
}
