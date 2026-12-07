import Foundation
import PipitCore

/// A speech engine that runs outside Pipit, for `bench --engine
/// external:<name>`.
///
/// A model with no Swift port can still go through the whole pipeline, so its
/// score includes speaker separation, attribution and assembly rather than
/// words alone. Each track is handed to `Benchmarks/engines/transcribe_file.py`
/// with the Python interpreter named by `PIPIT_EXTERNAL_PYTHON`, and the timed
/// words it writes are grouped into segments the way Parakeet's are. The
/// application never uses this backend.
struct ExternalTranscriptionBackend: TranscriptionBackend {
    var engine: String
    var script: URL
    var python: String

    init(engine: String, benchmarks: URL) {
        self.engine = engine
        script = benchmarks.appendingPathComponent("engines/transcribe_file.py")
        python = ProcessInfo.processInfo.environment["PIPIT_EXTERNAL_PYTHON"] ?? "/usr/bin/python3"
    }

    var identifier: String { "external-\(engine)" }
    var isLocal: Bool { true }
    var limits: BackendAudioLimits { .none }
    var timing: TranscriptTiming { .words }

    private struct Word: Decodable {
        var start: Double
        var end: Double
        var text: String
    }

    func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("pipit-external-asr-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [script.path, engine, audio.path, out.path]
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        process.environment = environment
        // Standard error is inherited, so a failing script's traceback lands in
        // the bench log beside the case it broke.
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw BenchCommand.BenchFailure("external engine \(engine) exited with status \(process.terminationStatus)")
        }
        let words = try JSONDecoder().decode([Word].self, from: Data(contentsOf: out))
        progress(1)
        return TranscriptionOutput(
            segments: CtcForcedAlignment.segments(
                from: words.map { CtcForcedAlignment.AlignedWord(text: $0.text, start: $0.start, end: $0.end) },
                pauseSeconds: LocalAlignmentTuning.segmentPauseSeconds,
                maximumSeconds: LocalAlignmentTuning.segmentMaximumSeconds
            ),
            text: words.map(\.text).joined(separator: " ")
        )
    }
}
