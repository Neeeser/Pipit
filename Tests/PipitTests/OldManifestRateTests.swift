import Foundation
import PipitCore
import Testing

/// Manifests written before timing anchors existed: the rate comes only from
/// how far apart consecutive segments began on the capture clock.
@Suite("Measuring the rate from an old manifest")
struct OldManifestRateTests {
    struct Piece: Sendable {
        /// Host seconds the segment spans, to where the next one begins.
        var hostSeconds: Double
        /// Frames the file holds.
        var frames: Int64
        /// Host-clock offsets (from the segment's start) of events inside it.
        var gapFilledAt: [Double] = []
        var restartAt: [Double] = []
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let pieces: [Piece]
        let expected: [[Double]]
        var testDescription: String { name }
    }

    private static func timeline(label: Double, pieces: [Piece]) -> RecordingTimeline {
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        var lines: [ManifestLine] = []
        var start = 100.0
        for (offset, piece) in pieces.enumerated() {
            let index = offset + 1
            let last = offset == pieces.count - 1
            lines.append(
                ManifestLine(
                    hostTime: start, wallClock: wall,
                    event: .segmentOpen(
                        .init(
                            track: .remote, index: index, file: "remote.\(index).caf", firstFrameHostTime: start,
                            startFrame: 0, sampleRate: label, channelCount: 1,
                            reason: offset == 0 ? "start" : "rotate"))))
            for moment in piece.gapFilledAt {
                lines.append(
                    ManifestLine(
                        hostTime: start + moment, wallClock: wall,
                        event: .sourceHealth(.init(track: .remote, state: .recovering, detail: "gap filled 10000 ms"))
                    ))
            }
            for moment in piece.restartAt {
                lines.append(
                    ManifestLine(
                        hostTime: start + moment, wallClock: wall,
                        event: .captureRestart(.init(track: .remote, reason: "source_stalled", restartCount: 1))))
            }
            lines.append(
                ManifestLine(
                    hostTime: start + piece.hostSeconds, wallClock: wall,
                    event: .segmentClose(
                        .init(
                            track: .remote, index: index, frameCount: piece.frames, byteCount: 0,
                            seconds: Double(piece.frames) / label, firstFrameHostTime: start,
                            reason: last ? "stop" : "rotate"))))
            start += piece.hostSeconds
        }
        return ManifestReader.timeline(
            from: ManifestReadResult(lines: lines, hasTruncatedTail: false, unrecognisedLines: 0))
    }

    @Test(
        "an old manifest's boundary measurement is believed only where the interval is clean",
        arguments: [
            Case(
                name: "a mislabelled stretch is measured from boundaries",
                pieces: [
                    Piece(hostSeconds: 30, frames: 30 * 44_100),
                    Piece(hostSeconds: 30, frames: 30 * 16_000),
                    Piece(hostSeconds: 10, frames: 10 * 16_000),
                ],
                expected: [[44_100], [16_000], [16_000]]),
            Case(
                name: "a stall padded short is not read as a slower rate",
                pieces: [
                    // 51 s on the clock and 34 s of frames: exactly 32 kHz if believed.
                    Piece(hostSeconds: 51, frames: 34 * 48_000, gapFilledAt: [40]),
                    Piece(hostSeconds: 30, frames: 30 * 48_000, restartAt: [10]),
                    Piece(hostSeconds: 10, frames: 10 * 48_000),
                ],
                expected: [[48_000], [48_000], [48_000]]),
            Case(
                name: "a restart just past the end of an interval makes it untrusted",
                pieces: [
                    Piece(hostSeconds: 51, frames: 34 * 48_000),
                    Piece(hostSeconds: 30, frames: 30 * 48_000, restartAt: [1]),
                    Piece(hostSeconds: 10, frames: 10 * 48_000),
                ],
                expected: [[48_000], [48_000], [48_000]]),
        ])
    func boundaryMeasurement(_ testCase: Case) {
        let timeline = Self.timeline(label: 48_000, pieces: testCase.pieces)
        let rates = timeline.segments.map { $0.measuredRegions?.map(\.sampleRate) ?? [] }
        #expect(rates == testCase.expected)
    }
}
