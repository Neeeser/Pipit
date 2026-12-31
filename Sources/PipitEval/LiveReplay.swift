import Foundation
import PipitAudio
import PipitBench
import PipitCore

struct LiveReplayTrack {
    let track: CaptureTrack
    let samples: [Float]
    let leadFrames: Int
    var position = 0

    var nextFrame: Int { leadFrames + position }
    var endFrame: Int { leadFrames + samples.count }
    static func fedFrames(_ tracks: [Self]) -> Int {
        // An ended track must not hold the playback clock still.
        tracks.lazy.filter { $0.position < $0.samples.count }.map(\.nextFrame).min()
            ?? tracks.map(\.endFrame).max() ?? 0
    }
}

struct LiveReplay {
    var tracks: [LiveReplayTrack] = []
    var reference: LiveReference?
    var seconds: Double { Double(tracks.map(\.endFrame).max() ?? 0) / 16_000 }

    private struct Window: Decodable {
        var windowStart: Double?
        var windowSeconds: Double
        var truthSHA256: String?
    }

    init(_ options: LiveSessionCommand.Options) throws {
        let directory = options.meeting
        if let file = options.truth {
            let inputs = try BenchCommand.CallInputs(directory: directory)
            let call = inputs.description
            let truth = try BenchTruth.read(from: file)
            let window = try JSONDecoder().decode(
                Window.self, from: Data(contentsOf: directory.appendingPathComponent("case.json")))
            if let digest = window.truthSHA256, try BenchCommand.sha256(of: file) != digest {
                throw BenchCommand.BenchFailure(
                    "The reference has changed. Regenerate the call and its reference together.")
            }
            guard call.meeting == truth.meeting, truth.agentToSpeaker[call.localAgent] == call.localSpeaker,
                window.windowStart == truth.windowStart, window.windowSeconds == truth.windowSeconds,
                truth.windowSeconds > 0, !truth.words.isEmpty,
                truth.words.allSatisfy({
                    truth.speakers.contains($0.speaker) && $0.start >= 0 && $0.end > $0.start
                        && $0.end <= truth.windowSeconds
                }), BenchScorer.referenceStream(truth).count == truth.words.count
            else { throw BenchCommand.BenchFailure("Choose the reference for this call and recording window.") }
            guard (call.remoteTiming?.lostSeconds ?? 0) == 0 else {
                throw BenchCommand.BenchFailure("Choose a case without dropouts. Lost samples shift the word times.")
            }
            try append(
                .mic, file: inputs.microphone, lead: 0, duration: truth.windowSeconds, limit: options.limitSeconds)
            try append(
                .remote, file: inputs.remote, lead: call.remoteTiming?.startSeconds ?? 0,
                duration: truth.windowSeconds, limit: options.limitSeconds)
            reference = LiveReference(
                truth: truth, localSpeaker: call.localSpeaker, seconds: seconds,
                remoteStart: call.remoteTiming?.startSeconds ?? 0)
        } else {
            let audio = MeetingLayout(root: directory).trackArchiveDirectory
            let timeline = try? MeetingStore(layout: MeetingLayout(root: directory)).readTimeline()
            for track in CaptureTrack.allCases {
                let file = audio.appendingPathComponent(track.segmentPrefix + ".m4a")
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                try append(track, file: file, lead: timeline?.leadIn(track: track) ?? 0, limit: options.limitSeconds)
            }
        }
        guard !tracks.isEmpty else { throw BenchCommand.BenchFailure("No audio in the requested replay window.") }
    }

    private mutating func append(
        _ track: CaptureTrack, file: URL, lead: Double, duration: Double? = nil, limit: Double?
    ) throws {
        guard lead >= 0, lead < Double(Int.max / 32_000) else {
            throw BenchCommand.BenchFailure("Invalid audio start time.")
        }
        let start = Int((lead * 16_000).rounded())
        var samples = try MonoAudioDecoder.loadMono16k(file)
        if let duration, abs(Double(start + samples.count) / 16_000 - duration) > 0.001 {
            throw BenchCommand.BenchFailure("Track length disagrees with the reference. Regenerate the case.")
        }
        if let limit, limit * 16_000 < Double(start + samples.count) {
            samples = Array(samples.prefix(max(0, Int(limit * 16_000) - start)))
        }
        if !samples.isEmpty { tracks.append(LiveReplayTrack(track: track, samples: samples, leadFrames: start)) }
    }
}

/// The live window shows a line for each phrase. It gives no word times, so
/// only the reference can tell us when the speech inside a line began and ended.
struct LiveReference {
    var truth: BenchTruth
    var localSpeaker: String
    var seconds: Double
    var remoteStart: Double = 0

    func track(for speaker: String) -> CaptureTrack { speaker == localSpeaker ? .mic : .remote }

    private func included(_ word: BenchTruth.Word, track: CaptureTrack) -> Bool {
        self.track(for: word.speaker) == track && word.end <= seconds
            && word.start >= (track == .mic ? 0 : remoteStart)
    }

    func bounds(_ update: LiveTextUpdate, track: CaptureTrack) -> (start: Double, end: Double)? {
        let words = truth.words.filter {
            included($0, track: track) && $0.end > update.start && $0.start < update.end
        }
        guard let first = words.map(\.start).min(), let last = words.map(\.end).max() else { return nil }
        return (first, last)
    }

    func score(_ lines: [LiveTranscriptLine], track: CaptureTrack) -> LiveTrackScore {
        let words = BenchScorer.referenceStream(truth).filter {
            included($0, track: track)
        }
        let speech = lines.filter { $0.kind == .speech(track) }
        let tokens = speech.map { BenchScorer.normalise($0.text) }
        let reference = words.flatMap { BenchScorer.normalise($0.text) }
        let errors = BenchScorer.editDistance(reference: reference, hypothesis: tokens.flatMap { $0 })
        var score = LiveTrackScore(
            words: reference.count, substitutions: errors.substitutions,
            insertions: errors.insertions, deletions: errors.deletions)

        // A single "yes" on screen can cover only one reply, even if the
        // same line spans several turns. Longer turns use up their words too.
        var unused = tokens
        for turn in truth.turns.sorted(by: { $0.start < $1.start }) where self.track(for: turn.speaker) == track {
            let spoken = words.filter {
                $0.speaker == turn.speaker && $0.start >= turn.start - 0.001 && $0.end <= turn.end + 0.001
            }
            var count = 0
            var matched = 0
            for word in spoken {
                for token in BenchScorer.normalise(word.text) {
                    count += 1
                    for index in speech.indices where speech[index].start < word.end && speech[index].end > word.start {
                        if let position = unused[index].firstIndex(of: token) {
                            unused[index].remove(at: position)
                            matched += 1
                            break
                        }
                    }
                }
            }
            if (1...2).contains(count), turn.end <= seconds, turn.start >= (track == .mic ? 0 : remoteStart),
                !spoken.contains(where: \.truncated)
            {
                score.shortTurns += 1
                if matched < count { score.missedShortTurns += 1 }
            }
        }
        for index in speech.indices {
            let line = speech[index]
            if !words.contains(where: { $0.start < line.end && $0.end > line.start }) {
                score.wordsOutsideSpeech += tokens[index].count
            }
        }
        return score
    }
}

struct LiveTrackScore {
    var words: Int
    var substitutions: Int
    var insertions: Int
    var deletions: Int
    var shortTurns = 0
    var missedShortTurns = 0
    var wordsOutsideSpeech = 0

    var report: String {
        let errors = Double(substitutions + insertions + deletions)
        let rate = words == 0 ? "unscored" : String(format: "%.1f%%", 100 * errors / Double(words))
        return
            "WER \(rate) on \(words) words, \(substitutions) substitutions, \(insertions) insertions, \(deletions) deletions"
            + "\n                 \(missedShortTurns)/\(shortTurns) short turns not fully matched, \(wordsOutsideSpeech) words in lines outside reference speech"
    }
}

/// A remote track sends 100 buffers per second. Ten minutes filled the
/// original 60,000-buffer engine queue even when its drop count read zero.
enum LiveReplayCheck {
    static let backlogSeconds = 600

    static func canExerciseBacklog(_ tracks: [LiveReplayTrack]) -> Bool {
        tracks.contains { $0.track == .remote && $0.samples.count > backlogSeconds * 16_000 }
    }

    /// Capture order can break a tie differently across tracks. The times,
    /// text and order on each individual track must still match exactly.
    static func mismatch(
        recorded: [LiveTranscriptLine], fast: [LiveTranscriptLine], remoteStart: Double
    ) -> String? {
        let cutoff = remoteStart + Double(backlogSeconds)
        guard
            recorded.contains(where: {
                $0.kind == .speech(.remote) && $0.end > cutoff && !$0.text.isEmpty
            })
        else {
            return "No remote speech after ten minutes. Choose a longer call with speech near the end."
        }
        for track in CaptureTrack.allCases {
            let normal = recorded.filter { $0.kind == .speech(track) }
            let replayed = fast.filter { $0.kind == .speech(track) }
            guard normal.count == replayed.count else {
                return
                    "\(track.rawValue) has \(normal.count) lines at recorded speed and \(replayed.count) at fast speed."
            }
            for (index, pair) in zip(normal, replayed).enumerated() {
                let (lhs, rhs) = pair
                if lhs.text != rhs.text { return "\(track.rawValue) line \(index + 1) has different text." }
                if lhs.start != rhs.start || lhs.end != rhs.end {
                    return "\(track.rawValue) line \(index + 1) has different timestamps."
                }
            }
        }
        return nil
    }
}
