import Foundation
import PipitBench
import PipitCore
import PipitSpeakers
import Testing

@testable import PipitEval

@Suite("VoiceBenchmark")
struct VoiceBenchmarkTests {
    @Test("A replay cannot recognize a person from their own recording")
    func replayProfiles() async throws {
        let (store, root) = try SpeakerFixtures.makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let recurrent = try await store.createPerson(name: "Recurrent")
        let newcomer = try await store.createPerson(name: "Newcomer")
        // Automatic naming needs a second, distinct candidate for the margin.
        let unrelated = try await store.createPerson(name: "Unrelated")
        for (person, meeting, seed) in [
            (unrelated, "previous", 4),
            (recurrent, "previous", 1), (recurrent, "target", 2), (newcomer, "target", 3),
        ] {
            _ = try await store.enrol(
                VoiceEnrollmentCandidate(
                    identityID: person.id, vector: SpeakerFixtures.vector(seed: seed),
                    model: .fluidAudioOffline, speechSeconds: 90, qualityScore: 1,
                    source: .humanConfirmedCluster,
                    evidence: VoiceEvidenceFixture.evidence(
                        meeting: meeting, cluster: "c\(seed)", seconds: 90, source: .humanConfirmedCluster)
                )
            ).get()
        }

        let profiles = try await store.replayProfiles(model: .fluidAudioOffline, excluding: ["target"])
        #expect(profiles.count == 2)
        #expect(!profiles.contains { $0.identity.id == newcomer.id })
        let profile = try #require(profiles.first { $0.identity.id == recurrent.id })
        #expect(profile.recordingCount == 1)
        #expect(profile.sampleCount == 1)
        #expect(profile.speechSeconds == 90)
        #expect(VoiceVector.cosine(profile.centroid, SpeakerFixtures.vector(seed: 1)) > 0.999)

        let clusters = [1, 3].map {
            SpeakerClusterInput(
                clusterID: "c\($0)", track: .remote, speechSeconds: 90, centroid: SpeakerFixtures.vector(seed: $0))
        }
        let replay = SpeakerRecognitionService(store: store, replayMeetings: ["target"])
        let names = try await replay.liveNames(
            meetingID: "joined", clusters: clusters, settings: SpeakerRecognitionSettings())
        #expect(names == ["c1": "Recurrent"])

        let original = try await store.searchableProfiles(model: .fluidAudioOffline)
        #expect(original.count == 3)
        #expect(original.first { $0.identity.id == recurrent.id }?.sampleCount == 2)
    }

    @Test("Wrong names, missed names and named strangers are distinct even with perfect separation")
    func nameErrors() {
        let score = VoiceBenchScore(
            turns: [
                .init(speaker: "A", start: 0, end: 2),
                .init(speaker: "B", start: 2, end: 3),
                .init(speaker: "guest", start: 3, end: 4),
            ],
            detected: [
                .init(speaker: "1", start: 0, end: 2),
                .init(speaker: "2", start: 2, end: 3),
                .init(speaker: "3", start: 3, end: 4),
            ],
            seconds: 4, enrolled: ["A", "B"], names: ["1": "B", "3": "A"])
        #expect(score.all.separated == 400)
        #expect(score.soloNames.correct == 0)
        #expect(score.soloNames.wrong == 200)
        #expect(score.soloNames.missed == 100)
        #expect(score.soloNames.unknown == 100)
        #expect(score.soloNames.unknownNamed == 100)
        #expect(score.falseNameFrames == 300)
        #expect(score.bySpeaker["guest"]?.firstWrongSecond == 3)
    }

    @Test("A correct name alongside a false name counts as wrong on solo speech")
    func mixedNames() {
        let score = VoiceBenchScore(
            turns: [.init(speaker: "A", start: 0, end: 2)],
            detected: [
                .init(speaker: "1", start: 0, end: 2),
                .init(speaker: "2", start: 1, end: 2),
            ],
            seconds: 2, enrolled: ["A", "B"], names: ["1": "A", "2": "B"])
        #expect(score.soloNames.correct == 100)
        #expect(score.soloNames.wrong == 100)
        #expect(score.soloNames.missed == 0)
        #expect(score.bySpeaker["A"]?.correctlyNamed == 100)
        #expect(score.bySpeaker["A"]?.wronglyNamed == 100)
        #expect(score.bySpeaker["A"]?.firstWrongSecond == 1)
        #expect(score.falseNameFrames == 100)
    }

    @Test("A single label cannot cover two voices during overlap or hide missed speech")
    func overlap() {
        let score = VoiceBenchScore(
            turns: [
                .init(speaker: "A", start: 0, end: 2),
                .init(speaker: "B", start: 1, end: 4),
            ],
            detected: [
                .init(speaker: "1", start: 0, end: 3),
                .init(speaker: "1", start: 4, end: 5),
            ],
            seconds: 5, enrolled: ["A", "B"], names: ["1": "A"])
        #expect(score.referenceSpeakers == 2)
        #expect(score.detectedSpeakers == 1)
        #expect(score.all.reference == 500)
        #expect(score.all.covered == 300)
        #expect(score.all.separated == 200)
        #expect(score.all.extra == 100)
        #expect(score.overlap.reference == 200)
        #expect(score.overlap.covered == 100)
        #expect(score.overlap.separated == 100)
        #expect(score.soloNames.correct == 100)
        #expect(score.soloNames.wrong == 100)
        #expect(score.soloNames.missed == 100)
        #expect(score.falseNameFrames == 200)
    }

    @Test("Overlapping words can have one correct label, one wrong label, several labels or none")
    func overlapWords() {
        let words = ["A", "B", "A", "B"].enumerated().map { index, speaker in
            BenchTruth.Word(
                start: Double(index), end: Double(index + 1), text: "word", speaker: speaker, truncated: false)
        }
        let score = VoiceBenchScore(
            turns: [
                .init(speaker: "A", start: 0, end: 4),
                .init(speaker: "B", start: 0, end: 4),
            ],
            words: words,
            detected: [
                .init(speaker: "1", start: 0, end: 3),
                .init(speaker: "2", start: 2, end: 3),
            ],
            seconds: 4, enrolled: [], names: [:])
        #expect(score.overlapWords.oneCorrect == 1)
        #expect(score.overlapWords.oneWrong == 1)
        #expect(score.overlapWords.ambiguous == 1)
        #expect(score.overlapWords.missing == 1)
    }

    @Test("A public speaker ID goes through the live transcript's line label")
    func liveWordNames() {
        let names = VoiceBenchCommand.liveWordNames(
            words: [
                .init(start: 0, end: 1, text: "one", speaker: "A", truncated: false),
                .init(start: 2, end: 3, text: "two", speaker: "B", truncated: false),
            ],
            turns: [
                .init(speaker: "B", start: 2, end: 3),
                .init(speaker: "A", start: 0, end: 2.1),
            ],
            output: DiarizationOutput(
                intervals: [.init(start: 0, end: 3, clusterID: "1")], clusters: []),
            enrolled: ["A"], names: ["1": "A"])
        #expect(names.all.correct == 1)
        #expect(names.all.unknownNamed == 1)
        #expect(names.overlap.correct == 0)
        #expect(names.overlap.unknownNamed == 1)
        #expect(names.overlap.unknown == 1)
    }

    @Test("Count a known voice once even when several people talk over part of a word")
    func liveNamesDuringOverlap() {
        let names = VoiceBenchCommand.liveWordNames(
            words: [
                .init(start: 0, end: 1, text: "yes", speaker: "A", truncated: false),
                .init(start: 1, end: 2, text: "no", speaker: "A", truncated: false),
            ],
            turns: [
                .init(speaker: "A", start: 0, end: 2),
                .init(speaker: "B", start: 1, end: 1.1),
                .init(speaker: "C", start: 1, end: 1.2),
            ],
            output: DiarizationOutput(
                intervals: [
                    .init(start: 0, end: 1, clusterID: "1"),
                    .init(start: 1, end: 2, clusterID: "2"),
                ], clusters: []),
            enrolled: ["A", "B"], names: ["1": "A", "2": "B"])
        #expect(names.all.correct == 1)
        #expect(names.overlap.correct == 0)
        #expect(names.overlap.wrong == 1)
        #expect(names.overlap.missed == 0)
    }

    @Test("An extra cluster cannot force a worse pairing of the real speakers")
    func separationWhenOverSplit() {
        // The first cluster covers ten seconds of A and nine of B. Assigning
        // it to A leaves B with nothing, while the second cluster covers A.
        let score = VoiceBenchScore(
            turns: [
                .init(speaker: "A", start: 0, end: 19),
                .init(speaker: "B", start: 19, end: 28),
            ],
            detected: [
                .init(speaker: "1", start: 9, end: 28),
                .init(speaker: "2", start: 0, end: 9),
            ] + (3...8).map { .init(speaker: String($0), start: 28, end: 29) },
            seconds: 29, enrolled: [], names: [:])
        #expect(score.all.separated == 1800)
    }

    @Test("A shorter replay clips turns and excludes cut words without changing enrolment")
    func prefix() {
        var truth = BenchTruth(
            meeting: "probe", source: "file", windowStart: 45, windowSeconds: 90,
            speakers: ["A"], agentToSpeaker: [:],
            words: [.init(start: 19, end: 21, text: "word", speaker: "A", truncated: false)],
            turns: [.init(speaker: "A", start: 18, end: 22)])
        let part = VoiceBenchCommand.prefix(truth, seconds: 20)
        #expect(part.windowStart == 45 && part.windowSeconds == 20)
        #expect(part.turns.first?.end == 20)
        #expect(part.words.isEmpty)
        truth.windowStart = nil
        #expect(VoiceBenchCommand.prefix(truth, seconds: 20).windowStart == 0)
        truth.meeting = "EN2002a"
        #expect(VoiceBenchCommand.prefix(truth, seconds: 20) == truth)
    }

    @Test("The public voice benchmark has a fixed split and accepts no recording overrides")
    func separateMeetings() {
        #expect(Arguments(["voice-bench", "--live-only", "--seconds", "60"])?.limitSeconds == 60)
        #expect(Arguments(["voice-bench", "--seconds", "60"]) == nil)
        #expect(Arguments(["voice-bench", "--live-only", "--seconds", "inf"]) == nil)
        #expect(Set(VoiceBenchCommand.enrolments.keys).isDisjoint(with: VoiceBenchCommand.probes))
        #expect(Arguments(["voice-bench", "--out", "scores.json"]) != nil)
        #expect(Arguments(["voice-bench", "--truth", "other.json"]) == nil)
        #expect(Arguments(["voice-bench", "--case", "EN2002a"]) == nil)
        #expect(Arguments(["voice-bench", "--meeting", "another"]) == nil)
    }
}
