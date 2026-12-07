import Foundation

/// A frame inside a segment paired with the host time it arrived at.
///
/// Anchors are what let a reader measure the rate a segment's frames really ran
/// at. The label on a segment says what the writer was told; two anchors say how
/// many frames passed in how many seconds of the capture clock.
public struct TimingAnchor: Codable, Sendable, Equatable {
    /// Frame offset within the segment of the packet that carried `hostTime`.
    public let frame: Int64
    public let hostTime: Double
    /// Something happened between the previous anchor and this one that makes
    /// the pair unfit for measuring a rate: silence written for a gap, a seam
    /// after the pre-roll, or a packet that arrived out of step. The frames in
    /// that interval are partly synthetic or the host time skipped.
    public let interrupted: Bool

    public init(frame: Int64, hostTime: Double, interrupted: Bool = false) {
        self.frame = frame
        self.hostTime = hostTime
        self.interrupted = interrupted
    }
}

/// A stretch of one segment that ran at a single sample rate.
public struct RateRegion: Sendable, Equatable {
    public let startFrame: Int64
    /// Exclusive. `Int64.max` for a segment whose length is only known from disk.
    public let endFrame: Int64
    public let sampleRate: Double

    public init(startFrame: Int64, endFrame: Int64, sampleRate: Double) {
        self.startFrame = startFrame
        self.endFrame = endFrame
        self.sampleRate = sampleRate
    }

    public var frames: Int64 { endFrame - startFrame }

    public var seconds: Double {
        guard sampleRate > 0, endFrame != .max else { return 0 }
        return Double(frames) / sampleRate
    }
}

/// What one segment contributes to the search for the rate its frames ran at.
public struct SegmentRateEvidence: Sendable, Equatable {
    public var labelRate: Double
    public var frameCount: Int64?
    /// Anchors in frame order. A manifest without them supplies the segment's
    /// first host time and, when the next segment follows directly, that
    /// segment's first host time, at `frameCount`.
    public var anchors: [TimingAnchor]
    /// Whether a rate that matches no standard rate may be taken as measured.
    /// Anchors written by the recorder are exact. Two segment starts from an
    /// old manifest can hide a pre-roll seam, so there a rate no standard rate
    /// explains says nothing.
    public var trustsUnstandardRates: Bool
    /// Host times at which the track's source was restarted. An interval a
    /// restart falls inside may have lost audio without leaving a mark.
    public var restartHostTimes: [Double]
    /// Host times at which the writer filled a stall with silence, up to its
    /// cap. A stall longer than the cap leaves fewer frames than host seconds,
    /// so the boundary measurement reads as a slower rate. Fills shorter than
    /// the cap lose nothing and do not belong here.
    public var gapFilledHostTimes: [Double]

    public init(
        labelRate: Double, frameCount: Int64?, anchors: [TimingAnchor],
        trustsUnstandardRates: Bool, restartHostTimes: [Double] = [], gapFilledHostTimes: [Double] = []
    ) {
        self.labelRate = labelRate
        self.frameCount = frameCount
        self.anchors = anchors
        self.trustsUnstandardRates = trustsUnstandardRates
        self.restartHostTimes = restartHostTimes
        self.gapFilledHostTimes = gapFilledHostTimes
    }
}

/// Works out the rate each stretch of a track's frames really ran at.
///
/// A segment is labelled with the format the writer was told to expect. When the
/// source delivers audio at another rate, as a Bluetooth headset does when it
/// changes profile, the file holds frames at one rate under a label for another
/// and plays back at the wrong speed. The capture clock does not lie, so the
/// frames between two anchors over the host seconds between them are the rate.
public enum SampleRateRegions {
    /// Rates a device is likely to run at. A measured rate within
    /// `snapTolerance` of one of these is taken to be it.
    public static let standardRates: [Double] = [
        8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000,
        64_000, 88_200, 96_000, 176_400, 192_000,
    ]

    /// How far a measurement may sit from the label before the label is
    /// doubted. Capture clocks agree with the host clock to a fraction of a
    /// percent, so this is well above noise and well below the nearest pair of
    /// standard rates (44.1 and 48 kHz are 8.8% apart).
    public static let labelTolerance = 0.03

    /// How far a measurement may sit from a standard rate and still be it.
    public static let snapTolerance = 0.015

    /// Shorter than this, packet timing jitter is a large share of the measurement.
    public static let minimumIntervalSeconds = 2.0

    /// How close to either end of a boundary-measured interval a restart spoils
    /// it. A restart a moment before or after a segment boundary has lost the
    /// audio around that boundary without leaving a mark.
    public static let eventMargin = 2.0

    /// A silence fill at least this long reached the writer's smallest cap, so
    /// the stall it covers may have been longer than the frames written for it.
    public static let cappedFillSeconds = 5.0

    public static func snap(_ measured: Double) -> Double? {
        guard measured > 0 else { return nil }
        let nearest = standardRates.min { abs($0 - measured) < abs($1 - measured) }
        guard let nearest, abs(nearest - measured) / nearest <= snapTolerance else { return nil }
        return nearest
    }

    /// Where inside a stretch of `frames` frames, spanning `hostSeconds` of the
    /// capture clock, the rate changed from `rateBefore` to `rateAfter`.
    ///
    /// With `f` frames before the switch, `f / rateBefore + (frames - f) / rateAfter`
    /// equals the host span, which is linear in `f`. Nil when the two rates are
    /// the same or the span cannot be explained by any switch point between them.
    public static func solveSwitch(
        frames: Int64, hostSeconds: Double, rateBefore: Double, rateAfter: Double
    ) -> Int64? {
        guard frames > 0, hostSeconds > 0, rateBefore > 0, rateAfter > 0, rateBefore != rateAfter
        else { return nil }
        let total = Double(frames)
        let solved = (hostSeconds - total / rateAfter) / (1 / rateBefore - 1 / rateAfter)
        // A little slack for the clock's own jitter, none for a span that no
        // mix of the two rates can produce.
        let slack = 0.01 * total
        guard solved >= -slack, solved <= total + slack else { return nil }
        return Int64(min(max(solved, 0), total).rounded())
    }

    private struct Interval {
        var segment: Int
        var start: Int64
        var end: Int64
        var label: Double
        var trusted: Bool
        var measured: Double?
        var hostSeconds: Double
        var rate: Double?
        /// Left unmeasured because a stall or restart spoils it. Another
        /// segment's rate says nothing about it, so the label stands.
        var labelOnly = false
    }

    /// The rate regions of each segment, in the order given, which is one
    /// track's segments in recording order.
    public static func resolve(_ segments: [SegmentRateEvidence]) -> [[RateRegion]] {
        var intervals: [Interval] = []
        for (index, evidence) in segments.enumerated() {
            intervals.append(contentsOf: self.intervals(of: evidence, segment: index))
        }

        // Pass one: intervals that confirm the label or snap to a standard rate.
        for position in intervals.indices {
            guard let measured = intervals[position].measured else { continue }
            let label = intervals[position].label
            if label > 0, abs(measured - label) / label <= labelTolerance {
                intervals[position].rate = label
            } else if let snapped = snap(measured) {
                intervals[position].rate = snapped
            }
        }

        // Pass two: a measurement no rate explains is either a switch inside
        // the interval, when the rates on either side differ and it lies
        // between them, or a rate the device really ran at.
        var position = 0
        while position < intervals.count {
            defer { position += 1 }
            guard intervals[position].rate == nil, let measured = intervals[position].measured else { continue }
            let before = intervals[..<position].last { $0.rate != nil }?.rate
            let after = intervals[(position + 1)...].first { $0.rate != nil }?.rate
            if let before, let after, before != after,
                measured > min(before, after), measured < max(before, after),
                let split = solveSwitch(
                    frames: intervals[position].end - intervals[position].start,
                    hostSeconds: intervals[position].hostSeconds,
                    rateBefore: before, rateAfter: after
                )
            {
                var first = intervals[position]
                var second = intervals[position]
                first.end = first.start + split
                first.rate = before
                second.start = first.end
                second.rate = after
                intervals.replaceSubrange(position...position, with: [first, second])
                position += 1
            } else if intervals[position].trusted {
                intervals[position].rate = measured
            }
        }

        // Pass three: no evidence either way. A neighbour from the same labelled
        // format carries its rate over, since the device state that mislabelled
        // it did not change. Anything else is taken at its label.
        for position in intervals.indices where intervals[position].rate == nil {
            let label = intervals[position].label
            if intervals[position].labelOnly {
                intervals[position].rate = label
                continue
            }
            let previous = intervals[..<position].last { $0.rate != nil }
            let following = intervals[(position + 1)...].first { $0.rate != nil }
            let neighbour =
                previous.flatMap { $0.label == label ? $0.rate : nil }
                ?? following.flatMap { $0.label == label ? $0.rate : nil }
            intervals[position].rate = neighbour ?? label
        }

        var regions = [[RateRegion]](repeating: [], count: segments.count)
        for interval in intervals {
            guard let rate = interval.rate, interval.end > interval.start else { continue }
            if let last = regions[interval.segment].last, last.sampleRate == rate {
                regions[interval.segment][regions[interval.segment].count - 1] = RateRegion(
                    startFrame: last.startFrame, endFrame: interval.end, sampleRate: rate
                )
            } else {
                regions[interval.segment].append(
                    RateRegion(startFrame: interval.start, endFrame: interval.end, sampleRate: rate)
                )
            }
        }
        return regions
    }

    private static func intervals(of evidence: SegmentRateEvidence, segment: Int) -> [Interval] {
        let end = evidence.frameCount ?? .max
        let anchors = evidence.anchors.sorted { $0.frame < $1.frame }
        var result: [Interval] = []
        for (a, b) in zip(anchors, anchors.dropFirst()) {
            let frames = b.frame - a.frame
            let seconds = b.hostTime - a.hostTime
            var measured: Double?
            // Two segment starts from an old manifest span everything between,
            // so a stall or restart near or inside them can hide lost audio.
            let spoiled =
                !evidence.trustsUnstandardRates
                && (evidence.gapFilledHostTimes.contains {
                    $0 > a.hostTime - eventMargin && $0 < b.hostTime + eventMargin
                }
                    || evidence.restartHostTimes.contains {
                        abs($0 - a.hostTime) < eventMargin || abs($0 - b.hostTime) < eventMargin
                    })
            if frames > 0, seconds >= minimumIntervalSeconds, !b.interrupted, !spoiled,
                !evidence.restartHostTimes.contains(where: { $0 > a.hostTime && $0 < b.hostTime })
            {
                measured = Double(frames) / seconds
            }
            result.append(
                Interval(
                    segment: segment, start: a.frame, end: b.frame, label: evidence.labelRate,
                    trusted: evidence.trustsUnstandardRates, measured: measured, hostSeconds: seconds,
                    rate: nil, labelOnly: spoiled
                ))
        }
        guard !result.isEmpty else {
            return end > 0
                ? [
                    Interval(
                        segment: segment, start: 0, end: end, label: evidence.labelRate,
                        trusted: false, measured: nil, hostSeconds: 0, rate: nil)
                ] : []
        }
        // The frames before the first anchor and after the last belong to the
        // nearest interval; there is nothing to measure them by.
        result[0].start = 0
        result[result.count - 1].end = max(end, result[result.count - 1].end)
        return result
    }
}
