import Foundation

/// Each active reference speaker contributes one frame, even during overlap.
/// A one-to-one mapping scores separation independently of the names Pipit
/// assigned. The names themselves never go through the mapping.
public struct VoiceBenchScore: Encodable, Sendable {
    public struct Separation: Encodable, Sendable {
        public var reference = 0
        public var covered = 0
        public var separated = 0
        public var extra = 0
    }

    public struct Names: Encodable, Sendable {
        public var correct = 0
        public var wrong = 0
        public var missed = 0
        public var unknown = 0
        public var unknownNamed = 0

        public init() {}

        public mutating func add(speaker: String, known: Bool, given: Set<String>) {
            if !known {
                unknown += 1
                if !given.isEmpty { unknownNamed += 1 }
            } else if given == [speaker] {
                correct += 1
            } else if given.isEmpty {
                missed += 1
            } else {
                wrong += 1
            }
        }
    }

    public struct WordCoverage: Encodable, Sendable {
        public var oneCorrect = 0
        public var oneWrong = 0
        public var ambiguous = 0
        public var missing = 0
    }

    public struct Speaker: Encodable, Sendable {
        public var reference = 0
        public var separated = 0
        public var solo = 0
        public var correctlyNamed = 0
        public var wronglyNamed = 0
        public var firstWrongSecond: Double?
    }

    public var bySpeaker: [String: Speaker] = [:]
    public var overlapWords = WordCoverage()
    public let frameSeconds = BenchScorer.frame
    public var all = Separation()
    public var overlap = Separation()
    public var soloNames = Names()
    public var falseNameFrames = 0
    public var referenceSpeakers: Int
    public var detectedSpeakers: Int

    public init(
        turns: [BenchTruth.Turn], words: [BenchTruth.Word] = [], detected: [BenchTruth.Turn], seconds: Double,
        enrolled: Set<String>, names: [String: String]
    ) {
        let reference = Self.frames(turns, seconds: seconds)
        let hypothesis = Self.frames(detected, seconds: seconds)
        let speakers = Set(turns.map(\.speaker)).sorted()
        let clusters = Set(detected.map(\.speaker)).sorted()
        referenceSpeakers = speakers.count
        detectedSpeakers = clusters.count

        var counts: [String: [String: Int]] = [:]
        for (active, heard) in zip(reference, hypothesis) {
            for speaker in active {
                for cluster in heard { counts[cluster, default: [:]][speaker, default: 0] += 1 }
            }
        }
        let mapping = BenchScorer.bestMapping(
            counts: counts, referenceSpeakers: speakers, hypothesisKeys: clusters
        ).injective

        for position in Self.overlappingWordIndices(words, turns: turns) {
            let word = words[position]
            let index = Int((word.start + word.end) / 2 / frameSeconds)
            let heard = hypothesis.indices.contains(index) ? hypothesis[index] : []
            if heard.count > 1 {
                overlapWords.ambiguous += 1
            } else if let cluster = heard.first {
                if mapping[cluster] == word.speaker {
                    overlapWords.oneCorrect += 1
                } else {
                    overlapWords.oneWrong += 1
                }
            } else {
                overlapWords.missing += 1
            }
        }

        for (index, (active, heard)) in zip(reference, hypothesis).enumerated() {
            let matched = Set(heard.compactMap { mapping[$0] }).intersection(active)
            let separated = matched.count
            for speaker in active {
                bySpeaker[speaker, default: Speaker()].reference += 1
                if matched.contains(speaker) { bySpeaker[speaker]?.separated += 1 }
            }
            all.add(active: active.count, heard: heard.count, separated: separated)
            if active.count > 1 {
                overlap.add(active: active.count, heard: heard.count, separated: separated)
            }

            // A wrong name in a group cannot be attributed to one particular
            // voice. Count all false names, and split errors on solo speech.
            let given = Set(heard.compactMap { names[$0] })
            falseNameFrames += given.subtracting(active).count
            guard active.count == 1, let speaker = active.first else { continue }
            bySpeaker[speaker]?.solo += 1
            if given == [speaker] {
                bySpeaker[speaker]?.correctlyNamed += 1
            } else if !given.isEmpty {
                bySpeaker[speaker]?.wronglyNamed += 1
                if bySpeaker[speaker]?.firstWrongSecond == nil {
                    bySpeaker[speaker]?.firstWrongSecond = Double(index) * frameSeconds
                }
            }
            soloNames.add(speaker: speaker, known: enrolled.contains(speaker), given: given)
        }
    }

    /// Keep the same words in the name and coverage scores, including
    /// words that overlap another speaker for only part of their duration.
    public static func overlappingWordIndices(_ words: [BenchTruth.Word], turns: [BenchTruth.Turn]) -> IndexSet {
        let ordered = turns.sorted { $0.start < $1.start }
        let starts = ordered.map(\.start)
        let longest = ordered.map { $0.end - $0.start }.max() ?? 0
        return IndexSet(
            words.indices.filter {
                BenchScorer.overlapped(word: words[$0], turns: ordered, starts: starts, longest: longest)
            })
    }

    private static func frames(_ turns: [BenchTruth.Turn], seconds: Double) -> [Set<String>] {
        let width = BenchScorer.frame
        var frames = [Set<String>](repeating: [], count: Int(seconds / width))
        for turn in turns {
            let start = max(0, Int(turn.start / width))
            let end = min(frames.count, Int(turn.end / width))
            guard start < end else { continue }
            for frame in start..<end { frames[frame].insert(turn.speaker) }
        }
        return frames
    }
}

extension VoiceBenchScore.Separation {
    fileprivate mutating func add(active: Int, heard: Int, separated: Int) {
        reference += active
        covered += min(active, heard)
        self.separated += separated
        extra += max(0, heard - active)
    }
}
