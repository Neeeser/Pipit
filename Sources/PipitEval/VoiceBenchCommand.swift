import Foundation
import PipitAudio
import PipitBench
import PipitCore
import PipitLocalAI
import PipitSpeakers

/// Enrol only from the first meeting of each group. Keeping the roster
/// fixed makes a missing enrolment a failed run instead of quietly counting
/// that person as a stranger in later meetings.
enum VoiceBenchCommand {
    static let enrolments = [
        "EN2002a": ["FEO070", "FEO072", "MEE071"],
        "IS1009a": ["FIE088", "FIO089"],
    ]
    static let probes = [
        "EN2002b", "EN2002d", "IS1009c",
        "MTG_32000", "MTG_32046", "MTG_32052", "MTG_32093", "MTG_32102",
    ]

    enum Pass: String, Encodable {
        case live
        case finished
    }

    struct Row: Encodable {
        let meeting: String
        let pass: Pass
        let diarizer: String
        let score: VoiceBenchScore
        let liveWordNames: VoiceBenchScore.Names?
    }

    struct Report: Encodable {
        let enrolments: [String: [String]]
        var rows: [Row] = []
    }

    static func run(_ options: BenchCommand.Options, manager: LocalModelManager, liveOnly: Bool) async throws {
        let cases = try recordings(options)
        let scratch = BenchCommand.keepDirectory(options)
            .appendingPathComponent("voices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        _ = try await manager.install(units: liveOnly ? [.diarizer] : [.diarizer, .nemotronDiarizer])
        let extractor = FluidAudioEmbeddingExtractor(models: manager)
        let support = options.applicationSupport.appendingPathComponent(scratch.lastPathComponent, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let store = try SpeakerStore(url: SpeakerStore.defaultURL(applicationSupport: support))
        let service = SpeakerRecognitionService(store: store)
        let enrolled = Set(enrolments.values.joined())
        var report = Report(enrolments: enrolments)
        for item in cases {
            let audio = try excerpt(item, scratch: scratch)
            let truth = item.truth
            if let people = enrolments[truth.meeting] {
                try await enrol(people, truth: truth, audio: audio, extractor: extractor, store: store)
                continue
            }
            let live = try await manager.diarizeLive(audio: audio)
            let names = try await service.liveNames(
                meetingID: truth.meeting, clusters: SpeakerClusterInput.remoteClusters(from: live),
                settings: SpeakerRecognitionSettings())
            report.rows.append(score(live, pass: .live, truth: truth, enrolled: enrolled, names: names))
            if liveOnly { continue }
            let finished = try await afterCall(audio: audio, manager: manager, extractor: extractor)
            let resolved = try await service.resolve(
                meetingID: truth.meeting, clusters: SpeakerClusterInput.remoteClusters(from: finished),
                settings: SpeakerRecognitionSettings(
                    rememberRecurringVoices: false, learnMyVoice: false, learnFromCorrections: false))
            var assigned: [String: String] = [:]
            for cluster in resolved { assigned[cluster.clusterID] = cluster.displayName }
            report.rows.append(score(finished, pass: .finished, truth: truth, enrolled: enrolled, names: assigned))
        }
        let destination = options.out ?? BenchCommand.keepDirectory(options).appendingPathComponent("voices.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: destination, options: .atomic)
        print("Voice scores saved to \(destination.path)")
    }

    static func recordings(_ options: BenchCommand.Options) throws -> [BenchCommand.Case] {
        let manifest = try BenchManifest.read(from: BenchLayout(root: options.benchmarks).manifest)
        var selected = options
        selected.meetings = enrolments.keys.sorted() + probes
        selected.truthFiles = []
        let cases = try BenchCommand.loadCases(selected, manifest: manifest)
        var seen: Set<String> = []
        for (meeting, item) in zip(selected.meetings, cases) {
            let truth = item.truth
            guard truth.meeting == meeting, !truth.turns.isEmpty, !truth.words.isEmpty,
                truth.windowSeconds > 0, Set(truth.turns.map(\.speaker)) == Set(truth.speakers),
                let digest = manifest.audio[meeting], seen.insert(digest).inserted,
                try BenchCommand.sha256(of: item.audio) == digest
            else {
                throw BenchCommand.BenchFailure(
                    "Check the reference and recording for \(meeting). Run scripts/fetch-bench-audio.sh deciding."
                )
            }
        }
        return cases
    }

    private static func excerpt(_ item: BenchCommand.Case, scratch: URL) throws -> URL {
        guard let start = item.truth.windowStart else { return item.audio }
        let file = scratch.appendingPathComponent("\(item.truth.meeting).wav")
        let seconds = try AudioExcerptCutter().cut(
            source: item.audio, startSeconds: start, seconds: item.truth.windowSeconds, to: file)
        guard seconds > item.truth.windowSeconds - 1 else {
            throw BenchCommand.BenchFailure("Incomplete audio for \(item.truth.meeting)")
        }
        return file
    }

    private static func enrol(
        _ people: [String], truth: BenchTruth, audio: URL,
        extractor: FluidAudioEmbeddingExtractor, store: SpeakerStore
    ) async throws {
        // Remove overlap before selecting people. An unenrolled speaker
        // talking over a known voice still disqualifies the shared audio.
        let solo = DiarizationInterval.soloSpeech(
            truth.turns.map { DiarizationInterval(start: $0.start, end: $0.end, clusterID: $0.speaker) }
        ).filter { people.contains($0.clusterID) }
        let vectors = try await extractor.embed(audio: audio, intervals: solo)
        for name in people {
            let person = try await store.createPerson(name: name)
            let spans = solo.filter { $0.clusterID == name }.map { AudioSpan(start: $0.start, end: $0.end) }
            let seconds = AudioSpan.totalDuration(spans)
            let evidence = VoiceEvidence(
                meetingID: truth.meeting, track: .remote, spans: spans,
                confirmation: .humanConfirmedCluster, clusterID: name)
            let vector = VoiceVector.centroid(vectors.filter { $0.clusterID == name }.map(\.vector))
            let candidate = VoiceEnrollmentCandidate(
                identityID: person.id, vector: vector, model: extractor.model, speechSeconds: seconds,
                qualityScore: 1, source: .humanConfirmedCluster, evidence: [evidence])
            _ = try await store.enrol(candidate).get()
            print("Enrolled \(name) from \(truth.meeting) with \(Int(seconds))s of solo speech")
        }
    }

    private static func afterCall(
        audio: URL, manager: LocalModelManager, extractor: FluidAudioEmbeddingExtractor
    ) async throws -> DiarizationOutput {
        var output = try await LocalDiarizationBackend(models: manager).diarize(audio: audio) { _ in }
        let existing = Set(output.chunkEmbeddings.map(\.clusterID))
        let missing = DiarizationInterval.soloSpeech(output.intervals).filter { !existing.contains($0.clusterID) }
        output.chunkEmbeddings += try await extractor.embed(audio: audio, intervals: missing)
        return output
    }

    /// Hold word times fixed to separate speaker mistakes from recognition
    /// errors. Give the live transcript one word per line, including overlap.
    static func liveWordNames(
        words: [BenchTruth.Word], output: DiarizationOutput, enrolled: Set<String>, names: [String: String]
    ) -> VoiceBenchScore.Names {
        let intervals = output.intervals.map {
            LiveSpeakerLabels.Interval(start: $0.start, end: $0.end, cluster: $0.clusterID)
        }
        let stable = LiveSpeakerLabels.stabilize(previous: [], intervals: intervals, used: [])
        var labels: [String: String] = [:]
        for (cluster, label) in stable.labels { labels[label] = names[cluster] }
        var transcript = LiveTranscript()
        transcript.label(turns: stable.turns, names: labels)
        var result = VoiceBenchScore.Names()
        for (index, word) in words.enumerated() {
            let line = LiveTranscriptLine(
                id: index, kind: .speech(.remote), start: word.start, end: word.end, text: word.text, isFinal: true)
            let name = transcript.speaker(of: line).flatMap { labels[$0] }
            result.add(speaker: word.speaker, known: enrolled.contains(word.speaker), given: name.map { [$0] } ?? [])
        }
        return result
    }

    private static func score(
        _ output: DiarizationOutput, pass: Pass, truth: BenchTruth,
        enrolled: Set<String>, names: [String: String]
    ) -> Row {
        let detected = output.intervals.map {
            BenchTruth.Turn(speaker: $0.clusterID, start: $0.start, end: $0.end)
        }
        let score = VoiceBenchScore(
            turns: truth.turns, words: truth.words, detected: detected, seconds: truth.windowSeconds,
            enrolled: enrolled, names: names)
        let byWord =
            pass == .live
            ? liveWordNames(words: truth.words, output: output, enrolled: enrolled, names: names) : nil
        let diarizer = output.configuration["diarizer"] ?? "unknown"
        func share(_ count: Int, _ total: Int) -> String {
            guard total > 0 else { return "n/a" }
            return String(format: "%.1f%%", Double(count) * 100 / Double(total))
        }
        func summary(_ names: VoiceBenchScore.Names) -> String {
            let known = names.correct + names.missed + names.wrong
            return "correct \(share(names.correct, known))  wrong \(share(names.wrong, known))"
                + "  missed \(share(names.missed, known))  strangers named \(share(names.unknownNamed, names.unknown))"
        }
        print(
            "\(truth.meeting) \(pass.rawValue) (\(diarizer))  speakers \(score.detectedSpeakers)/\(score.referenceSpeakers)"
                + "  separated \(share(score.all.separated, score.all.reference))"
                + "  overlap \(share(score.overlap.separated, score.overlap.reference))"
        )
        print("  Solo speech      \(summary(score.soloNames))")
        if let byWord { print("  Reference words  \(summary(byWord))") }
        return Row(meeting: truth.meeting, pass: pass, diarizer: diarizer, score: score, liveWordNames: byWord)
    }
}
