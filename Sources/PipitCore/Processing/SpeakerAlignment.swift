import Foundation

/// A span on the meeting timeline waiting to be attributed: one ASR word, or a
/// whole segment when the transcription backend returned no word timings.
public struct TimedSpan: Sendable, Equatable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double { max(0, end - start) }
}

/// Attributes transcribed spans to diarization clusters.
///
/// The cluster that covers the most time wins. A span with no overlap can
/// still take the nearest cluster within the fallback distance.
public enum SpeakerAlignment {
    public struct Statistics: Sendable, Equatable {
        public var byOverlap = 0
        public var byNearest = 0
        public var unassigned = 0
        /// Spans that overlapped more than one distinct cluster.
        public var straddled = 0

        public init() {}

        public var attributed: Int { byOverlap + byNearest }
        public var total: Int { attributed + unassigned }
        public var attributedShare: Double {
            total == 0 ? 0 : Double(attributed) / Double(total)
        }
    }

    /// Default gap within which a span with no overlap adopts its nearest
    /// cluster.
    public static let nearestFallbackSeconds: Double = 0.5

    /// Returns one cluster id per span, in the order the spans were given.
    public static func assign(
        spans: [TimedSpan],
        to intervals: [DiarizationInterval],
        nearestWithinSeconds: Double = nearestFallbackSeconds
    ) -> (clusters: [String?], statistics: Statistics) {
        var statistics = Statistics()
        guard !intervals.isEmpty else {
            statistics.unassigned = spans.count
            return (Array(repeating: nil, count: spans.count), statistics)
        }
        let sorted = intervals.sorted { $0.start < $1.start }
        // Latest end seen so far, so the forward scan can start from the first
        // interval that could possibly reach this span.
        var maximumEnd = [Double](repeating: 0, count: sorted.count)
        var running = -Double.greatestFiniteMagnitude
        for index in sorted.indices {
            running = max(running, sorted[index].end)
            maximumEnd[index] = running
        }

        var result = [String?]()
        result.reserveCapacity(spans.count)

        for span in spans {
            var coverage: [String: (seconds: Double, end: Double, first: Int)] = [:]
            var nearest: String?
            var nearestGap = Double.greatestFiniteMagnitude

            var index = firstIndexReaching(span.start - nearestWithinSeconds, in: sorted, maximumEnd: maximumEnd)
            while index < sorted.count, sorted[index].start <= span.end + nearestWithinSeconds {
                let interval = sorted[index]
                let start = max(span.start, interval.start)
                let end = min(span.end, interval.end)
                if end > start {
                    // A turn can be split across intervals. Count each part once,
                    // even if two intervals from the same cluster overlap.
                    let prior = coverage[interval.clusterID] ?? (seconds: 0, end: start, first: index)
                    let added = max(0, end - max(start, prior.end))
                    coverage[interval.clusterID] = (prior.seconds + added, max(prior.end, end), prior.first)
                } else if nearestWithinSeconds > 0 {
                    let gap =
                        interval.start > span.end
                        ? interval.start - span.end
                        : span.start - interval.end
                    if gap >= 0, gap < nearestGap {
                        nearestGap = gap
                        nearest = interval.clusterID
                    }
                }
                index += 1
            }

            let best = coverage.max { lhs, rhs in
                if lhs.value.seconds == rhs.value.seconds { return lhs.value.first > rhs.value.first }
                return lhs.value.seconds < rhs.value.seconds
            }
            if let best {
                statistics.byOverlap += 1
                if coverage.count > 1 { statistics.straddled += 1 }
                result.append(best.key)
            } else if let nearest, nearestGap <= nearestWithinSeconds {
                statistics.byNearest += 1
                result.append(nearest)
            } else {
                statistics.unassigned += 1
                result.append(nil)
            }
        }
        return (result, statistics)
    }

    /// Index of the first interval whose end could reach `time`.
    private static func firstIndexReaching(
        _ time: Double, in intervals: [DiarizationInterval], maximumEnd: [Double]
    ) -> Int {
        var low = 0
        var high = intervals.count
        while low < high {
            let middle = (low + high) / 2
            if maximumEnd[middle] < time {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}
