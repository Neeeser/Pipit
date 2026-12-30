import AVFoundation
import Foundation
import PipitAudio
import PipitSpeakers
import Testing

@testable import PipitCore
@testable import PipitServices
@testable import PipitUI

/// A meeting is a plain folder, and what it can be rebuilt from is kept outside
/// it for a while and then deleted.
@Suite("Raw files are removed", .tags(.slow))
struct RawFileRemovalTests {
    private struct Made {
        var id: String
        var store: MeetingStore
        var repository: MeetingRepository
    }

    private static func recorded(
        root: URL, inMeeting: Bool = false, seconds: Double = 6, remoteStartOffset: Double = 0,
        complete: Bool = true
    ) throws -> Made {
        let made = try PipelineFixtures.makeRecordedMeeting(
            root: root.appendingPathComponent("Meetings"), seconds: seconds, remoteStartOffset: remoteStartOffset,
            rawFiles: inMeeting ? .inMeeting : .separately(under: tracks(root))
        )
        if complete {
            try made.store.updateMetadata {
                $0.processing = ProcessingStatus(state: .complete, updatedAt: $0.startedAt)
            }
        }
        return Made(id: made.metadata.id, store: made.store, repository: made.repository)
    }

    private static func tracks(_ root: URL) -> URL { root.appendingPathComponent("Tracks", isDirectory: true) }

    private static func keeping(_ retention: RawFileRetention) -> AppSettings {
        var settings = AppSettings()
        settings.rawFileRetention = retention
        return settings
    }

    /// Removes the files as if they were due.
    private static func removeNow(_ store: MeetingStore) throws -> RawFileRemover.Outcome {
        try RawFileRemover().remove(store: store, retention: .none)
    }

    private static func backend() -> FakeAIBackend {
        let backend = FakeAIBackend()
        backend.transcriptionSegments = [RawTranscriptSegment(start: 0, end: 2, text: "Mine.", speaker: nil)]
        backend.diarizationSegments = [RawTranscriptSegment(start: 0, end: 2, text: "Theirs.", speaker: "A")]
        return backend
    }

    private static func names(in directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Writes a recording from the given tracks in place of the meeting's own.
    private static func mix(_ store: MeetingStore, tracks: Set<CaptureTrack>) throws {
        let metadata = try store.readMetadata()
        let timeline = try store.readTimeline()
        func location(_ track: CaptureTrack) -> TrackAudioLocation {
            tracks.contains(track)
                ? store.trackAudioLocation(track: track, metadata: metadata, timeline: timeline)
                : TrackAudioLocation(segments: [], directory: store.layout.segments)
        }
        try AudioMixer().mix(mic: location(.mic), remote: location(.remote), to: store.layout.recordingAudio)
    }

    /// The loudest the meeting's recording gets in the second after `second`.
    private static func level(_ store: MeetingStore, atSecond second: Double) throws -> Float {
        let levels = try #require(try RecordingCompleteness.levels(ofFile: store.layout.recordingAudio))
        return levels[Int(second * 10)..<Int(second * 10 + 10)].max() ?? 0
    }

    // MARK: the folder

    @Test("processing leaves the recording, the summary and the transcript, and nothing else in sight")
    func leavesAPlainFolder() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, complete: false)
        await PipelineFixtures.makePipeline(
            repository: made.repository, backend: Self.backend(), settings: Self.keeping(.none)
        )
        .process(meetingID: made.id)

        let found = try #require(made.repository.findMeeting(id: made.id))
        #expect(found.metadata.processing.state == .complete)
        #expect(found.metadata.rawFilesRemovedAt != nil)
        let layout = found.store.layout
        let visible = try Self.names(in: layout.root).filter { !$0.hasPrefix(".") }
        #expect(visible == ["recording.m4a", "summary.md", "transcript.md"])
        let kept = try Self.names(in: layout.raw)
        #expect(layout.raw.lastPathComponent == ".pipit")
        #expect(kept.isSuperset(of: ["metadata.json", "transcript.json", "speakers.map.json", "diarization.raw.json"]))
        #expect(
            kept.isDisjoint(with: [
                "tracks", "segments", "audio", "original", "api", "alignments", "transcript.raw.json",
                "manifest.jsonl",
            ]))
        #expect(try Self.names(in: Self.tracks(root)).isEmpty, "nothing is left in Application Support")
        // What the list and the player read.
        let row = try #require(made.repository.listMeetings().first)
        #expect(row.hasTranscript && row.durationSeconds > 5)
        #expect(try found.store.readCanonicalTranscript()?.utterances.isEmpty == false)
    }

    @Test("the files are kept outside the meeting for the days Settings says, then deleted")
    func keepsThemForAWhile() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(AppSettings().rawFileRetention == .sevenDays)
        let made = try Self.recorded(root: root, complete: false)
        await PipelineFixtures.makePipeline(repository: made.repository, backend: Self.backend())
            .process(meetingID: made.id)

        let found = try #require(made.repository.findMeeting(id: made.id))
        let layout = found.store.layout
        let visible = try Self.names(in: layout.root).filter { !$0.hasPrefix(".") }
        #expect(visible == ["recording.m4a", "summary.md", "transcript.md"])
        let separate = try #require(layout.separateRawFiles)
        #expect(separate.deletingLastPathComponent().lastPathComponent == "Tracks")
        #expect(
            try Self.names(in: separate).isSuperset(of: ["audio", "transcript.raw.json", "manifest.jsonl"]))
        #expect(found.metadata.audioArchive != nil, "they are compacted meanwhile")
        let size = made.repository.usage().bytes
        #expect(size >= MeetingRepository.allocatedBytes(of: separate), "and counted in the archive's size")

        let done = found.metadata.processing.updatedAt
        func due(_ days: Double, _ retention: RawFileRetention) -> Bool {
            RawFileRemover.hasWork(
                store: found.store, metadata: found.metadata, retention: retention,
                now: done.addingTimeInterval(days * 86_400))
        }
        #expect(!due(6.9, .sevenDays) && due(7, .sevenDays))
        #expect(!due(29.9, .thirtyDays) && due(30, .thirtyDays))
        #expect(!due(1000, .always) && due(0, .none))

        #expect(try Self.removeNow(found.store) == .removed)
        #expect(!Self.exists(separate) && !layout.rawFilesExist)
    }

    @Test("set to Always everything stays in a raw folder")
    func keepsEverythingWhenAlways() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, inMeeting: true, complete: false)
        let pipeline = PipelineFixtures.makePipeline(
            repository: made.repository, backend: Self.backend(), settings: Self.keeping(.none))
        await pipeline.process(meetingID: made.id)
        // Nor does a later choice to keep nothing reach a raw folder.
        await pipeline.compactPending()

        let found = try #require(made.repository.findMeeting(id: made.id))
        #expect(found.store.layout.raw.lastPathComponent == "raw")
        #expect(found.metadata.audioArchive != nil && found.metadata.rawFilesRemovedAt == nil)
        for url in [
            found.store.layout.trackArchiveFile(track: .mic), found.store.layout.trackArchiveFile(track: .remote),
            found.store.layout.rawTranscript, found.store.layout.manifest,
        ] {
            #expect(Self.exists(url), "\(url.lastPathComponent) stays")
        }
        #expect(try Self.removeNow(found.store) == .nothingToDo)
    }

    @Test("a meeting that failed at its summary keeps its files until Retry finishes it")
    func failedMeetingKeepsItsFiles() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, complete: false)
        let backend = Self.backend()
        backend.failEnrichment = .languageModel(provider: "Ollama", failure: .unexpectedResponse)
        let pipeline = PipelineFixtures.makePipeline(
            repository: made.repository, backend: backend, settings: Self.keeping(.none))
        await pipeline.process(meetingID: made.id)
        await pipeline.compactPending()
        let failed = try #require(made.repository.findMeeting(id: made.id))
        #expect(failed.metadata.processing.state == .failed)
        #expect(Self.exists(failed.store.layout.rawTranscript) && failed.metadata.audioArchive != nil)

        backend.failEnrichment = nil
        try await pipeline.retry(meetingID: made.id)
        let done = try #require(made.repository.findMeeting(id: made.id))
        #expect(done.metadata.rawFilesRemovedAt != nil && done.metadata.audioArchive == nil)
        #expect(!Self.exists(done.store.layout.trackArchiveDirectory))
    }

    // MARK: checking the recording

    @Test("a recording that holds everything is left exactly as it is", arguments: [0, 3])
    func wholeRecordingIsLeftAlone(remoteStartOffset: Double) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, remoteStartOffset: remoteStartOffset)
        try Self.mix(made.store, tracks: [.mic, .remote])
        let before = try Data(contentsOf: made.store.layout.recordingAudio)
        #expect(try Self.removeNow(made.store) == .removed)
        #expect(try Data(contentsOf: made.store.layout.recordingAudio) == before)
        #expect(try !Self.names(in: made.store.layout.raw).contains("recording.check.m4a"))
    }

    @Test(
        "a recording that is long enough but lost one side is replaced before the tracks go",
        arguments: ["loud call", "short replies", "quiet voice", "under the other side"])
    func missingSideIsCaught(shape: String) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let rate = MicrophoneCleaningFixtures.rate
        func tone(_ amplitude: Float, every other: Bool = false) -> [Float] {
            var samples = MicrophoneCleaningFixtures.tone(
                count: Int(20 * rate), frequency: 440, amplitude: amplitude)
            // One second on, one second off, as short replies are.
            if other { for index in samples.indices where Int(Double(index) / rate) % 2 == 1 { samples[index] = 0 } }
            return samples
        }
        let lost: [Float]
        switch shape {
        case "loud call": lost = tone(0.4)
        case "short replies": lost = tone(0.4, every: true)
        case "quiet voice": lost = tone(0.012)
        default: lost = tone(0.4)
        }
        // What is left of the call, and as long.
        let left = shape == "under the other side" ? tone(0.05) : [Float](repeating: 0, count: lost.count)
        let made = try MicrophoneCleaningFixtures.makeMeeting(
            root: root.appendingPathComponent("Meetings"), mic: lost, remote: left,
            rawFiles: .separately(under: Self.tracks(root)))
        try made.store.updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: $0.startedAt)
        }
        try Self.mix(made.store, tracks: [.remote])
        let before = try Self.level(made.store, atSecond: 4)

        #expect(try Self.removeNow(made.store) == .removed)
        let after = try Self.level(made.store, atSecond: 4)
        #expect(after > before * 2 && after > 0.005, "the lost side is in the recording that is left")
    }

    @Test("a recording cut short is mixed again before the tracks go")
    func shortRecordingIsMixedAgain() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let short = try Self.recorded(root: root.appendingPathComponent("short"), seconds: 2)
        try Self.mix(short.store, tracks: [.mic, .remote])
        let made = try Self.recorded(root: root.appendingPathComponent("whole"), seconds: 6)
        try FileManager.default.copyItem(
            at: short.store.layout.recordingAudio, to: made.store.layout.recordingAudio)

        #expect(try Self.removeNow(made.store) == .removed)
        #expect(abs(try AudioFileInspector().decode(url: made.store.layout.recordingAudio).seconds - 6) < 0.5)
    }

    @Test("a damaged track keeps everything, and a good recording is not touched", arguments: [false, true])
    func damagedTrackKeepsEverything(compacted: Bool) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        let layout = made.store.layout
        try Self.mix(made.store, tracks: [.mic, .remote])
        if compacted { _ = try AudioCompactor().compact(store: made.store) }
        let recording = try Data(contentsOf: layout.recordingAudio)
        let folder = compacted ? layout.trackArchiveDirectory : layout.segments
        let track = try #require(try Self.names(in: folder).first { $0.hasPrefix("system.") })
        try Data("damaged".utf8).write(to: folder.appendingPathComponent(track))

        #expect(try Self.removeNow(made.store) == .kept(.unreadableTrack))
        #expect(try Data(contentsOf: layout.recordingAudio) == recording)
        #expect(Self.exists(folder) && Self.exists(layout.manifest))
        #expect(try made.store.readMetadata().rawFilesRemovedAt == nil)
    }

    @Test("tracks stay when a segment is not in the manifest or a rate was mislabelled")
    func doubtfulAudioIsKept() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stray = try Self.recorded(root: root.appendingPathComponent("stray"))
        try Data("audio".utf8).write(to: stray.store.layout.segmentFile(track: .mic, index: 99))
        #expect(try Self.removeNow(stray.store) == .kept(.unaccountedAudio))

        let rate = try Self.recorded(root: root.appendingPathComponent("rate"))
        try PipelineFixtures.declareTrueRate(store: rate.store, track: .remote, rate: 16_000)
        #expect(try Self.removeNow(rate.store) == .kept(.wrongSampleRate))
        #expect(Self.exists(rate.store.layout.segments))
    }

    @Test("a removal that stopped part way is finished by the next launch")
    func interruptedRemovalResumes() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        let locked = made.store.layout.manifest
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        #expect(throws: (any Error).self) { try Self.removeNow(made.store) }
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        let halfway = try made.store.readMetadata()
        #expect(halfway.rawFilesRemovedAt != nil, "recorded before anything is deleted")
        #expect(!AudioCompactor.hasWork(store: made.store, metadata: halfway))

        await PipelineFixtures.makePipeline(repository: made.repository, backend: FakeAIBackend()).compactPending()
        #expect(!Self.exists(locked))
        #expect(Self.exists(made.store.layout.recordingAudio))
    }

    // MARK: afterwards

    @Test("naming a speaker still teaches their voice, and clearing the name takes it back")
    func namingStillWorks() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        let (speakers, speakersRoot) = try SpeakerFixtures.makeStore()
        defer { try? FileManager.default.removeItem(at: speakersRoot) }
        let key = "remote-001_speaker_00"
        try made.store.writeRawDiarization(
            RawDiarization(runs: [
                DiarizationRun(
                    id: "remote-001", track: .remote, backend: "test", producedAt: Date(), timelineOffset: 0,
                    clusters: [DiarizationCluster(id: "speaker_00", speechSeconds: 200)],
                    intervals: [DiarizationInterval(start: 0, end: 200, clusterID: "speaker_00")]
                )
            ]))
        try await speakers.recordOccurrence(
            meetingID: made.id, clusterID: key, track: .remote, speechSeconds: 200,
            embedding: SpeakerFixtures.vector(seed: 84), model: .fluidAudioOffline, resolution: nil,
            identityID: nil, source: .ai, humanVerified: false, wasExpectedParticipant: false
        )
        #expect(try Self.removeNow(made.store) == .removed)

        let pipeline = PipelineFixtures.makePipeline(
            repository: made.repository, backend: FakeAIBackend(), transcriber: StubLocalTranscriber(segments: []),
            diarizer: StubLocalDiarizer(intervals: [], chunkEmbeddings: []),
            speakers: SpeakerRecognitionService(store: speakers), settings: AppSettings(),
            scratchRoot: root.appendingPathComponent("scratch")
        )
        let person = try #require(await pipeline.applySpeakerName("Speaker Alpha", to: key, meetingID: made.id))
        #expect(try await speakers.profileStatus(of: person, model: .fluidAudioOffline).sampleCount == 1)
        _ = try await pipeline.applySpeakerName("", to: key, meetingID: made.id)
        #expect(try await speakers.profileStatus(of: person, model: .fluidAudioOffline).sampleCount == 0)
    }

    @Test("what needs the tracks is refused and leaves the meeting as it was")
    func refusesWhatNeedsTheTracks() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, complete: false)
        let pipeline = PipelineFixtures.makePipeline(
            repository: made.repository, backend: Self.backend(), settings: Self.keeping(.none))
        await pipeline.process(meetingID: made.id)
        let found = try #require(made.repository.findMeeting(id: made.id))
        let before = try Data(contentsOf: found.store.layout.canonicalTranscript)

        #expect(!found.metadata.canRedoMicrophone)
        await #expect(throws: MicrophoneRedoError.tracksNotKept) {
            try await pipeline.redoMicrophone(meetingID: made.id, backups: root.appendingPathComponent("backups"))
        }
        #expect(throws: (any Error).self) { try Reprocessing.reset(store: found.store) }
        try await pipeline.rebuildTranscript(meetingID: made.id)
        #expect(try Data(contentsOf: found.store.layout.canonicalTranscript) == before)
    }

    /// A processed 30 s call with words at 2 s, 12 s and 24 s.
    private static func processedCall(root: URL, retention: RawFileRetention) async throws -> (
        made: Made, pipeline: ProcessingPipeline
    ) {
        let meeting = try PipelineFixtures.makeRecordedMeeting(
            root: root.appendingPathComponent("Meetings"), seconds: 30,
            rawFiles: .separately(under: tracks(root)))
        func line(_ text: String, _ at: Double) -> RawTranscriptSegment {
            RawTranscriptSegment(
                start: at, end: at + 1.5, text: " \(text)", speaker: nil,
                words: [RawTranscriptWord(start: at, end: at + 1.5, text: " \(text)")])
        }
        let transcriber = StubLocalTranscriber(segments: [
            line("alphaword", 2), line("bravoword", 12), line("charlieword", 24),
        ])
        transcriber.reportedSeconds = 30
        transcriber.micSegments = [line("deltaword", 6)]
        var settings = keeping(retention)
        settings.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false, generateSummary: false,
            suggestSpeakers: false)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend(), transcriber: transcriber,
            diarizer: StubLocalDiarizer(
                intervals: [DiarizationInterval(start: 0, end: 30, clusterID: "S1")], chunkEmbeddings: []),
            speakers: nil, settings: settings, scratchRoot: root.appendingPathComponent("scratch"))
        await pipeline.process(meetingID: meeting.metadata.id)
        return (Made(id: meeting.metadata.id, store: meeting.store, repository: meeting.repository), pipeline)
    }

    @Test(
        "Trim cuts the recording, the transcript and any tracks to the same stretch",
        arguments: [RawFileRetention.none, .sevenDays])
    func trims(retention: RawFileRetention) async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (made, pipeline) = try await Self.processedCall(root: root, retention: retention)
        let before = try #require(made.repository.findMeeting(id: made.id))
        #expect((before.metadata.rawFilesRemovedAt != nil) == (retention == .none))
        let bravo = try #require(
            try before.store.readCanonicalTranscript()?.utterances.first { $0.text.contains("bravoword") })

        let range = try #require(TrimRange(start: 10, end: 20, duration: 30))
        #expect(await pipeline.trim(meetingID: made.id, to: range) == ProcessingPipeline.TrimOutcome())

        let found = try #require(made.repository.findMeeting(id: made.id))
        let layout = found.store.layout
        #expect(found.metadata.processing.state == .complete && found.metadata.trimmedAt != nil)
        #expect(abs(found.metadata.durationSeconds - 10) < 0.2)
        #expect(abs(try AudioFileInspector().decode(url: layout.recordingAudio).seconds - 10) < 0.2)
        let lines = try #require(try found.store.readCanonicalTranscript()).utterances
        let kept = try #require(lines.first { $0.text.contains("bravoword") })
        #expect(abs(kept.start - (bravo.start - 10)) < 0.05 && kept.speakerKey == bravo.speakerKey)
        #expect(try String(contentsOf: layout.transcriptMarkdown, encoding: .utf8).contains("bravoword"))
        // Everywhere this meeting has files, not only its own folder.
        #expect(TrimFixtures.textFiles(in: root, containing: ["alphaword", "charlieword", "deltaword"]).isEmpty)
        if retention == .none {
            #expect(found.metadata.audioArchive == nil && !layout.rawFilesExist)
            // It can be trimmed again.
            let again = try #require(TrimRange(start: 1, end: 9, duration: 10))
            #expect(await pipeline.trim(meetingID: made.id, to: again) == ProcessingPipeline.TrimOutcome())
        } else {
            for track in CaptureTrack.allCases {
                let seconds = try AudioFileInspector().decode(url: layout.trackArchiveFile(track: track)).seconds
                #expect(abs(seconds - 10) < 0.2, "\(track.rawValue) in Application Support is cut too")
            }
        }
    }

    @Test("a trim that cannot cut the only recording changes nothing")
    func failedTrimKeepsTheOnlyRecording() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        #expect(try Self.removeNow(made.store) == .removed)
        // Opens as nothing, as a damaged file would.
        let damaged = Data("damaged".utf8)
        try damaged.write(to: made.store.layout.recordingAudio)
        let metadata = try Data(contentsOf: made.store.layout.metadata)
        let range = try #require(TrimRange(start: 1, end: 4, duration: 6))

        #expect(throws: TrimError.self) {
            try MeetingTrimmer().trim(store: made.store, to: range, at: Date())
        }
        #expect(try Data(contentsOf: made.store.layout.recordingAudio) == damaged)
        #expect(try Data(contentsOf: made.store.layout.metadata) == metadata)
        #expect(!Self.exists(made.store.layout.trimJournal) && !Self.exists(made.store.layout.trimStaging))
    }

    // MARK: the folder outside the meeting

    @Test("moving a meeting to the Trash takes its tracks along")
    @MainActor
    func trashTakesTheTracks() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = RuntimeFixtures.makeRuntime(root: root)
        let made = try Self.recorded(root: root)
        #expect(await runtime.trashMeetings([made.id])[made.id] == .trashed)
        #expect(try Self.names(in: Self.tracks(root)).isEmpty)
        let name = made.store.layout.root.lastPathComponent
        let trashed = MeetingLayout(
            root: RuntimeFixtures.trashDirectory(under: root).appendingPathComponent(name))
        #expect(try !Self.names(in: trashed.segments).isEmpty, "so putting it back brings them back")
    }

    @Test("nothing done to a copy of a meeting reaches the original's tracks")
    func copiesHaveTracksOfTheirOwn() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, seconds: 30)
        try Self.mix(made.store, tracks: [.mic, .remote])
        _ = try AudioCompactor().compact(store: made.store)
        try made.store.writeRawTranscript(RawTranscript())
        func contents() throws -> [String: Data] {
            let folder = try #require(made.store.layout.separateRawFiles)
            var out: [String: Data] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
                out[path] = try? Data(contentsOf: folder.appendingPathComponent(path))
            }
            return out
        }
        let before = try contents()
        func copy(_ name: String) throws -> MeetingStore {
            let url = root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: made.store.layout.root, to: url)
            return MeetingStore(layout: MeetingLayout(root: url))
        }

        #expect(try Self.removeNow(copy("removed")) == .removed)
        #expect(try contents() == before)
        let trimmed = try copy("trimmed")
        let range = try #require(TrimRange(start: 10, end: 20, duration: 30))
        try MeetingTrimmer().trim(store: trimmed, to: range, at: Date())
        #expect(try contents() == before)
        #expect(
            abs(try AudioFileInspector().decode(url: trimmed.layout.trackArchiveFile(track: .mic)).seconds - 10) < 0.2)
        try Reprocessing.reset(store: copy("reset"))
        #expect(try contents() == before)
        try copy("trashed").layout.bringRawFilesInside()
        #expect(try contents() == before)

        // Renaming the original does not make it a copy.
        let renamed = root.appendingPathComponent("renamed")
        let target = made.store.layout.separateRawFiles
        try FileManager.default.moveItem(at: made.store.layout.root, to: renamed)
        try MeetingLayout(root: renamed).ownRawFiles()
        #expect(MeetingLayout(root: renamed).separateRawFiles == target)
    }

    @Test("a meeting moved to another drive keeps its tracks as its own", arguments: ["remove", "trim", "trash"])
    func movedMeetingOwnsItsTracks(then operation: String) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, seconds: 30)
        try Self.mix(made.store, tracks: [.mic, .remote])
        _ = try AudioCompactor().compact(store: made.store)
        // What a move between volumes is.
        let url = root.appendingPathComponent("moved")
        try FileManager.default.copyItem(at: made.store.layout.root, to: url)
        try FileManager.default.removeItem(at: made.store.layout.root)
        let moved = MeetingStore(layout: MeetingLayout(root: url))

        switch operation {
        case "remove":
            #expect(try Self.removeNow(moved) == .removed)
            #expect(try Self.names(in: Self.tracks(root)).isEmpty)
        case "trash":
            try moved.layout.bringRawFilesInside()
            #expect(try Self.names(in: Self.tracks(root)).isEmpty)
            #expect(Self.exists(moved.layout.trackArchiveFile(track: .mic)))
        default:
            // A check that stopped part way left the whole recording.
            try FileManager.default.copyItem(at: moved.layout.recordingAudio, to: moved.layout.recordingCheck)
            try FileManager.default.copyItem(at: moved.layout.trackArchiveDirectory, to: moved.layout.arrivingRawFiles)
            let range = try #require(TrimRange(start: 10, end: 20, duration: 30))
            try MeetingTrimmer().trim(store: moved, to: range, at: Date())
            #expect(try Self.names(in: Self.tracks(root)).count == 1, "no uncut set is left behind")
            let mic = try AudioFileInspector().decode(url: moved.layout.trackArchiveFile(track: .mic))
            #expect(abs(mic.seconds - 10) < 0.2)
            #expect(!Self.exists(moved.layout.recordingCheck))
            #expect(!Self.exists(moved.layout.arrivingRawFiles))
        }
    }

    @Test("a copy does not take over the tracks of an original that was renamed")
    func renamedOriginalIsStillThere() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        try Self.mix(made.store, tracks: [.mic, .remote])
        let renamed = root.appendingPathComponent("renamed")
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.moveItem(at: made.store.layout.root, to: renamed)
        try FileManager.default.copyItem(at: renamed, to: copy)
        #expect(try Self.removeNow(MeetingStore(layout: MeetingLayout(root: copy))) == .removed)
        #expect(try !Self.names(in: MeetingLayout(root: renamed).segments).isEmpty)
    }

    @Test("a folder is only taken for gone when the one drive it was on says so")
    func goneOnlyWhenCertain() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root.appendingPathComponent("Meeting"), appFolder: .hidden)
        try FileManager.default.createDirectory(at: layout.raw, withIntermediateDirectories: true)
        let owner = try layout.owner()
        let volume = try #require(try root.resourceValues(forKeys: [.volumeURLKey]).volume)
        #expect(!MeetingLayout.isGone(owner, volumes: [volume]), "it is there")
        try FileManager.default.removeItem(at: layout.root)
        #expect(MeetingLayout.isGone(owner, volumes: [volume]))
        #expect(!MeetingLayout.isGone(owner, volumes: []), "its drive is not connected")
        #expect(!MeetingLayout.isGone(owner, volumes: [volume, volume]), "a clone answers to the same identifier")
    }

    @Test("a meeting still to be processed waits for the Mac that has its tracks")
    func unprocessedMeetingWaitsForItsTracks() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, complete: false)
        let elsewhere = root.appendingPathComponent("Elsewhere")
        try FileManager.default.moveItem(at: Self.tracks(root), to: elsewhere)
        let pipeline = PipelineFixtures.makePipeline(repository: made.repository, backend: Self.backend())
        let before = try Data(contentsOf: made.store.layout.metadata)
        await pipeline.process(meetingID: made.id)
        await #expect(throws: (any Error).self) { try await pipeline.retry(meetingID: made.id) }
        #expect(try Data(contentsOf: made.store.layout.metadata) == before)

        try FileManager.default.moveItem(at: elsewhere, to: Self.tracks(root))
        await pipeline.process(meetingID: made.id)
        let found = try #require(made.repository.findMeeting(id: made.id))
        #expect(found.metadata.processing.state == .complete)
        #expect(try found.store.readCanonicalTranscript()?.utterances.isEmpty == false)
    }

    @Test("tracks that are on another Mac are neither used nor recorded as deleted")
    func tracksOnAnotherMac() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        try Self.mix(made.store, tracks: [.mic, .remote])
        _ = try AudioCompactor().compact(store: made.store)
        try FileManager.default.moveItem(at: Self.tracks(root), to: root.appendingPathComponent("Elsewhere"))
        let metadata = try Data(contentsOf: made.store.layout.metadata)

        #expect(try Self.removeNow(made.store) == .nothingToDo)
        let pipeline = PipelineFixtures.makePipeline(repository: made.repository, backend: Self.backend())
        await #expect(throws: MicrophoneRedoError.tracksNotKept) {
            try await pipeline.redoMicrophone(meetingID: made.id, backups: root.appendingPathComponent("backups"))
        }
        await pipeline.compactPending()
        #expect(try Data(contentsOf: made.store.layout.metadata) == metadata)
        #expect(made.store.layout.separateRawFiles != nil, "the link stays, so they are found when they are back")

        // A trim here has the Mac that has them delete them: they hold what was cut.
        let range = try #require(TrimRange(start: 1, end: 4, duration: 6))
        try MeetingTrimmer().trim(store: made.store, to: range, at: Date())
        #expect(try made.store.readMetadata().rawFilesRemovedAt != nil)
    }

    @Test("a trim after a deletion that stopped part way leaves no uncut track")
    func trimFinishesAnInterruptedDeletion() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        try Self.mix(made.store, tracks: [.mic, .remote])
        let separate = try #require(made.store.layout.separateRawFiles)
        let locked = made.store.layout.manifest
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        #expect(throws: (any Error).self) { try Self.removeNow(made.store) }
        let range = try #require(TrimRange(start: 1, end: 4, duration: 6))
        let recording = try Data(contentsOf: made.store.layout.recordingAudio)
        #expect(throws: TrimError.filesNotWritten) {
            try MeetingTrimmer().trim(store: made.store, to: range, at: Date())
        }
        #expect(try Data(contentsOf: made.store.layout.recordingAudio) == recording)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        try MeetingTrimmer().trim(store: made.store, to: range, at: Date())
        #expect(!Self.exists(separate))
        #expect(abs(try AudioFileInspector().decode(url: made.store.layout.recordingAudio).seconds - 3) < 0.2)
    }

    @Test("a recording starts when the folder outside cannot be made, and its tracks still go in time")
    func fallsBackIntoTheMeeting() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: Self.tracks(root))
        let made = try Self.recorded(root: root)
        #expect(made.store.layout.separateRawFiles == nil)
        #expect(try !Self.names(in: made.store.layout.segments).isEmpty)
        #expect(try Self.removeNow(made.store) == .removed)
        #expect(!made.store.layout.rawFilesExist)
    }

    // MARK: the setting

    @Test("an older settings file, or one that does not read, keeps them seven days")
    func settingDefault() throws {
        for text in [#"{"version":3}"#, #"{"version":3,"rawFileRetention":"later"}"#] {
            #expect(
                try JSONDecoder().decode(AppSettings.self, from: Data(text.utf8)).rawFileRetention
                    == .sevenDays)
        }
        let saved = try JSONEncoder().encode(Self.keeping(.thirtyDays))
        #expect(try JSONDecoder().decode(AppSettings.self, from: saved).rawFileRetention == .thirtyDays)
    }

    @Test(
        "a new meeting goes in the folder the setting says when it is created",
        arguments: [RawFileRetention.none, .sevenDays, .always])
    @MainActor
    func settingReachesNewMeetings(retention: RawFileRetention) async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = RuntimeFixtures.makeRuntime(root: root)
        var settings = runtime.settings
        settings.rawFileRetention = retention
        runtime.update(settings: settings)
        // Not audio, so the import stops after the folder is made and no
        // processing starts.
        let source = root.appendingPathComponent("call.m4a")
        try Data("not audio".utf8).write(to: source)
        await #expect(throws: (any Error).self) { try await runtime.importRecording(from: source) }

        let directory = try #require(
            MeetingRepository(root: root.appendingPathComponent("Meetings")).meetingDirectories().first)
        let isRaw = retention == .always
        #expect(try Self.names(in: directory).filter { $0 != ".DS_Store" } == [isRaw ? "raw" : ".pipit"])
        #expect(Self.exists(runtime.rawFilesDirectory) == !isRaw)
    }
}
