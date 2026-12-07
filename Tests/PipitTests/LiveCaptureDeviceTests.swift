import Foundation
import PipitCore
import Testing

@testable import PipitAudio

private var liveCaptureEnabled: Bool {
    ProcessInfo.processInfo.environment["PIPIT_LIVE_CAPTURE"] == "1"
}

/// Records from the real devices on this Mac and checks every segment was
/// written at the rate it says.
///
/// Skipped unless `PIPIT_LIVE_CAPTURE=1`, because it needs Microphone and
/// System Audio Recording access for whatever runs the tests, and it plays a
/// quiet tone through the default output. Set `PIPIT_LIVE_HEADSET` to the name
/// of a Bluetooth headset's input to have another process open its microphone
/// partway through, which switches the headset into its headset profile and
/// back: the case that once wrote call audio three times too fast and left the
/// microphone track empty.
@Suite(
    "LiveCaptureDevice",
    .enabled(if: liveCaptureEnabled, "set PIPIT_LIVE_CAPTURE=1; optional PIPIT_LIVE_HEADSET=<input name>"),
    .serialized
)
struct LiveCaptureDeviceTests {
    final class Delegate: CaptureEngineDelegate, @unchecked Sendable {
        let warnings = LockedBox<[CaptureWarning]>([])
        func captureEngineDidUpdateHealth(_ snapshot: CaptureHealthSnapshot) {}
        func captureEngineDidRaiseWarning(_ warning: CaptureWarning) { warnings.withLock { $0.append(warning) } }
    }

    @Test("both tracks are written at their true rate through a headset profile switch")
    func writtenAtTrueRate() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(at: layout.segments, withIntermediateDirectories: true)

        let tone = root.appendingPathComponent("tone.wav")
        try run(
            "/opt/homebrew/bin/ffmpeg",
            [
                "-hide_banner", "-loglevel", "error", "-f", "lavfi",
                "-i", "sine=frequency=440:sample_rate=48000,volume=-40dB", "-ac", "2", "-t", "40", "-y", tone.path,
            ])
        let player = try start("/usr/bin/afplay", [tone.path])
        defer { player.terminate() }

        let delegate = Delegate()
        let engine = CaptureEngine(segmentSeconds: 5, delegate: delegate)
        await engine.arm(scope: .anyApplication, capturesRemote: true)
        try await engine.commit(layout: layout, meetingID: "live", source: .manual)
        try await Task.sleep(for: .seconds(6))

        if let headset = ProcessInfo.processInfo.environment["PIPIT_LIVE_HEADSET"] {
            let index = try avfoundationIndex(of: headset)
            let opener = try start(
                "/opt/homebrew/bin/ffmpeg",
                [
                    "-hide_banner", "-loglevel", "error", "-f", "avfoundation", "-i", ":\(index)",
                    "-t", "10", "-f", "null", "-",
                ])
            try await Task.sleep(for: .seconds(11))
            opener.terminate()
        }
        try await Task.sleep(for: .seconds(6))
        _ = await engine.stop(reason: "test")

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        for track in [CaptureTrack.mic, .remote] {
            let segments = timeline.segments(track: track)
            #expect(!segments.isEmpty, "no \(track) segments")
            // Each closed segment's frames against the host time to the next
            // segment's first frame: the rate the audio really ran at.
            for (segment, next) in zip(segments, segments.dropFirst()) {
                guard let frames = segment.frameCount, let start = segment.resolvedFirstFrameHostTime,
                    let end = next.resolvedFirstFrameHostTime, end > start, next.openReason == "rotate"
                else { continue }
                let measured = Double(frames) / (end - start)
                let label = segment.format.sampleRate
                let line =
                    "    \(track) segment \(segment.index): label \(Int(label)), measured \(Int(measured.rounded()))"
                print(line)
                #expect(abs(measured / label - 1) < 0.03, Comment(rawValue: line))
            }
        }
        let lines = try ManifestReader.read(contentsOf: layout.manifest).lines
        for line in lines {
            if case .micBind(let bind) = line.event {
                print(
                    "    mic_bind: choice=\(bind.choice ?? "-") transport=\(bind.deviceTransport ?? "-") track=\(bind.trackSampleRate) output=\(bind.outputSampleRate ?? 0)"
                )
            }
            if case .remoteBind(let bind) = line.event {
                print("    remote_bind: clock=\(bind.clock ?? "-") rate=\(bind.sampleRate ?? 0)")
            }
        }
        #expect(delegate.warnings.withLock { $0 }.isEmpty, "warnings: \(delegate.warnings.withLock { $0 })")
    }

    private func run(_ path: String, _ arguments: [String]) throws {
        let process = try start(path, arguments)
        process.waitUntilExit()
    }

    private func start(_ path: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// ffmpeg's avfoundation index for an input device name.
    private func avfoundationIndex(of name: String) throws -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        process.arguments = ["-hide_banner", "-f", "avfoundation", "-list_devices", "true", "-i", ""]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let audio = output.components(separatedBy: "audio devices:").last ?? ""
        for line in audio.split(separator: "\n") where line.hasSuffix("] \(name)") {
            if let open = line.lastIndex(of: "["), let close = line.lastIndex(of: "]"),
                let index = Int(line[line.index(after: open)..<close])
            {
                return index
            }
        }
        throw CocoaError(.fileNoSuchFile)
    }
}
