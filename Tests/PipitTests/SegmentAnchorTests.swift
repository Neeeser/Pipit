import AVFoundation
import Foundation
import PipitAudio
import PipitCore
import Testing

@Suite("Segment timing anchors")
struct SegmentAnchorTests {
    /// Writes packets of 20 ms of frames at a 48 kHz label arriving every `hostStep`
    /// host seconds, as a source running at 48000 * 0.5 / hostStep Hz would.
    private func record(
        packets: Int, hostStep: Double, skippingHostSeconds skip: Double = 0, afterPacket: Int = -1
    ) throws -> (lines: [ManifestLine], timeline: RecordingTimeline) {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(at: layout.segments, withIntermediateDirectories: true)
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let writer = SegmentWriter(
            track: .remote, layout: layout, manifest: manifest, format: format, segmentSeconds: 600
        )
        var host = 1_000.0
        for index in 0..<packets {
            if index == afterPacket + 1 { host += skip }
            writer.enqueueSynchronously(
                AudioBufferPacket(buffer: AudioFixtures.makeTone(seconds: 0.02, sampleRate: 48_000), hostTime: host))
            host += hostStep
        }
        writer.finish(reason: "test")
        manifest.close()
        let result = try ManifestReader.read(contentsOf: layout.manifest)
        return (result.lines, ManifestReader.timeline(from: result))
    }

    private func anchorEvents(_ lines: [ManifestLine]) -> [ManifestEvent.TimingAnchors] {
        lines.compactMap {
            if case .timingAnchors(let payload) = $0.event { payload } else { nil }
        }
    }

    @Test("anchors come every few seconds, in one manifest line per segment")
    func anchorsAreSparse() throws {
        // 500 packets, one every 60 ms: 30 s of host time. 960 frames per packet is a 16 kHz source.
        let recorded = try record(packets: 500, hostStep: 0.06)
        let events = anchorEvents(recorded.lines)
        #expect(events.count == 1)
        let anchors = try #require(events.first?.anchors)
        #expect(anchors.count >= 5 && anchors.count < 100, "got \(anchors.count)")
        #expect(anchors.first?.frame == 0)
        #expect(anchors.last?.frame == Int64(499 * 960), "the segment closes on its last packet")
        #expect(anchors.allSatisfy { !$0.interrupted })
    }

    @Test("a source delivering 16 kHz under a 48 kHz label is measured from the anchors")
    func mislabelledSourceIsMeasured() throws {
        let recorded = try record(packets: 500, hostStep: 0.06)
        let segment = try #require(recorded.timeline.segments(track: .remote).first)
        #expect(segment.rateRegions.map(\.sampleRate) == [16_000])
        #expect(abs(recorded.timeline.duration(track: .remote) - 30) < 0.01)
        #expect(recorded.timeline.tracksWithWrongSampleRate == [.remote])
    }

    @Test("silence written for a gap is marked and does not bias the rate")
    func gapFillIsMarked() throws {
        // A 3 s hole after packet 249. The writer pads it at the label rate, which
        // would read as a faster source if the interval were measured.
        let recorded = try record(packets: 500, hostStep: 0.06, skippingHostSeconds: 3, afterPacket: 249)
        let anchors = try #require(anchorEvents(recorded.lines).first?.anchors)
        #expect(anchors.filter(\.interrupted).count == 1)
        let segment = try #require(recorded.timeline.segments(track: .remote).first)
        #expect(segment.rateRegions.map(\.sampleRate) == [16_000])
    }
}
