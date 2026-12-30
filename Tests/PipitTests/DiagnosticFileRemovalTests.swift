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
@Suite("Diagnostic files are removed", .tags(.slow))
struct DiagnosticFileRemovalTests {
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
            diagnosticFiles: inMeeting ? .inMeeting : .separately(under: tracks(root))
        )
        if complete {
            try made.store.updateMetadata {
                $0.processing = ProcessingStatus(state: .complete, updatedAt: $0.startedAt)
            }
        }
        return Made(id: made.metadata.id, store: made.store, repository: made.repository)
    }

    private static func tracks(_ root: URL) -> URL { root.appendingPathComponent("Tracks", isDirectory: true) }

    private static func keeping(_ retention: DiagnosticFileRetention) -> AppSettings {
        var settings = AppSettings()
        settings.diagnosticFileRetention = retention
        return settings
    }

    /// Removes the files as if they were due.
    private static func removeNow(_ store: MeetingStore) throws -> DiagnosticFileRemover.Outcome {
        try DiagnosticFileRemover().remove(store: store, retention: .none)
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

    private static func holdsEverything(_ store: MeetingStore) throws -> Bool {
        let metadata = try store.readMetadata()
        let timeline = try store.readTimeline()
        return try RecordingCompleteness.holds(
            CaptureTrack.allCases.map {
                store.trackAudioLocation(track: $0, metadata: metadata, timeline: timeline)
            }, recording: store.layout.recordingAudio)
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
        #expect(found.metadata.diagnosticFilesRemovedAt != nil)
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
        #expect(AppSettings().diagnosticFileRetention == .sevenDays)
        let made = try Self.recorded(root: root, complete: false)
        await PipelineFixtures.makePipeline(repository: made.repository, backend: Self.backend())
            .process(meetingID: made.id)

        let found = try #require(made.repository.findMeeting(id: made.id))
        let layout = found.store.layout
        let visible = try Self.names(in: layout.root).filter { !$0.hasPrefix(".") }
        #expect(visible == ["recording.m4a", "summary.md", "transcript.md"])
        let separate = try #require(layout.separateDiagnosticFiles)
        #expect(separate.deletingLastPathComponent().lastPathComponent == "Tracks")
        #expect(
            try Self.names(in: separate).isSuperset(of: ["audio", "transcript.raw.json", "manifest.jsonl"]))
        #expect(found.metadata.audioArchive != nil, "they are compacted meanwhile")
        let size = made.repository.usage().bytes
        #expect(size >= MeetingRepository.allocatedBytes(of: separate), "and counted in the archive's size")

        let done = found.metadata.processing.updatedAt
        func due(_ days: Double, _ retention: DiagnosticFileRetention) -> Bool {
            DiagnosticFileRemover.hasWork(
                store: found.store, metadata: found.metadata, retention: retention,
                now: done.addingTimeInterval(days * 86_400))
        }
        #expect(!due(6.9, .sevenDays) && due(7, .sevenDays))
        #expect(!due(29.9, .thirtyDays) && due(30, .thirtyDays))
        #expect(!due(1000, .always) && due(0, .none))

        #expect(try Self.removeNow(found.store) == .removed)
        #expect(!Self.exists(separate) && !layout.hasDiagnosticFilesEntry)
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
        #expect(found.metadata.audioArchive != nil && found.metadata.diagnosticFilesRemovedAt == nil)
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
        #expect(done.metadata.diagnosticFilesRemovedAt != nil && done.metadata.audioArchive == nil)
        #expect(!Self.exists(done.store.layout.trackArchiveDirectory))
    }

    // MARK: checking the recording

    @Test("the later track is compared where the mixer put it")
    func followsTheLeadIn() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root, remoteStartOffset: 3)
        try Self.mix(made.store, tracks: [.mic, .remote])
        #expect(try Self.holdsEverything(made.store))
    }

    @Test("a recording that is long enough but lost one side is not complete, and is mixed again")
    func missingSideIsCaught() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // The call audio is loud and the microphone near silent, so a mix of
        // the microphone alone has the right length and almost nothing in it.
        let made = try PipelineFixtures.makeRecordedMeeting(
            root: root, seconds: 6, micAmplitude: 0.001, diagnosticFiles: .separately(under: Self.tracks(root))
        )
        try made.store.updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: $0.startedAt)
        }
        try Self.mix(made.store, tracks: [.mic])
        #expect(try !Self.holdsEverything(made.store))

        #expect(try Self.removeNow(made.store) == .removed)
        let level = try EnergyProfile.compute(
            stream: TrackAudioStream(
                segments: [
                    RecordedSegment(
                        track: .mic, index: 1, file: "recording.m4a",
                        format: AudioFormatDescriptor(sampleRate: 48_000, channelCount: 1), startFrame: 0,
                        firstFrameHostTime: nil, openedAt: Date(), openReason: "test"
                    )
                ], segmentsDirectory: made.store.layout.root,
                format: AudioFormatDescriptor(sampleRate: 16_000, channelCount: 1)))
        #expect(level.value(atSecond: 3) > 0.1, "the call audio is in the recording that is left")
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

    @Test("tracks stay when the recording cannot be made to hold them")
    func unreadableTrackKeepsEverything() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        let segment = try #require(
            try Self.names(in: made.store.layout.segments).first { $0.hasPrefix("system.") })
        try Data("damaged".utf8).write(to: made.store.layout.segments.appendingPathComponent(segment))

        #expect(try Self.removeNow(made.store) == .kept(.incompleteRecording))
        #expect(Self.exists(made.store.layout.segments) && Self.exists(made.store.layout.manifest))
        #expect(try made.store.readMetadata().diagnosticFilesRemovedAt == nil)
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
        #expect(halfway.diagnosticFilesRemovedAt != nil, "recorded before anything is deleted")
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
    private static func processedCall(root: URL, retention: DiagnosticFileRetention) async throws -> (
        made: Made, pipeline: ProcessingPipeline
    ) {
        let meeting = try PipelineFixtures.makeRecordedMeeting(
            root: root.appendingPathComponent("Meetings"), seconds: 30,
            diagnosticFiles: .separately(under: tracks(root)))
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
        arguments: [DiagnosticFileRetention.none, .sevenDays])
    func trims(retention: DiagnosticFileRetention) async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (made, pipeline) = try await Self.processedCall(root: root, retention: retention)
        let before = try #require(made.repository.findMeeting(id: made.id))
        #expect((before.metadata.diagnosticFilesRemovedAt != nil) == (retention == .none))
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
            #expect(found.metadata.audioArchive == nil && !layout.hasDiagnosticFilesEntry)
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

    @Test("tracks left by a meeting deleted in Finder go after thirty days, unless they may be the only copy")
    func unclaimedTracks() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archived = try Self.recorded(root: root)
        _ = try AudioCompactor().compact(store: archived.store)
        let unmixed = try Self.recorded(root: root)
        let present = try Self.recorded(root: root)
        _ = try AudioCompactor().compact(store: present.store)
        let gone = try #require(archived.store.layout.separateDiagnosticFiles)
        let only = try #require(unmixed.store.layout.separateDiagnosticFiles)
        let claimed = try #require(present.store.layout.separateDiagnosticFiles)
        try FileManager.default.removeItem(at: archived.store.layout.root)
        try FileManager.default.removeItem(at: unmixed.store.layout.root)

        func sweep(_ days: Double) -> Int {
            present.repository.removeUnclaimedDiagnosticFiles(
                under: Self.tracks(root), now: Date().addingTimeInterval(days * 86_400))
        }
        #expect(sweep(29) == 0)
        #expect(sweep(31) == 1)
        #expect(!Self.exists(gone) && Self.exists(only) && Self.exists(claimed))
    }

    @Test("a meeting whose tracks did not come with it is recorded as having none")
    func missingTracks() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try Self.recorded(root: root)
        try FileManager.default.removeItem(at: Self.tracks(root))
        #expect(try DiagnosticFileRemover().remove(store: made.store, retention: .always) == .removed)
        #expect(try made.store.readMetadata().diagnosticFilesRemovedAt != nil)
        #expect(!made.store.layout.hasDiagnosticFilesEntry)
    }

    @Test("a recording starts when the folder outside cannot be made, and its tracks still go in time")
    func fallsBackIntoTheMeeting() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: Self.tracks(root))
        let made = try Self.recorded(root: root)
        #expect(made.store.layout.separateDiagnosticFiles == nil)
        #expect(try !Self.names(in: made.store.layout.segments).isEmpty)
        #expect(try Self.removeNow(made.store) == .removed)
        #expect(!made.store.layout.hasDiagnosticFilesEntry)
    }

    // MARK: the setting

    @Test("an older settings file, or one that does not read, keeps them seven days")
    func settingDefault() throws {
        for text in [#"{"version":3}"#, #"{"version":3,"diagnosticFileRetention":"later"}"#] {
            #expect(
                try JSONDecoder().decode(AppSettings.self, from: Data(text.utf8)).diagnosticFileRetention
                    == .sevenDays)
        }
        let saved = try JSONEncoder().encode(Self.keeping(.thirtyDays))
        #expect(try JSONDecoder().decode(AppSettings.self, from: saved).diagnosticFileRetention == .thirtyDays)
    }

    @Test(
        "a new meeting goes in the folder the setting says when it is created",
        arguments: [DiagnosticFileRetention.none, .sevenDays, .always])
    @MainActor
    func settingReachesNewMeetings(retention: DiagnosticFileRetention) async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = RuntimeFixtures.makeRuntime(root: root)
        var settings = runtime.settings
        settings.diagnosticFileRetention = retention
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
        #expect(Self.exists(runtime.diagnosticFilesDirectory) == !isRaw)
    }
}
