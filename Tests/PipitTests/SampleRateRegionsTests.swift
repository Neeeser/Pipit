import Foundation
import PipitCore
import Testing

@Suite("True sample rate regions")
struct SampleRateRegionsTests {
    /// Anchors every `step` host seconds for a stretch that really ran at `rate`.
    private func anchors(
        rate: Double, from startFrame: Int64 = 0, host startHost: Double = 1_000, seconds: Double,
        step: Double = 5
    ) -> [TimingAnchor] {
        var result: [TimingAnchor] = []
        var elapsed = 0.0
        while elapsed <= seconds + 1e-9 {
            result.append(
                TimingAnchor(frame: startFrame + Int64((elapsed * rate).rounded()), hostTime: startHost + elapsed))
            elapsed += step
        }
        return result
    }

    private func evidence(
        label: Double, rate: Double, seconds: Double = 30, trusted: Bool = true
    ) -> SegmentRateEvidence {
        SegmentRateEvidence(
            labelRate: label, frameCount: Int64(rate * seconds),
            anchors: anchors(rate: rate, seconds: seconds), trustsUnstandardRates: trusted
        )
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let label: Double
        let rate: Double
        let expected: Double
        var testDescription: String { name }
    }

    @Test(
        "a segment runs at the rate its anchors measure",
        arguments: [
            Case(name: "correct label", label: 48_000, rate: 48_000, expected: 48_000),
            Case(name: "16 kHz under a 48 kHz label", label: 48_000, rate: 16_000, expected: 16_000),
            Case(name: "44.1 kHz under a 48 kHz label", label: 48_000, rate: 44_100, expected: 44_100),
            Case(name: "8 kHz under a 48 kHz label", label: 48_000, rate: 8_000, expected: 8_000),
            Case(name: "24 kHz under a 48 kHz label", label: 48_000, rate: 24_000, expected: 24_000),
            Case(name: "48 kHz under a 16 kHz label", label: 16_000, rate: 48_000, expected: 48_000),
            Case(name: "clock drift stays the label", label: 48_000, rate: 47_900, expected: 48_000),
            Case(name: "a rate near 16 kHz snaps to it", label: 48_000, rate: 16_120, expected: 16_000),
        ])
    func segmentRate(_ testCase: Case) {
        let regions = SampleRateRegions.resolve([evidence(label: testCase.label, rate: testCase.rate)])
        #expect(regions.count == 1)
        #expect(regions[0].count == 1)
        #expect(regions[0][0].sampleRate == testCase.expected)
        #expect(regions[0][0].startFrame == 0)
        #expect(regions[0][0].endFrame == Int64(testCase.rate * 30))
    }

    @Test("a rate no standard rate explains is taken as measured")
    func unstandardRateIsMeasured() {
        let regions = SampleRateRegions.resolve([evidence(label: 48_000, rate: 36_500)])
        #expect(regions[0][0].sampleRate.rounded() == 36_500)
    }

    @Test("an interval shorter than the minimum is not evidence")
    func shortIntervalIsNotEvidence() {
        let short = SegmentRateEvidence(
            labelRate: 48_000, frameCount: 16_000,
            anchors: anchors(rate: 16_000, seconds: 1, step: 1), trustsUnstandardRates: true
        )
        #expect(
            SampleRateRegions.resolve([short])[0] == [RateRegion(startFrame: 0, endFrame: 16_000, sampleRate: 48_000)])
    }

    @Test("an interval with a gap or seam in it is skipped, and inherits the rate around it")
    func interruptedIntervalIsSkipped() {
        // Five seconds of 16 kHz, a gap, five more. The interrupted interval
        // alone would measure about 8 kHz.
        let list = [
            TimingAnchor(frame: 0, hostTime: 1_000),
            TimingAnchor(frame: 80_000, hostTime: 1_005),
            TimingAnchor(frame: 120_000, hostTime: 1_010, interrupted: true),
            TimingAnchor(frame: 200_000, hostTime: 1_015),
        ]
        let regions = SampleRateRegions.resolve([
            SegmentRateEvidence(labelRate: 48_000, frameCount: 200_000, anchors: list, trustsUnstandardRates: true)
        ])
        #expect(regions[0] == [RateRegion(startFrame: 0, endFrame: 200_000, sampleRate: 16_000)])
    }

    @Test("a restart inside an interval keeps it from being measured")
    func restartInsideIntervalIsSkipped() {
        var input = evidence(label: 48_000, rate: 48_000, seconds: 10)
        input.restartHostTimes = [1_002]
        // Both intervals either side of the restart still measure.
        #expect(SampleRateRegions.resolve([input])[0].count == 1)
        input.anchors = [TimingAnchor(frame: 0, hostTime: 1_000), TimingAnchor(frame: 160_000, hostTime: 1_010)]
        // The one interval holds the restart, so there is nothing to measure.
        #expect(SampleRateRegions.resolve([input])[0][0].sampleRate == 48_000)
    }

    @Test("a pause leaves each run measured on its own")
    func pauseBetweenRuns() {
        let before = evidence(label: 48_000, rate: 16_000)
        var after = evidence(label: 48_000, rate: 48_000)
        // The second run starts minutes later on the host clock.
        after.anchors = anchors(rate: 48_000, host: 1_900, seconds: 30)
        let regions = SampleRateRegions.resolve([before, after])
        #expect(regions[0][0].sampleRate == 16_000)
        #expect(regions[1][0].sampleRate == 48_000)
    }

    @Test("a rate that changes between segments gives each its own")
    func changeBetweenSegments() {
        let regions = SampleRateRegions.resolve([
            evidence(label: 48_000, rate: 44_100), evidence(label: 48_000, rate: 16_000),
        ])
        #expect(regions[0][0].sampleRate == 44_100)
        #expect(regions[1][0].sampleRate == 16_000)
    }

    @Test("a switch inside an anchored segment is split at the frame it happened")
    func switchInsideAnchoredSegment() {
        // 12 s at 44.1 kHz then 18 s at 16 kHz, anchors every 5 s. The interval
        // from 10 s to 15 s holds the switch at 12 s.
        let first = 44_100.0
        let second = 16_000.0
        var list: [TimingAnchor] = []
        for second5 in 0...6 {
            let host = Double(second5 * 5)
            let frames: Double =
                host <= 12 ? host * first : 12 * first + (host - 12) * second
            list.append(TimingAnchor(frame: Int64(frames.rounded()), hostTime: 1_000 + host))
        }
        let total = list.last?.frame ?? 0
        let input = [
            evidence(label: 48_000, rate: 44_100, seconds: 30),
            SegmentRateEvidence(labelRate: 48_000, frameCount: total, anchors: list, trustsUnstandardRates: true),
            evidence(label: 48_000, rate: 16_000, seconds: 30),
        ]
        let regions = SampleRateRegions.resolve(input)[1]
        #expect(regions.map(\.sampleRate) == [44_100, 16_000])
        let switchFrame = Int64((12 * first).rounded())
        #expect(abs(regions[0].endFrame - switchFrame) < 200)
        #expect(regions[0].endFrame == regions[1].startFrame)
        #expect(regions[1].endFrame == total)
    }

    @Test("with no anchors, one measurement per segment decides it")
    func noAnchorsSegmentMeasurement() {
        let rotation = SegmentRateEvidence(
            labelRate: 48_000, frameCount: 1_323_000,
            anchors: [TimingAnchor(frame: 0, hostTime: 1_000), TimingAnchor(frame: 1_323_000, hostTime: 1_030)],
            trustsUnstandardRates: false
        )
        #expect(SampleRateRegions.resolve([rotation])[0][0].sampleRate == 44_100)
    }

    @Test("with no anchors, a segment holding a switch is solved from its neighbours")
    func noAnchorsSwitchSegment() {
        // 12 s at 44.1 kHz and 18 s at 16 kHz in one segment, seen only as
        // its frame count over its host span.
        let frames = Int64(12 * 44_100 + 18 * 16_000)
        let middle = SegmentRateEvidence(
            labelRate: 48_000, frameCount: frames,
            anchors: [TimingAnchor(frame: 0, hostTime: 1_000), TimingAnchor(frame: frames, hostTime: 1_030)],
            trustsUnstandardRates: false
        )
        func whole(_ rate: Double) -> SegmentRateEvidence {
            SegmentRateEvidence(
                labelRate: 48_000, frameCount: Int64(rate * 30),
                anchors: [
                    TimingAnchor(frame: 0, hostTime: 1_000), TimingAnchor(frame: Int64(rate * 30), hostTime: 1_030),
                ],
                trustsUnstandardRates: false
            )
        }
        let regions = SampleRateRegions.resolve([whole(44_100), middle, whole(16_000)])
        #expect(regions[1].map(\.sampleRate) == [44_100, 16_000])
        #expect(regions[1][0].endFrame == Int64(12 * 44_100))
    }

    @Test("with no anchors, a measurement no neighbour explains is not believed")
    func noAnchorsUnexplainedMeasurement() {
        // A first segment that carries a pre-roll seam measures 36.5 kHz.
        let seam = SegmentRateEvidence(
            labelRate: 48_000, frameCount: 1_440_081,
            anchors: [TimingAnchor(frame: 0, hostTime: 1_000), TimingAnchor(frame: 1_440_081, hostTime: 1_039.4)],
            trustsUnstandardRates: false
        )
        let regions = SampleRateRegions.resolve([seam, evidence(label: 48_000, rate: 44_100, trusted: false)])
        #expect(regions[0][0].sampleRate == 44_100)
    }

    @Test("with no evidence at all the label stands")
    func noEvidence() {
        let bare = SegmentRateEvidence(
            labelRate: 48_000, frameCount: 96_000, anchors: [], trustsUnstandardRates: false
        )
        #expect(
            SampleRateRegions.resolve([bare])[0] == [RateRegion(startFrame: 0, endFrame: 96_000, sampleRate: 48_000)])
    }

    @Test("an open segment has no regions to measure but keeps its place")
    func openSegment() {
        let open = SegmentRateEvidence(labelRate: 48_000, frameCount: nil, anchors: [], trustsUnstandardRates: false)
        #expect(SampleRateRegions.resolve([open])[0].count == 1)
    }

    @Test("the switch point solves from the frame count against the host span")
    func solveSwitch() {
        let frames = Int64(12 * 44_100 + 18 * 16_000)
        #expect(
            SampleRateRegions.solveSwitch(frames: frames, hostSeconds: 30, rateBefore: 44_100, rateAfter: 16_000)
                == Int64(12 * 44_100))
        // Rates in the other order.
        let reverse = Int64(10 * 16_000 + 20 * 48_000)
        #expect(
            SampleRateRegions.solveSwitch(frames: reverse, hostSeconds: 30, rateBefore: 16_000, rateAfter: 48_000)
                == Int64(10 * 16_000))
        // No switch can explain a span that is shorter than the faster rate allows.
        #expect(
            SampleRateRegions.solveSwitch(frames: 1_000_000, hostSeconds: 1, rateBefore: 44_100, rateAfter: 16_000)
                == nil)
        #expect(
            SampleRateRegions.solveSwitch(frames: 1_000, hostSeconds: 1, rateBefore: 16_000, rateAfter: 16_000) == nil)
    }

    @Test("standard rates snap and stray ones do not")
    func snapping() {
        #expect(SampleRateRegions.snap(16_100) == 16_000)
        #expect(SampleRateRegions.snap(44_000) == 44_100)
        #expect(SampleRateRegions.snap(192_500) == 192_000)
        #expect(SampleRateRegions.snap(36_500) == nil)
    }
}

@Suite("Timeline true rates")
struct TimelineTrueRateTests {
    private func line(_ event: ManifestEvent, host: Double) -> ManifestLine {
        ManifestLine(hostTime: host, wallClock: Date(timeIntervalSince1970: 1_800_000_000 + host), event: event)
    }

    /// A track of rotated 48 kHz segments that really ran at `rate`.
    private func lines(rate: Double, segments: Int, anchored: Bool) -> [ManifestLine] {
        var result: [ManifestLine] = []
        var host = 1_000.0
        var startFrame: Int64 = 0
        for index in 1...segments {
            let frames = Int64(rate * 30)
            result.append(
                line(
                    .segmentOpen(
                        .init(
                            track: .remote, index: index, file: "system.\(index).caf", firstFrameHostTime: nil,
                            startFrame: startFrame, sampleRate: 48_000, channelCount: 1,
                            reason: index == 1 ? "start" : "rotate")), host: host))
            if anchored {
                let list = (0...5).map {
                    TimingAnchor(frame: Int64(rate * Double($0) * 5), hostTime: host + Double($0) * 5)
                }
                result.append(line(.timingAnchors(.init(track: .remote, index: index, anchors: list)), host: host + 30))
            }
            result.append(
                line(
                    .segmentClose(
                        .init(
                            track: .remote, index: index, frameCount: frames, byteCount: frames * 4,
                            seconds: Double(frames) / 48_000, firstFrameHostTime: host, reason: "rotate")),
                    host: host + 30))
            host += 30
            startFrame += frames
        }
        return result
    }

    @Test("a mislabelled track is timed at its true rate, with or without anchors")
    func durationUsesTrueRate() {
        for anchored in [true, false] {
            let timeline = ManifestReader.timeline(
                from: ManifestReadResult(
                    lines: lines(rate: 16_000, segments: 3, anchored: anchored), hasTruncatedTail: false,
                    unrecognisedLines: 0))
            // The last segment has no successor to measure against without anchors, so
            // it takes the rate of the one before it.
            #expect(abs(timeline.duration(track: .remote) - 90) < 0.01)
            #expect(timeline.tracksWithWrongSampleRate == [.remote])
        }
    }

    @Test("a correctly labelled track is untouched")
    func correctLabel() {
        let timeline = ManifestReader.timeline(
            from: ManifestReadResult(
                lines: lines(rate: 48_000, segments: 3, anchored: true), hasTruncatedTail: false, unrecognisedLines: 0))
        #expect(abs(timeline.duration(track: .remote) - 90) < 0.01)
        #expect(timeline.tracksWithWrongSampleRate.isEmpty)
    }

    @Test("anchors round-trip through the manifest and old manifests still read")
    func anchorsRoundTrip() throws {
        let original = line(
            .timingAnchors(
                .init(
                    track: .mic, index: 3,
                    anchors: [
                        TimingAnchor(frame: 0, hostTime: 5.5),
                        TimingAnchor(frame: 240_000, hostTime: 10.5, interrupted: true),
                    ]
                )), host: 11)
        let data = try ManifestCoding.makeEncoder().encode(original)
        #expect(String(decoding: data, as: UTF8.self).contains("\"ev\":\"timing_anchors\""))
        #expect(try ManifestCoding.makeDecoder().decode(ManifestLine.self, from: data) == original)
        let old = ManifestReader.timeline(
            from: ManifestReadResult(
                lines: lines(rate: 48_000, segments: 2, anchored: false), hasTruncatedTail: false, unrecognisedLines: 0)
        )
        #expect(old.segments.allSatisfy { $0.anchors.isEmpty })
    }
}
