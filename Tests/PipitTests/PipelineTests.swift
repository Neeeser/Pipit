import AVFoundation
import Foundation
import PipitAudio
import PipitCore
import PipitIntegrations
import PipitLocalAI
import PipitServices
import Synchronization
import Testing

@Suite("ProcessingPipeline")
struct PipelineTests {
    /// A transcriber that runs one piece of work before it answers, so a test
    /// can make something happen while a stage is in flight.
    private final class InterferingTranscriber: TranscriptionBackend, @unchecked Sendable {
        var identifier = "stub-interfering"
        var isLocal = true
        var limits = BackendAudioLimits.none
        var timing = TranscriptTiming.text
        let interference = Mutex<(@Sendable () async -> Void)?>(nil)

        func transcribe(
            audio: URL, progress: @escaping @Sendable (Double) -> Void
        ) async throws -> TranscriptionOutput {
            if let work = interference.withLock({ $0 }) { await work() }
            progress(1)
            return TranscriptionOutput(segments: [], text: "we ship friday", durationSeconds: 6)
        }
    }

    @Test("a meeting trashed while it is transcribing does not come back")
    func aMeetingTrashedWhileItIsTranscribingDoesNotComeBack() async throws {
        // Every write goes through AtomicFile, which creates the
        // directories it needs. A job that carried on after the folder
        // left the archive put the meeting back as a row holding no
        // audio and no transcript, and nothing said where it came from.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let folder = meeting.store.layout.root

        var settings = AppSettings()
        settings.processing.transcription = .local
        settings.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false,
            generateSummary: false, suggestSpeakers: false
        )
        let resolved = settings
        let transcriber = InterferingTranscriber()
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository,
            backend: FakeAIBackend(),
            transcriber: transcriber,
            diarizer: StubLocalDiarizer(intervals: [], chunkEmbeddings: []),
            speakers: nil,
            settings: resolved,
            scratchRoot: root.appendingPathComponent("scratch")
        )
        let meetingID = meeting.metadata.id
        let trashed = root.appendingPathComponent("Trash", isDirectory: true)
        transcriber.interference.withLock {
            $0 = { [pipeline] in
                // What the window does: the folder moves, and the job
                // is told once it has.
                try? FileManager.default.moveItem(at: folder, to: trashed)
                await pipeline.forget(meetingID: meetingID, movedAt: Date())
            }
        }

        await pipeline.process(meetingID: meetingID)

        #expect(
            !FileManager.default.fileExists(atPath: folder.path),
            "the folder the user trashed has not come back"
        )
        #expect(
            FileManager.default.fileExists(atPath: trashed.path),
            "and what was moved is untouched"
        )
        #expect(
            meeting.repository.findMeeting(id: meetingID, includingMerged: true)?.metadata == nil,
            "and no row comes back for it"
        )
    }

    @Test("a meeting put back from the Trash while it processed is left alone")
    func aMeetingPutBackFromTheTrashWhileItProcessedIsLeftAlone() async throws {
        // The confirmation says the folder is recoverable. A job that
        // removed the restored folder at its next stage boundary would
        // take the meeting with it, permanently and without a word.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let folder = meeting.store.layout.root
        // A meeting folder is made when the recording starts, so it is
        // always older than the moment somebody trashes it, and Put
        // Back restores that date with the folder. What tells the
        // restored meeting apart from a folder a stage recreated.
        try FileManager.default.setAttributes(
            [.creationDate: Date().addingTimeInterval(-3_600)],
            ofItemAtPath: folder.path
        )

        var settings = AppSettings()
        settings.processing.transcription = .local
        settings.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false,
            generateSummary: false, suggestSpeakers: false
        )
        let resolved = settings
        let transcriber = InterferingTranscriber()
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository,
            backend: FakeAIBackend(),
            transcriber: transcriber,
            diarizer: StubLocalDiarizer(intervals: [], chunkEmbeddings: []),
            speakers: nil,
            settings: resolved,
            scratchRoot: root.appendingPathComponent("scratch")
        )
        let meetingID = meeting.metadata.id
        let trashed = root.appendingPathComponent("Trash", isDirectory: true)
        transcriber.interference.withLock {
            $0 = { [pipeline] in
                try? FileManager.default.moveItem(at: folder, to: trashed)
                await pipeline.forget(meetingID: meetingID, movedAt: Date())
                // Put Back, from the Finder, before the stage that was
                // running reaches its next boundary.
                try? FileManager.default.moveItem(at: trashed, to: folder)
            }
        }

        await pipeline.process(meetingID: meetingID)

        #expect(
            FileManager.default.fileExists(atPath: folder.path),
            "the meeting the user put back is still there"
        )
        let metadata = try #require(
            meeting.repository.findMeeting(id: meetingID)?.metadata
        )
        #expect(
            metadata.processing.state == .complete,
            "and the job it interrupted carried on to the end"
        )
    }

    @Test("a meeting trashed while it compacts does not come back")
    func aMeetingTrashedWhileItCompactsDoesNotComeBack() async throws {
        // Compaction runs for minutes after a meeting is complete, and
        // writes its archive files through AtomicFile like everything
        // else. The launch sweep was left out of the marks entirely, so
        // a meeting trashed while it transcoded came back holding audio
        // and no metadata.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        _ = try meeting.store.updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: Date())
        }
        let folder = meeting.store.layout.root
        let trashed = root.appendingPathComponent("Trash", isDirectory: true)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository,
            backend: FakeAIBackend(),
            transcriber: StubTextTranscriber(text: "unused"),
            diarizer: StubLocalDiarizer(intervals: [], chunkEmbeddings: []),
            speakers: nil,
            settings: AppSettings(),
            scratchRoot: root.appendingPathComponent("scratch")
        )
        let meetingID = meeting.metadata.id

        let compaction = Task { await pipeline.compactAudio(meetingID: meetingID) }
        // Once the job holds the folder, which is what the window asks
        // before it moves anything.
        var held = false
        for _ in 0..<400 where !held {
            held = await pipeline.forget(meetingID: meetingID, movedAt: Date())
            if !held { try? await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(held, "the compaction job took the folder")
        try? FileManager.default.moveItem(at: folder, to: trashed)
        await compaction.value

        #expect(
            !FileManager.default.fileExists(atPath: folder.path),
            "the folder the user trashed has not come back"
        )
    }

    @Test("a chunk that came back with words is accepted without reading its audio")
    func aChunkThatCameBackWithWordsIsAcceptedWithoutReadingItsAudio() async throws {
        // The level only separates silence from a lost transcript, so
        // decoding on the success path costs a full converter pass per
        // chunk and turns audio that has become unreadable into a
        // permanent failure for a transcript already in hand.
        final class Counter: @unchecked Sendable { var reads = 0 }
        let counter = Counter()
        let measure: (URL) throws -> AudioLevel = { _ in
            counter.reads += 1
            return AudioLevel(peakDBFS: 0, rmsDBFS: 0)
        }
        let withSegments = TranscriptionOutput(
            segments: [RawTranscriptSegment(start: 0, end: 1, text: "Hello.", speaker: nil)],
            text: ""
        )
        try ProcessingPipeline.requireTranscribedOrSilent(
            response: withSegments, audio: URL(fileURLWithPath: "/nonexistent.caf"),
            chunkID: "mic_0", purpose: .words, level: measure
        )
        let textOnly = TranscriptionOutput(segments: [], text: "Hello.")
        try ProcessingPipeline.requireTranscribedOrSilent(
            response: textOnly, audio: URL(fileURLWithPath: "/nonexistent.caf"),
            chunkID: "mic_1", purpose: .words, level: measure
        )
        #expect(counter.reads == 0, "a non-empty response never reads the audio")

        var failed = false
        do {
            try ProcessingPipeline.requireTranscribedOrSilent(
                response: TranscriptionOutput(segments: [], text: ""),
                audio: URL(fileURLWithPath: "/nonexistent.caf"),
                chunkID: "mic_2", purpose: .words, level: measure
            )
        } catch {
            failed = true
        }
        #expect(counter.reads == 1, "an empty response reads the audio")
        #expect(failed, "an empty response for audible audio fails")
    }

    @Test("an empty response for audio that was audible for seconds is the audio's own answer")
    func anEmptyResponseForBrieflyAudibleAudioIsAccepted() async throws {
        // A cleaned microphone of a user who said two words in an hour: loud
        // for a couple of moments and silent otherwise. Failing that for
        // good on its peak left the whole meeting failed on 11 September
        // 2026. A chunk a backend dropped holds minutes of speech.
        let brief = AudioLevel(peakDBFS: -20, rmsDBFS: -68, audibleSeconds: 5.5, seconds: 3479)
        try ProcessingPipeline.requireTranscribedOrSilent(
            response: TranscriptionOutput(segments: [], text: ""),
            audio: URL(fileURLWithPath: "/nonexistent.caf"),
            chunkID: "mic_full", purpose: .words, level: { _ in brief }
        )
        let dropped = AudioLevel(peakDBFS: -20, rmsDBFS: -39, audibleSeconds: 120, seconds: 168)
        var failed = false
        do {
            try ProcessingPipeline.requireTranscribedOrSilent(
                response: TranscriptionOutput(segments: [], text: ""),
                audio: URL(fileURLWithPath: "/nonexistent.caf"),
                chunkID: "mic_0", purpose: .words, level: { _ in dropped }
            )
        } catch {
            failed = true
        }
        #expect(failed, "minutes of audible audio with no words is a dropped chunk")
        #expect(
            EmptyTranscriptPolicy.decide(
                hasSegments: false, hasText: false,
                level: AudioLevel(peakDBFS: -20, rmsDBFS: -30, audibleSeconds: 4, seconds: 5)
            ) == .fail,
            "a short chunk audible from end to end is a dropped chunk"
        )
        #expect(
            EmptyTranscriptPolicy.decide(
                hasSegments: false, hasText: false, level: AudioLevel(peakDBFS: -20, rmsDBFS: -68)
            ) == .fail,
            "a level measured without audible seconds is read as audible throughout"
        )
    }

    @Test("an empty response whose audio cannot be read fails retryably")
    func anEmptyResponseWhoseAudioCannotBeReadFailsRetryably() async throws {
        // Nothing proves the audio was silent, so the chunk cannot be
        // accepted, and a non-retryable failure would strand the
        // meeting on a scratch file that a retry may well read.
        struct Unreadable: Error {}
        var caught: ProcessingError?
        do {
            try ProcessingPipeline.requireTranscribedOrSilent(
                response: TranscriptionOutput(segments: [], text: ""),
                audio: URL(fileURLWithPath: "/nonexistent.caf"),
                chunkID: "mic_0", purpose: .words, level: { _ in throw Unreadable() }
            )
        } catch let error as ProcessingError {
            caught = error
        }
        #expect(caught == .emptyTranscript(chunk: "mic_0"), "fails as an empty transcript")
        #expect(caught?.isRetryable == true, "the stage retries")
    }

    @Test("a chunk that loops one phrase fails retryably")
    func aChunkThatLoopsOnePhraseFailsRetryably() async throws {
        // A speech model given a window with little speech in it can
        // repeat one phrase for the length of the window. Five of
        // sixteen ES2003a chunks came back with the same fabricated
        // paragraph: 438 invented words against a 386-word reference,
        // 266 insertions, 153 repeated 8-grams and 193% DER, with the
        // meeting reporting success. How many chunks loop varies from
        // run to run; that any of them do is what this measures.
        // The paragraph, verbatim.
        let loop =
            "The world is a very important part of the world. And I think "
            + "that's what we need to do in terms of the world, and it's not just "
            + "about the world, but also about the world, and we need to be able to "
            + "make sure that there are people who are not going to be able to do "
            + "that. So, I think that's what we need to do in terms of the world."
        #expect(
            DegenerateTranscriptPolicy.repeatedShare(of: loop) > 0.25,
            "the loop scores \(DegenerateTranscriptPolicy.repeatedShare(of: loop))"
        )
        var caught: ProcessingError?
        do {
            _ = try ProcessingPipeline.dropIfLooping(
                response: TranscriptionOutput(segments: [], text: loop),
                chunkID: "remote_chunk_007", purpose: .words, isLastAttempt: false,
                scope: .chunk
            )
        } catch let error as ProcessingError {
            caught = error
        }
        #expect(
            caught == .degenerateTranscript(chunk: "remote_chunk_007"),
            "a looping chunk is a failed chunk"
        )
        #expect(caught?.isRetryable == true, "the stage retries")

        // A decoder that loops deterministically loops again, so the
        // last attempt records the window as nothing rather than
        // failing a meeting whose other fifteen chunks are speech.
        let dropped = try ProcessingPipeline.dropIfLooping(
            response: TranscriptionOutput(segments: [], text: loop),
            chunkID: "remote_chunk_007", purpose: .words, isLastAttempt: true, scope: .chunk
        )
        #expect(dropped, "the last attempt drops the chunk instead of failing")

        // A whole track is the meeting, so the same drop would leave an
        // empty transcript reported as success. It fails on every
        // attempt instead.
        var wholeTrack: ProcessingError?
        do {
            _ = try ProcessingPipeline.dropIfLooping(
                response: TranscriptionOutput(segments: [], text: loop),
                chunkID: "remote_full", purpose: .words, isLastAttempt: true,
                scope: .wholeTrack
            )
        } catch let error as ProcessingError {
            wholeTrack = error
        }
        #expect(
            wholeTrack == .degenerateTranscript(chunk: "remote_full"),
            "a whole track is never recorded as nothing"
        )

        // The eleven ES2003a chunks that hold speech score between
        // 0.00 and 0.03, so a chunk that says one thing twice is
        // still a chunk of speech and is kept.
        let spoken =
            ((0..<100).map { "word\($0)" }
            + (0..<8).map { "word\($0)" }).joined(separator: " ")
        #expect(
            DegenerateTranscriptPolicy.repeatedShare(of: spoken) < 0.2,
            "a repeated sentence scores \(DegenerateTranscriptPolicy.repeatedShare(of: spoken))"
        )
        let keptSpeech = try ProcessingPipeline.dropIfLooping(
            response: TranscriptionOutput(segments: [], text: spoken),
            chunkID: "remote_chunk_008", purpose: .words, isLastAttempt: true, scope: .chunk
        )
        #expect(!keptSpeech, "speech is kept")
        // And a chunk asked for speakers rather than words is not
        // measured on its text at all.
        let keptLabels = try ProcessingPipeline.dropIfLooping(
            response: TranscriptionOutput(segments: [], text: loop),
            chunkID: "remote_chunk_009", purpose: .speakers, isLastAttempt: false, scope: .chunk
        )
        #expect(!keptLabels, "a speakers chunk is not measured on its text")
    }

    @Test("speech with few words in it is not a loop")
    func speechWithFewWordsInItIsNotALoop() async throws {
        // The measure counts repeated phrase positions, and a speaker
        // with a handful of words saturates it: a window of nothing but
        // backchannel and a window of somebody counting both score 1.00
        // ungated, five times the limit, with the forty-word floor the
        // only thing in the way. Thirty-five seconds of listening noise
        // on a remote track clears forty words easily. So a chunk is
        // measured only where its vocabulary is wide enough that the
        // repetition cannot be explained by how few words it holds.
        let fabricated =
            "The world is a very important part of the world. And I think "
            + "that's what we need to do in terms of the world, and it's not just "
            + "about the world, but also about the world, and we need to be able to "
            + "make sure that there are people who are not going to be able to do "
            + "that. So, I think that's what we need to do in terms of the world."
        let dialogue =
            "Okay so the remote control needs to be cheap, right, but we "
            + "also said it should look modern. I think if we go with the rubber "
            + "buttons we can keep the cost down. Mm-hmm. And what about the "
            + "display, do we need one at all? Well, the marketing report said "
            + "younger users expect some kind of feedback, so maybe a small LED "
            + "instead. That could work. Let's put that down as an option and come "
            + "back to it after lunch when we have the costings."
        let backchannel = String(
            repeating: "yeah yeah right yeah okay yeah right okay ", count: 6
        )
        let counting = String(
            repeating: "one two three four five six seven eight nine ten ", count: 4
        )

        // 76 words, 36 of them distinct: a decoder inventing sentences.
        #expect(
            DegenerateTranscriptPolicy.repeatedShare(of: fabricated) > 0.25,
            "the fabricated paragraph scores \(DegenerateTranscriptPolicy.repeatedShare(of: fabricated))"
        )
        // 87 words, 71 distinct: ordinary conversation, like the eleven
        // ES2003a chunks that hold speech.
        #expect(
            DegenerateTranscriptPolicy.repeatedShare(of: dialogue) == 0,
            "ordinary dialogue is not a loop"
        )
        // 48 words, 3 distinct.
        #expect(
            DegenerateTranscriptPolicy.repeatedShare(of: backchannel) == 0,
            "a window of backchannel is somebody listening, not a decoder looping"
        )
        // 40 words, 10 distinct.
        #expect(
            DegenerateTranscriptPolicy.repeatedShare(of: counting) == 0,
            "counting to ten four times is speech"
        )
        #expect(DegenerateTranscriptPolicy.decide(text: backchannel) == .accept)
        #expect(DegenerateTranscriptPolicy.decide(text: counting) == .accept)
        #expect(DegenerateTranscriptPolicy.decide(text: dialogue) == .accept)
        #expect(DegenerateTranscriptPolicy.decide(text: fabricated) == .fail)
    }

    @Test("each track is placed at its own start on the meeting timeline")
    func eachTrackIsPlacedAtItsOwnStartOnTheMeetingTimeline() async throws {
        // The remote writer opens on the first packet from the meeting
        // application, which here is 12 s after the microphone started. A
        // chunk offset is a position inside one track, so without the
        // track's lead-in every remote utterance lands 12 s early.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6, remoteStartOffset: 12)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Mine.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Theirs.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let transcript = try meeting.store.readCanonicalTranscript()
        let mine = transcript?.utterances.first { $0.text == "Mine." }
        let theirs = transcript?.utterances.first { $0.text == "Theirs." }
        #expect(mine?.start == 0, "the earlier track starts the timeline")
        #expect(
            theirs?.start == 12,
            "the later track is offset by when it actually started"
        )
    }

    @Test("a recorded meeting runs through to complete")
    func aRecordedMeetingRunsThroughToComplete() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "I think we change retrieval.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Bryn here, agreed.", speaker: "A")
        ]
        backend.suggestions = [
            SpeakerSuggestion(
                label: "remote_chunk_001_speaker_00", name: "Bryn",
                confidence: 0.98, quote: "Bryn here, agreed.", atSeconds: 0
            )
        ]

        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let final = try meeting.store.readMetadata()
        #expect(final.processing.state == .complete)
        #expect(final.processing.lastFailure == nil)

        let transcript = try #require(try meeting.store.readCanonicalTranscript())
        #expect(transcript.utterances.count == 2)
        let speakers = try meeting.store.readSpeakerMap()
        #expect(speakers.resolvedName(for: SpeakerLabel.localUser, numbers: SpeakerNumbers()) == "Me")
        // The model's answer is a suggestion, so the speaker map is
        // left exactly as speaker resolution left it.
        #expect(speakers.entries["remote_chunk_001_speaker_00"] == nil)
        let suggestions = meeting.store.readSpeakerSuggestions()
            .visible(forUnnamed: ["remote_chunk_001_speaker_00"])
        #expect(suggestions.count == 1)
        #expect(suggestions.first?.name == "Bryn")
        #expect(suggestions.first?.quote == "Bryn here, agreed.")

        _ = try String(
            contentsOf: meeting.store.layout.transcriptMarkdown, encoding: .utf8
        )
        #expect(
            FileManager.default.fileExists(atPath: meeting.store.layout.summary.path),
            "summary.md should exist"
        )
        // The AI title is a candidate, and the provider title still wins.
        #expect(final.titles.ai == "Retrieval logic")
        #expect(final.displayTitle == "Weekly sync")

        // The microphone track was transcribed, the remote track diarized.
        #expect(backend.calls.filter { $0.kind == "transcribe" }.count == 1)
        #expect(backend.calls.filter { $0.kind == "diarize" }.count == 1)
    }

    @Test("the transcript file and the mixdown are written before the summary request returns")
    func theArchiveDoesNotWaitForTheSummary() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "I think we change retrieval.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Bryn here, agreed.", speaker: "A")
        ]
        let layout = meeting.store.layout
        let reloads = Mutex(0)
        let seen = Mutex<(markdown: Bool, mixdownFrames: Int64, summary: Bool, reloads: Int)?>(nil)
        backend.enrichInterference = {
            // The request is open: this is what a person sees while the
            // summary is still being written.
            let fileManager = FileManager.default
            let told = reloads.withLock { $0 }
            // Opened here, while the request is open, the way the player opens it.
            let frames = (try? AVAudioFile(forReading: layout.recordingAudio))?.length ?? 0
            seen.withLock {
                $0 = (
                    fileManager.fileExists(atPath: layout.transcriptMarkdown.path),
                    frames,
                    fileManager.fileExists(atPath: layout.summary.path),
                    told
                )
            }
        }

        let pipeline = ProcessingPipeline(
            repository: meeting.repository, backend: backend, clock: ManualClock(),
            settingsProvider: { AppSettings() },
            onAudioArchived: { _ in reloads.withLock { $0 += 1 } },
            wait: { _ in }
        )
        await pipeline.process(meetingID: meeting.metadata.id)

        let during = try #require(seen.withLock { $0 }, "the summary request was sent")
        #expect(during.markdown, "transcript.md is on disk while the summary is being written")
        // The window reloads a meeting on a stage change or this call, and the
        // stage does not change until the request returns.
        #expect(during.reloads > 0, "the window was told to read the meeting again before the request")
        #expect(during.mixdownFrames > 0, "the mixdown the player reads opens and holds audio during the request")
        #expect(!during.summary, "the summary itself is what the request is still producing")
        #expect(try meeting.store.readMetadata().processing.state == .complete)
    }

    /// A meeting with no title of its own but the timestamp, so a generated one
    /// is what it is called.
    private static func makeUntitledMeeting(
        root: URL
    ) throws -> (metadata: MeetingMetadata, store: MeetingStore, repository: MeetingRepository) {
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        _ = try meeting.store.updateMetadata { $0.titles.provider = nil }
        return meeting
    }

    private static func markdown(of id: String, in repository: MeetingRepository) throws -> String {
        let found = try #require(repository.findMeeting(id: id, includingMerged: true))
        return try String(contentsOf: found.store.layout.transcriptMarkdown, encoding: .utf8)
    }

    @Test("a generated title replaces the timestamp in the transcript written before it")
    func aGeneratedTitleReachesTheTranscript() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeUntitledMeeting(root: root)
        let (id, repository) = (meeting.metadata.id, meeting.repository)
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let before = Mutex("")
        backend.enrichInterference = {
            let text = (try? Self.markdown(of: id, in: repository)) ?? ""
            before.withLock { $0 = text }
        }

        await PipelineFixtures.makePipeline(repository: repository, backend: backend).process(meetingID: id)

        #expect(before.withLock { $0 }.contains("fallback"), "written before the title was known")
        let after = try Self.markdown(of: id, in: repository)
        #expect(after.contains("Retrieval logic"))
        #expect(!after.contains("fallback"))
    }

    @Test("a rename made while the summary is written is the title in the transcript")
    func aRenameDuringTheSummaryReachesTheTranscript() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeUntitledMeeting(root: root)
        let (id, repository) = (meeting.metadata.id, meeting.repository)
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        backend.enrichInterference = {
            _ = try? repository.findMeeting(id: id)?.store.updateMetadata { $0.titles.human = "Typed by hand" }
        }

        await PipelineFixtures.makePipeline(repository: repository, backend: backend).process(meetingID: id)

        #expect(try Self.markdown(of: id, in: repository).contains("Typed by hand"))
        #expect(repository.findMeeting(id: id)?.metadata.displayTitle == "Typed by hand")
    }

    @Test("a generated title reaches the combined transcript of a meeting in two recordings")
    func aGeneratedTitleReachesTheCombinedTranscript() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try Self.makeUntitledMeeting(root: root)
        let second = try PipelineFixtures.makeRecordedMeeting(root: root)
        _ = try first.store.updateMetadata { $0.absorbedMeetingIDs = [second.metadata.id] }
        _ = try second.store.updateMetadata { $0.mergedIntoMeetingID = first.metadata.id }
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let pipeline = PipelineFixtures.makePipeline(repository: first.repository, backend: backend)
        await pipeline.process(meetingID: second.metadata.id)

        await pipeline.process(meetingID: first.metadata.id)

        #expect(first.repository.logicalMeeting(id: first.metadata.id)?.isSplit == true)
        let combined = try Self.markdown(of: first.metadata.id, in: first.repository)
        #expect(combined.contains("Retrieval logic"))
        #expect(!combined.contains("fallback"))
    }

    @Test("a rename during processing is not overwritten by a stage")
    func aRenameDuringProcessingIsNotOverwrittenByAStage() async throws {
        // The pipeline reads metadata.json, changes its own fields and
        // writes the whole document back, while the user renames the
        // meeting from the meetings window. Without serialisation the slower
        // writer restores the copy it read and the rename disappears.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let store = meeting.store

        let renames = Task.detached {
            for index in 0..<200 {
                _ = try? store.updateMetadata { $0.titles.human = "Renamed \(index)" }
            }
        }
        let stages = Task.detached {
            for _ in 0..<200 {
                _ = try? store.updateMetadata { metadata in
                    metadata.processing.advance(to: .transcribing, at: Date())
                    metadata.durationSeconds += 1
                }
            }
        }
        await renames.value
        await stages.value

        let final = try store.readMetadata()
        #expect(
            final.titles.human == "Renamed 199",
            "the last rename survived every stage write"
        )
        #expect(final.processing.state == .transcribing)
        #expect(final.durationSeconds > 0)
    }

    @Test("a rate limit is retried on its own and the meeting completes")
    func aRateLimitIsRetriedOnItsOwnAndTheMeetingCompletes() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        let backend = FakeAIBackend()
        backend.failNextTranscription = .rateLimited(retryAfter: 30)
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Back again.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Welcome back.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let recovered = try meeting.store.readMetadata()
        #expect(recovered.processing.state == .complete, "the second attempt succeeded")
        #expect(
            recovered.processing.attemptCount(for: .transcribing) == 0,
            "the failed attempt is forgotten once the stage succeeds"
        )
    }

    @Test("a failure that keeps happening stops asking and keeps the audio")
    func aFailureThatKeepsHappeningStopsAskingAndKeepsTheAudio() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let segmentsBefore = try FileManager.default.contentsOfDirectory(
            atPath: meeting.store.layout.segments.path
        ).sorted()

        let backend = FakeAIBackend()
        backend.alwaysFailTranscription = .serverError(status: 503)
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let failed = try meeting.store.readMetadata()
        #expect(failed.processing.state == .failed)
        #expect(failed.processing.resumeStage == .transcribing)
        #expect(
            failed.processing.lastFailure?.isRetryable == true,
            "a server error is a cause that waiting can clear"
        )
        #expect(
            !failed.processing.isOutOfAttempts,
            "an outage clears by waiting, so the next launch tries again"
        )
        let message = try #require(failed.processing.lastFailure?.message)
        #expect(message.contains("next time it opens"), "and the message says so: \(message)")
        #expect(!message.contains("will retry"), "nothing is about to retry in this run")
        // The category a diagnostic report carries in place of the message.
        #expect(failed.processing.lastFailure?.code?.rawValue == "processing.server_error.503")
        #expect(
            failed.processing.attemptCount(for: .transcribing) == 0,
            "an outage is not counted, so it neither uses up the cap nor resets it"
        )
        let segmentsAfter = try FileManager.default.contentsOfDirectory(
            atPath: meeting.store.layout.segments.path
        ).sorted()
        #expect(segmentsAfter == segmentsBefore, "source audio must be untouched")

        // The Retry action still works once the outage is over.
        backend.alwaysFailTranscription = nil
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Back again.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Welcome back.", speaker: "A")
        ]
        try await pipeline.retry(meetingID: meeting.metadata.id)
        let afterRetry = try meeting.store.readMetadata()
        #expect(afterRetry.processing.state == .complete)
    }

    private static let attemptsPerStageForLaunchSweep = ProcessingStatus.maxAttemptsPerStage

    @Test("the launch sweep leaves a meeting that used every attempt alone")
    func theLaunchSweepLeavesAMeetingThatUsedEveryAttemptAlone() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(
            meeting.store, attempts: Self.attemptsPerStageForLaunchSweep, cause: .sameResultEachTime)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Back again.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Welcome back.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.resumeInterrupted()

        #expect(backend.calls.isEmpty, "a failed meeting out of attempts is not sent again at launch")
        let after = try meeting.store.readMetadata()
        #expect(after.processing.state == .failed)
        #expect(after.processing.attemptCount(for: .transcribing) == Self.attemptsPerStageForLaunchSweep)

        try await pipeline.retry(meetingID: meeting.metadata.id)
        #expect(
            try meeting.store.readMetadata().processing.state == .complete,
            "the Retry button still processes it"
        )
    }

    @Test("the launch sweep still resumes a meeting interrupted part-way")
    func theLaunchSweepStillResumesAMeetingInterruptedPartWay() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        _ = try meeting.store.updateMetadata {
            $0.processing.advance(to: .transcribing, at: Date(timeIntervalSince1970: 1_787_090_000))
            $0.processing.attempts[ProcessingState.transcribing.rawValue] = Self.attemptsPerStageForLaunchSweep
        }

        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Back again.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Welcome back.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.resumeInterrupted()

        #expect(try meeting.store.readMetadata().processing.state == .complete)
    }

    private static let sweepRecording = [
        RawTranscriptSegment(start: 0, end: 2, text: "Back again.", speaker: nil)
    ]
    private static let sweepDiarization = [
        RawTranscriptSegment(start: 0, end: 2, text: "Welcome back.", speaker: "A")
    ]

    private static func markFailed(
        _ store: MeetingStore, attempts: Int, cause: FailureCause
    ) throws {
        _ = try store.updateMetadata {
            $0.processing.advance(to: .transcribing, at: Date(timeIntervalSince1970: 1_787_090_000))
            $0.processing.attempts[ProcessingState.transcribing.rawValue] = attempts
            $0.processing.recordFailure(
                ProcessingFailure(
                    stage: .transcribing, message: "Transcription failed.", isRetryable: cause != .fixedInSettings,
                    occurredAt: Date(timeIntervalSince1970: 1_787_090_100), cause: cause
                ),
                at: Date(timeIntervalSince1970: 1_787_090_100)
            )
        }
    }

    @Test("the launch sweep still retries a failed meeting that has attempts left")
    func theLaunchSweepStillRetriesAFailedMeetingThatHasAttemptsLeft() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(
            meeting.store, attempts: Self.attemptsPerStageForLaunchSweep - 1, cause: .sameResultEachTime)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.resumeInterrupted()

        #expect(try meeting.store.readMetadata().processing.state == .complete)
    }

    @Test("the launch sweep keeps retrying a failure the person fixes in Settings")
    func theLaunchSweepKeepsRetryingAFailureThePersonFixesInSettings() async throws {
        // A missing key, a rejected key and a model that is not installed are
        // fixed in Settings, and nothing tells the sweep when. They fail
        // before anything is sent, so the next launch is the retry.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(
            meeting.store, attempts: Self.attemptsPerStageForLaunchSweep + 2, cause: .fixedInSettings)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.resumeInterrupted()

        #expect(try meeting.store.readMetadata().processing.state == .complete)
    }

    @Test("the launch sweep leaves a rejoined part that used every attempt alone")
    func theLaunchSweepLeavesARejoinedPartThatUsedEveryAttemptAlone() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try PipelineFixtures.makeRecordedMeeting(root: root)
        let second = try PipelineFixtures.makeRecordedMeeting(root: root)
        _ = try first.store.updateMetadata {
            $0.processing = ProcessingStatus(
                state: .complete, updatedAt: Date(timeIntervalSince1970: 1_787_090_000))
        }
        _ = try second.store.updateMetadata { $0.mergedIntoMeetingID = first.metadata.id }
        try Self.markFailed(
            second.store, attempts: Self.attemptsPerStageForLaunchSweep, cause: .sameResultEachTime)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let pipeline = PipelineFixtures.makePipeline(
            repository: MeetingRepository(root: root), backend: backend)
        await pipeline.resumeInterrupted()

        #expect(backend.calls.isEmpty, "a part out of attempts is not sent again at launch")

        try await pipeline.retry(meetingID: second.metadata.id)
        #expect(
            try second.store.readMetadata().processing.state == .complete,
            "Retry still processes the part"
        )
    }

    @Test("a quit during a sweep retry leaves the earlier failures counted and adds none")
    func aQuitDuringASweepRetryLeavesTheEarlierFailuresCountedAndAddsNone() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(
            meeting.store, attempts: Self.attemptsPerStageForLaunchSweep - 1, cause: .sameResultEachTime)

        final class Reading: @unchecked Sendable {
            let first = Mutex<(attempts: Int, state: ProcessingState)?>(nil)
        }
        let reading = Reading()
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        // The first progress report follows the write that starts the attempt,
        // which is what a quit right then would leave on disk.
        let pipeline = ProcessingPipeline(
            repository: meeting.repository, backend: backend, clock: ManualClock(),
            settingsProvider: { AppSettings() },
            onProgress: { [store = meeting.store] _ in
                reading.first.withLock { first in
                    guard first == nil, let processing = (try? store.readMetadata())?.processing else { return }
                    first = (processing.attemptCount(for: .transcribing), processing.state)
                }
            },
            wait: { _ in }
        )
        await pipeline.resumeInterrupted()

        let seen = try #require(reading.first.withLock { $0 })
        #expect(
            seen.attempts == Self.attemptsPerStageForLaunchSweep - 1,
            "the failures before the quit are kept and the attempt in flight is not added"
        )
        #expect(seen.state != .failed, "and a sweep that is interrupted resumes at the next launch")
    }

    @Test("a failure that is not retried in the run is capped after three launches")
    func aFailureThatIsNotRetriedInTheRunIsCappedAfterThreeLaunches() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        backend.alwaysFailTranscription = .malformedResponse(reason: "not JSON")
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)

        var callCounts: [Int] = []
        for launch in 1...Self.attemptsPerStageForLaunchSweep {
            await pipeline.resumeInterrupted()
            callCounts.append(backend.calls.count)
            let status = try meeting.store.readMetadata().processing
            #expect(status.attemptCount(for: .transcribing) == launch, "one attempt a launch")
            let message = try #require(status.lastFailure?.message)
            if launch < Self.attemptsPerStageForLaunchSweep {
                #expect(message.contains("next time it opens"), "launch \(launch): \(message)")
                #expect(!status.isOutOfAttempts)
            } else {
                #expect(message.contains("stopped retrying"), "launch \(launch): \(message)")
                #expect(status.isOutOfAttempts)
            }
        }
        await pipeline.resumeInterrupted()
        #expect(backend.calls.count == callCounts.last, "the fourth launch leaves it alone")
    }

    @Test("the launch sweep keeps retrying a failure that waiting clears, however often it failed")
    func theLaunchSweepKeepsRetryingAFailureThatWaitingClears() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(
            meeting.store, attempts: Self.attemptsPerStageForLaunchSweep * 3, cause: .clearsByWaiting)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.resumeInterrupted()

        #expect(
            try meeting.store.readMetadata().processing.state == .complete,
            "a meeting that was offline for three launches is not stranded"
        )
    }

    @Test("what a later attempt changes decides each failure's group")
    func whatALaterAttemptChangesDecidesEachFailuresGroup() {
        let sameResult: [ProcessingError] = [
            .emptyTranscript(chunk: "c"), .degenerateTranscript(chunk: "c"),
            .malformedResponse(reason: "not JSON"),
            .requestTooLarge(bytes: 2, limit: 1), .durationTooLong(seconds: 2, limit: 1),
            .languageModel(provider: "Ollama", failure: .unexpectedResponse),
            .languageModel(provider: "Ollama", failure: .rejected(status: 400)),
            .languageModel(provider: "Apple Intelligence", failure: .declined),
        ]
        let settings: [ProcessingError] = [
            .missingAPIKey, .authenticationFailed,
            .languageModel(provider: "Ollama", failure: .authenticationFailed),
            .languageModel(provider: "Ollama", failure: .modelNotFound),
        ]
        // Through the mapping the pipeline applies to whatever was thrown, not
        // with the cause written in by hand.
        let waiting: [ProcessingError] = [
            .transport(reason: "offline"), .rateLimited(retryAfter: nil), .serverError(status: 503),
            .languageModel(provider: "Ollama", failure: .unreachable),
            ProcessingPipeline.processingError(from: URLError(.notConnectedToInternet)),
            ProcessingPipeline.processingError(from: LocalModelError.installFailed("offline")),
            // On this Mac and free to run again, so not left for Retry.
            ProcessingPipeline.processingError(from: ProcessingPipelineTestsUnknownError()),
        ]
        let localSettings = ProcessingPipeline.processingError(from: LocalModelError.notInstalled)
        let localSame = ProcessingPipeline.processingError(from: LocalModelError.audioUnreadable("x"))
        #expect(localSettings.cause == .fixedInSettings)
        #expect(localSame.cause == .sameResultEachTime)
        for error in sameResult { #expect(error.cause == .sameResultEachTime, "\(error)") }
        for error in settings { #expect(error.cause == .fixedInSettings, "\(error)") }
        for error in waiting { #expect(error.cause == .clearsByWaiting, "\(error)") }
    }

    @Test("the failure outcome says what happens next, and the longest message fits the caption length")
    func theFailureOutcomeSaysWhatHappensNextAndFitsTheTwoLineCaption() {
        let every: [ProcessingError] = [
            .rateLimited(retryAfter: nil), .serverError(status: 503), .transport(reason: "offline"),
            .emptyTranscript(chunk: "c"), .degenerateTranscript(chunk: "c"),
            .malformedResponse(reason: "x"), .requestTooLarge(bytes: 2, limit: 1),
            .durationTooLong(seconds: 2, limit: 1), .audioUnreadable(path: "a.m4a"), .cancelled,
            .languageModel(provider: "an Ollama server", failure: .unreachable),
            .languageModel(provider: "an Ollama server", failure: .rejected(status: 400)),
            .languageModel(provider: "an Ollama server", failure: .unexpectedResponse),
            .languageModel(provider: "Apple Intelligence", failure: .declined),
            .localProcessingFailed(reason: "Processing this meeting on this Mac failed.", retryable: true),
            .localProcessingFailed(
                reason: ProcessingPipeline.timingModelDownloadFailure, retryable: true,
                cause: .clearsByWaiting),
            ProcessingPipeline.processingError(from: URLError(.notConnectedToInternet)),
            ProcessingPipeline.processingError(from: LocalModelError.installFailed("x")),
        ]
        var longest = 0
        for error in every {
            let message = { error.message(outcome: $0) }
            #expect(message(.retryingNow).contains("will retry"), "\(error)")
            #expect(message(.retryAtLaunch).contains("next time it opens"), "\(error)")
            #expect(message(.stopped).contains("stopped retrying"), "\(error)")
            #expect(!message(.stopped).contains("Try another model in Settings. You can"), "\(error)")
            #expect(!message(.stopped).contains("will retry"), "\(error)")
            #expect(!message(.stopped).contains("Try again"), "the button already says it: \(error)")
            longest = max(longest, message(.stopped).count, message(.retryAtLaunch).count)
        }
        #expect(longest <= 175, "the longest message is \(longest) characters")
        #expect(
            ProcessingError.missingAPIKey.message(outcome: .retryAtLaunch)
                == ProcessingError.missingAPIKey.userMessage,
            "a failure fixed in Settings already says what to do, and gets no outcome"
        )
    }

    @Test("a failure stored by an older build is reworded from its cause and count")
    func aFailureStoredByAnOlderBuildIsRewordedFromItsCauseAndCount() {
        func stored(code: String, message: String, attempts: Int) -> ProcessingStatus {
            var status = ProcessingStatus(state: .transcribing)
            status.attempts[ProcessingState.transcribing.rawValue] = attempts
            status.recordFailure(
                ProcessingFailure(
                    stage: .transcribing, message: message, isRetryable: true,
                    occurredAt: Date(timeIntervalSince1970: 1_787_090_100),
                    code: DiagnosticCode(checked: code)),
                at: Date(timeIntervalSince1970: 1_787_090_100))
            return status
        }
        let looping = stored(
            code: "processing.degenerate_transcript",
            message:
                "Transcription repeated itself for part of this meeting. Pipit will retry. Your recording is safe.",
            attempts: 38)
        let loopingText = looping.failureMessage ?? ""
        #expect(!loopingText.contains("will retry"), Comment(rawValue: loopingText))
        #expect(loopingText.contains("stopped retrying"), Comment(rawValue: loopingText))
        #expect(loopingText.hasSuffix("Your recording is safe."), Comment(rawValue: loopingText))

        let offline = stored(
            code: "processing.transport",
            message: "Pipit could not reach OpenAI. It will retry. Your recording is safe.",
            attempts: 3)
        let offlineText = offline.failureMessage ?? ""
        #expect(offlineText.contains("next time it opens"), Comment(rawValue: offlineText))
        #expect(!offlineText.contains("will retry"), Comment(rawValue: offlineText))
        #expect(!offline.isOutOfAttempts, "an outage is not capped")
    }

    @Test("a model download that lost its network is tried again at the next launch")
    func aModelDownloadThatLostItsNetworkIsTriedAgainAtTheNextLaunch() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let offline = Mutex(true)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend(),
            transcriber: StubLocalTranscriber(segments: Self.sweepRecording),
            diarizer: StubLocalDiarizer(
                intervals: [DiarizationInterval(start: 0, end: 5, clusterID: "S1")],
                chunkEmbeddings: []),
            speakers: nil,
            prepareLocalModels: { if offline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) } },
            settings: AppSettings(), scratchRoot: root.appendingPathComponent("scratch")
        )
        await pipeline.process(meetingID: meeting.metadata.id)

        let failed = try meeting.store.readMetadata().processing
        #expect(failed.state == .failed)
        #expect(failed.attemptCount(for: .transcribing) == 0, "being offline is not counted")
        #expect(failed.lastFailure?.effectiveCause == .clearsByWaiting)
        #expect(!failed.isOutOfAttempts, "being offline is not a fault that repeats")

        offline.withLock { $0 = false }
        await pipeline.resumeInterrupted()
        #expect(
            try meeting.store.readMetadata().processing.state == .complete,
            "the next launch tried it again and finished"
        )
    }

    @Test("a failed meeting stops reading as failed while the launch sweep runs it again")
    func aFailedMeetingStopsReadingAsFailedWhileTheLaunchSweepRunsItAgain() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(meeting.store, attempts: 1, cause: .clearsByWaiting)

        final class Reading: @unchecked Sendable {
            let first = Mutex<String??>(nil)
        }
        let reading = Reading()
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        // The first progress report of the run, which follows the write that
        // starts the attempt: what the pane would draw while it works.
        let pipeline = ProcessingPipeline(
            repository: meeting.repository, backend: backend, clock: ManualClock(),
            settingsProvider: { AppSettings() },
            onProgress: { [store = meeting.store] _ in
                reading.first.withLock { first in
                    if first == nil { first = .some((try? store.readMetadata())?.processing.lastFailure?.message) }
                }
            },
            wait: { _ in }
        )
        await pipeline.resumeInterrupted()

        let seen = reading.first.withLock { $0 }
        #expect(seen != nil, "the run reported progress")
        #expect(seen == .some(nil), "no stale failure on screen during the run: \(String(describing: seen))")
    }

    @Test("a failure code stored before causes were kept is sorted without trusting isRetryable")
    func aFailureCodeStoredBeforeCausesWereKeptIsSortedWithoutTrustingIsRetryable() {
        let repeats = [
            "processing.malformed_response", "processing.request_too_large",
            "processing.duration_too_long", "processing.audio_unreadable",
            "language_model.unexpected_response", "language_model.rejected.400",
        ]
        for code in repeats {
            let failure = ProcessingFailure(
                stage: .transcribing, message: "x", isRetryable: false,
                occurredAt: Date(timeIntervalSince1970: 1), code: DiagnosticCode(checked: code))
            #expect(failure.effectiveCause == .sameResultEachTime, Comment(rawValue: code))
        }
        for code in [
            "net.NSURLErrorDomain.-1009", "processing.local_failed", "storage.file_write_failed",
            "error.NSCocoaErrorDomain.640",
        ] {
            let failure = ProcessingFailure(
                stage: .transcribing, message: "x", isRetryable: true,
                occurredAt: Date(timeIntervalSince1970: 1), code: DiagnosticCode(checked: code))
            #expect(failure.effectiveCause == .clearsByWaiting, Comment(rawValue: code))
        }
        let key = ProcessingFailure(
            stage: .transcribing, message: "x", isRetryable: false,
            occurredAt: Date(timeIntervalSince1970: 1),
            code: DiagnosticCode(checked: "processing.missing_api_key"))
        #expect(key.effectiveCause == .fixedInSettings)
    }

    @Test("a cause this build does not know does not make the meeting unreadable")
    func aCauseThisBuildDoesNotKnowDoesNotMakeTheMeetingUnreadable() throws {
        let json = """
            {"stage":"transcribing","message":"x","isRetryable":true,
             "occurredAt":"2026-10-21T03:18:16Z","cause":"a_future_value"}
            """
        let decoded = try DiagnosticCoding.makeDecoder().decode(ProcessingFailure.self, from: Data(json.utf8))
        #expect(decoded.cause == nil)
        #expect(decoded.message == "x")
        let known = json.replacingOccurrences(of: "a_future_value", with: "waiting")
        #expect(
            try DiagnosticCoding.makeDecoder().decode(ProcessingFailure.self, from: Data(known.utf8)).cause
                == .clearsByWaiting)
    }

    @Test("offline launches do not use up the attempts of a transcript that loops")
    func offlineLaunchesDoNotUseUpTheAttemptsOfATranscriptThatLoops() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)

        backend.alwaysFailTranscription = .transport(reason: "offline")
        for _ in 1...Self.attemptsPerStageForLaunchSweep {
            await pipeline.resumeInterrupted()
        }
        backend.alwaysFailTranscription = .degenerateTranscript(chunk: "c")
        await pipeline.resumeInterrupted()

        let status = try meeting.store.readMetadata().processing
        #expect(
            status.attemptCount(for: .transcribing) == Self.attemptsPerStageForLaunchSweep,
            "three attempts at the looping transcript, not one after three offline launches"
        )
        #expect(status.lastFailure?.message.contains("stopped retrying") == true)
    }

    @Test("alternating outages and a repeating failure still reach the cap")
    func alternatingOutagesAndARepeatingFailureStillReachTheCap() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)

        // Offline at the start of a launch, then online and refused: a paid
        // request every other launch for as long as the cause kept changing.
        for launch in 1...6 {
            backend.alwaysFailTranscription =
                launch.isMultiple(of: 2)
                ? .malformedResponse(reason: "not JSON") : .transport(reason: "offline")
            await pipeline.resumeInterrupted()
        }
        let afterSix = backend.calls.count
        for _ in 1...2 {
            backend.alwaysFailTranscription = .malformedResponse(reason: "not JSON")
            await pipeline.resumeInterrupted()
        }

        let status = try meeting.store.readMetadata().processing
        #expect(status.attemptCount(for: .transcribing) == Self.attemptsPerStageForLaunchSweep)
        #expect(status.isOutOfAttempts)
        #expect(backend.calls.count == afterSix, "no request is sent once three repeats are counted")
    }

    /// Runs a meeting to the enriching stage and makes its folder read-only
    /// once the stage's cloud request is in flight (or as the stage starts, with
    /// enrichment off, where nothing is sent), so the writes after the paid
    /// response fail with an error the pipeline has no mapping for. Returns the failure the
    /// pipeline reported when it gave up.
    private func runWithReadOnlyFolderAtEnriching(
        enrichment: Bool
    ) async throws -> (failure: ProcessingFailure?, backend: FakeAIBackend) {
        let root = try TestPaths.makeTemporaryDirectory()
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        var settings = AppSettings()
        if !enrichment {
            settings.enrichment = EnrichmentSettings(
                generateTitle: false, generateDescription: false, generateNotes: false,
                generateSummary: false, suggestSpeakers: false)
        }
        let chosen = settings
        let repository = meeting.repository
        let meetingID = meeting.metadata.id
        let reported = Mutex<ProcessingFailure?>(nil)
        let folder = Mutex<URL?>(nil)
        // The archive is written before the request, so with enrichment on the
        // folder is locked while the request is open, which leaves the write of
        // its answer to fail.
        let lockFolder: @Sendable () -> Void = {
            guard folder.withLock({ $0 }) == nil, let found = repository.findMeeting(id: meetingID)
            else { return }
            folder.withLock { $0 = found.store.layout.root }
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o555], ofItemAtPath: found.store.layout.root.path)
        }
        if enrichment { backend.enrichInterference = lockFolder }
        let pipeline = ProcessingPipeline(
            repository: repository, backend: backend, clock: ManualClock(),
            settingsProvider: { chosen },
            onProgress: { progress in
                // The report that ends the previous stage already says
                // enriching. The folder is found again, since stages move it.
                guard !enrichment, progress.state == .enriching else { return }
                lockFolder()
            },
            onFailure: { _, failure in reported.withLock { $0 = failure } },
            wait: { _ in }
        )
        await pipeline.process(meetingID: meetingID)
        if let locked = folder.withLock({ $0 }) {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        return (reported.withLock { $0 }, backend)
    }

    @Test("a write that fails after a paid response does not send the request again")
    func aWriteThatFailsAfterAPaidResponseDoesNotSendTheRequestAgain() async throws {
        let (failure, backend) = try await runWithReadOnlyFolderAtEnriching(enrichment: true)
        #expect(failure?.stage == .enriching)
        // The first attempt pays for the request and cannot write its answer.
        // Every later attempt fails at the archive, which is written first, so
        // none of them sends the request again.
        #expect(backend.calls.filter { $0.kind == "enrich" }.count == 1, "the paid request was sent once")
    }

    @Test("a summary that cannot be saved after a paid response stops being asked for")
    func aSummaryThatCannotBeSavedAfterAPaidResponseIsCapped() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let repository = meeting.repository
        let meetingID = meeting.metadata.id
        let locked = Mutex<URL?>(nil)
        @Sendable func setLocked(_ lock: Bool) {
            guard let folder = repository.findMeeting(id: meetingID)?.store.layout.root ?? locked.withLock({ $0 })
            else { return }
            locked.withLock { $0 = lock ? folder : nil }
            try? FileManager.default.setAttributes(
                [.posixPermissions: lock ? 0o555 : 0o755], ofItemAtPath: folder.path)
        }
        // Locked while the request is open and opened again in the wait before
        // each retry, so every attempt writes the archive and only the answer
        // the request paid for cannot be saved.
        backend.enrichInterference = { setLocked(true) }
        let reported = Mutex<ProcessingFailure?>(nil)
        let pipeline = ProcessingPipeline(
            repository: repository, backend: backend, clock: ManualClock(),
            settingsProvider: { AppSettings() },
            onFailure: { _, failure in reported.withLock { $0 = failure } },
            wait: { _ in setLocked(false) }
        )
        await pipeline.process(meetingID: meetingID)
        setLocked(false)

        let failure = try #require(reported.withLock { $0 })
        #expect(failure.stage == .enriching)
        #expect(failure.cause == .sameResultEachTime, "a write that fails after paying is capped")
        let sent = backend.calls.filter { $0.kind == "enrich" }.count
        #expect(sent > 1 && sent <= ProcessingStatus.maxAttemptsPerStage, "asked again, but only up to the cap")
    }

    @Test("a completion that cannot be saved after a paid response stops being asked for")
    func aCompletionThatCannotBeSavedIsCapped() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        let backend = FakeAIBackend()
        backend.transcriptionSegments = Self.sweepRecording
        backend.diarizationSegments = Self.sweepDiarization
        let repository = meeting.repository
        let meetingID = meeting.metadata.id
        let locked = Mutex<URL?>(nil)
        let requests = Mutex(0)
        @Sendable func setLocked(_ lock: Bool) {
            guard let file = repository.findMeeting(id: meetingID)?.store.layout.metadata ?? locked.withLock({ $0 })
            else { return }
            locked.withLock { $0 = lock ? file : nil }
            try? FileManager.default.setAttributes([.immutable: lock], ofItemAtPath: file.path)
        }
        // Only metadata.json is locked, while the request is open: the summary
        // and the transcript are saved, and the stage's completion is not. The
        // provider title outranks the generated one, so nothing else is saved
        // between the request and the completion. Six requests is past any
        // cap, and stops locking so a run that never stops ends.
        backend.enrichInterference = {
            let count = requests.withLock {
                $0 += 1
                return $0
            }
            if count <= 6 { setLocked(true) }
        }
        let reported = Mutex<ProcessingFailure?>(nil)
        let pipeline = ProcessingPipeline(
            repository: repository, backend: backend, clock: ManualClock(),
            settingsProvider: { AppSettings() },
            onFailure: { _, failure in reported.withLock { $0 = failure } },
            wait: { _ in setLocked(false) }
        )
        await pipeline.process(meetingID: meetingID)
        setLocked(false)

        let sent = backend.calls.filter { $0.kind == "enrich" }.count
        #expect(
            sent <= ProcessingStatus.maxAttemptsPerStage,
            "the paid request is bought at most \(ProcessingStatus.maxAttemptsPerStage) times, not \(sent)")
        #expect(reported.withLock { $0 }?.cause == .sameResultEachTime)
    }

    @Test("the same write failing with nothing sent is tried again at launch")
    func theSameWriteFailingWithNothingSentIsTriedAgainAtLaunch() async throws {
        let (failure, backend) = try await runWithReadOnlyFolderAtEnriching(enrichment: false)
        #expect(backend.calls.filter { $0.kind == "enrich" }.isEmpty, "enrichment is off, so nothing was sent")
        #expect(failure?.stage == .enriching)
        #expect(failure?.cause == .clearsByWaiting)
    }

    @Test("a count left by an outage in an older build is forgotten before the first online attempt")
    func aCountLeftByAnOutageInAnOlderBuildIsForgotten() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        _ = try meeting.store.updateMetadata {
            $0.processing.advance(to: .transcribing, at: Date(timeIntervalSince1970: 1_787_090_000))
            $0.processing.attempts[ProcessingState.transcribing.rawValue] = 5
            // No cause: how an older build stored an offline failure.
            $0.processing.recordFailure(
                ProcessingFailure(
                    stage: .transcribing, message: "x", isRetryable: true,
                    occurredAt: Date(timeIntervalSince1970: 1_787_090_100),
                    code: DiagnosticCode(checked: "processing.transport")),
                at: Date(timeIntervalSince1970: 1_787_090_100))
        }
        let backend = FakeAIBackend()
        backend.alwaysFailTranscription = .degenerateTranscript(chunk: "c")
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.resumeInterrupted()

        #expect(
            try meeting.store.readMetadata().processing.attemptCount(for: .transcribing)
                == Self.attemptsPerStageForLaunchSweep,
            "three attempts at the looping transcript, not one on top of the old count"
        )
    }

    @Test("Try again anyway gives the stage its attempts again")
    func tryAgainAnywayGivesTheStageItsAttemptsAgain() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)
        try Self.markFailed(
            meeting.store, attempts: Self.attemptsPerStageForLaunchSweep, cause: .sameResultEachTime)

        let backend = FakeAIBackend()
        backend.alwaysFailTranscription = .degenerateTranscript(chunk: "c")
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        try await pipeline.retry(meetingID: meeting.metadata.id)

        let status = try meeting.store.readMetadata().processing
        #expect(
            status.attemptCount(for: .transcribing) == Self.attemptsPerStageForLaunchSweep,
            "three attempts of its own, then it caps again"
        )
        #expect(status.isOutOfAttempts)
    }

    @Test("a refused import keeps its own wording, whatever build stored it")
    func aRefusedImportKeepsItsOwnWording() {
        var status = ProcessingStatus(state: .finalizing)
        status.recordFailure(
            ProcessingFailure(
                stage: .finalizing,
                message: "The imported file could not be read to the end. Import it again. Your recording is safe.",
                isRetryable: false, occurredAt: Date(timeIntervalSince1970: 1),
                code: DiagnosticCode(checked: "processing.local_failed")),
            at: Date(timeIntervalSince1970: 1))
        #expect(status.failureMessage == status.lastFailure?.message)
    }

    @Test("an unrecognised error is free to repeat except where a paid request came first")
    func anUnrecognisedErrorIsFreeToRepeatExceptWhereAPaidRequestCameFirst() {
        let unknown = ProcessingPipelineTestsUnknownError()
        #expect(ProcessingPipeline.processingError(from: unknown).cause == .clearsByWaiting)
        #expect(
            ProcessingPipeline.processingError(from: unknown, afterPaidResponse: true).cause
                == .sameResultEachTime)
    }

    @Test("a refused request says what Pipit does before what the person can do")
    func aRefusedRequestSaysWhatPipitDoesBeforeWhatThePersonCanDo() {
        let refused = ProcessingError.languageModel(provider: "Ollama", failure: .rejected(status: 400))
        for outcome in [FailureOutcome.retryAtLaunch, .stopped] {
            let message = refused.message(outcome: outcome)
            let outcomeAt = message.range(of: outcome == .stopped ? "stopped retrying" : "next time it opens")
            let adviceAt = message.range(of: "Try another model in Settings.")
            #expect(
                outcomeAt != nil && adviceAt != nil && outcomeAt!.lowerBound < adviceAt!.lowerBound,
                Comment(rawValue: message))
        }
    }

    @Test("an authentication failure is not retried in a loop")
    func anAuthenticationFailureIsNotRetriedInALoop() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        let backend = FakeAIBackend()
        backend.failNextTranscription = .authenticationFailed
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let failed = try meeting.store.readMetadata()
        #expect(failed.processing.state == .failed)
        #expect(failed.processing.lastFailure?.isRetryable == false)
        #expect(
            failed.processing.lastFailure?.message.contains("recording is safe") == true,
            "the user is told the audio survived"
        )
    }

    @Test("work already done is not repeated on resume")
    func workAlreadyDoneIsNotRepeatedOnResume() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "First half.", speaker: nil)
        ]
        backend.failNextDiarization = .serverError(status: 503)
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Second half.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)
        let processed = try meeting.store.readMetadata()
        #expect(processed.processing.state == .complete)
        let transcribeCalls = backend.calls.filter { $0.kind == "transcribe" }.count
        #expect(
            transcribeCalls == 1,
            "diarization failed and was retried; transcription was already done"
        )
        try await pipeline.retry(meetingID: meeting.metadata.id)
        #expect(
            backend.calls.filter { $0.kind == "transcribe" }.count == transcribeCalls,
            "a completed chunk must not be sent again"
        )
    }

    @Test("an in-person recording diarizes its only track")
    func anInPersonRecordingDiarizesItsOnlyTrack() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, source: .inPerson)

        let backend = FakeAIBackend()
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Morning.", speaker: "A"),
            RawTranscriptSegment(start: 3, end: 5, text: "Morning to you.", speaker: "B"),
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let processed = try meeting.store.readMetadata()
        #expect(processed.processing.state == .complete)
        #expect(backend.calls.filter { $0.kind == "transcribe" }.count == 0)
        #expect(backend.calls.filter { $0.kind == "diarize" }.count == 1)

        let transcript = try #require(try meeting.store.readCanonicalTranscript())
        #expect(transcript.utterances[0].speakerKey == "mic_chunk_001_speaker_00")
        #expect(transcript.utterances[0].speakerKey != SpeakerLabel.localUser)
    }

    @Test("enrichment can be switched off entirely")
    func enrichmentCanBeSwitchedOffEntirely() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        var settings = AppSettings()
        settings.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false,
            generateSummary: false, suggestSpeakers: false
        )
        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Plain transcript only.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Understood.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: backend, settings: settings
        )
        await pipeline.process(meetingID: meeting.metadata.id)

        let processed = try meeting.store.readMetadata()
        #expect(processed.processing.state == .complete)
        #expect(backend.calls.filter { $0.kind == "enrich" }.count == 0)
        #expect(backend.calls.filter { $0.kind == "resolve" }.count == 0)
        let transcript = try #require(try meeting.store.readCanonicalTranscript())
        #expect(transcript.utterances.count == 2, "the transcript is still produced")
    }

    @Test("a speaker rename re-renders without touching the API")
    func aSpeakerRenameReRendersWithoutTouchingTheAPI() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Mine.", speaker: nil)
        ]
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Theirs.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)
        let callsAfterProcessing = backend.calls.count

        try await pipeline.applySpeakerName(
            "Owen", to: "remote_chunk_001_speaker_00", meetingID: meeting.metadata.id
        )
        let markdown = try String(
            contentsOf: meeting.store.layout.transcriptMarkdown, encoding: .utf8
        )
        #expect(markdown.contains("Owen"))
        #expect(backend.calls.count == callsAfterProcessing, "renaming must cost no API calls")

        let raw = try meeting.store.readRawTranscript()
        #expect(
            raw.chunks.first { $0.track == .remote }?.segments.first?.speaker == "A",
            "raw diarization stays as the API returned it"
        )
    }

    @Test("chunks of one track upload concurrently")
    func chunksOfOneTrackUploadConcurrently() async throws {
        // A 25-minute import took over ten minutes because its chunks
        // were sent one at a time. Each request here blocks until it has
        // seen a second request in flight, so a sequential pipeline
        // never reaches 2 and the assertion fails.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, source: .inPerson, seconds: 12)

        let backend = ConcurrencyProbeBackend()
        let pipeline = ProcessingPipeline(
            repository: meeting.repository,
            backend: backend,
            clock: ManualClock(),
            settingsProvider: { AppSettings() },
            wait: { _ in },
            chunking: ChunkPlanner.Configuration(
                targetChunkSeconds: 3, maxChunkSeconds: 4, minChunkSeconds: 1,
                searchWindowSeconds: 0.5, overlapSeconds: 0.5
            )
        )
        await pipeline.process(meetingID: meeting.metadata.id)

        #expect(backend.requestCount >= 3, "the recording split into several chunks")
        #expect(
            backend.peakInFlight >= 2,
            "chunk requests overlap instead of running one at a time"
        )
        let processed = try meeting.store.readMetadata()
        #expect(processed.processing.state == .complete)
    }

    @Test("an empty transcript for audible audio fails the meeting")
    func anEmptyTranscriptForAudibleAudioFailsTheMeeting() async throws {
        // A 168-second chunk of ordinary speech came back as
        // {"text":""} with HTTP 200, was billed, and was recorded as a
        // finished chunk: the meeting reported complete with 47% of its
        // words missing. An empty answer for audio that carries signal
        // is a failure, not a result.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = []
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Theirs.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let status = try meeting.store.readMetadata().processing
        #expect(status.state == .failed, "an empty transcript must not report success")
        let failure = try #require(status.lastFailure)
        #expect(failure.isRetryable, "an empty answer can clear on another request")
        #expect(
            status.isOutOfAttempts,
            "every attempt is used, so the launch sweep leaves it for the Retry button"
        )
        #expect(failure.message.contains("stopped retrying"), "and the message says so: \(failure.message)")
        #expect(!failure.message.contains("will retry"), "and no longer promises one")
        let raw = try meeting.store.readRawTranscript()
        #expect(
            raw.chunks(track: .mic, purpose: .words).count == 0,
            "no empty chunk is filed as done"
        )
    }

    @Test("an empty transcript for silent audio is accepted")
    func anEmptyTranscriptForSilentAudioIsAccepted() async throws {
        // A muted microphone transcribes to nothing legitimately, and
        // must not leave a meeting failing forever.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, amplitude: 0)

        let backend = FakeAIBackend()
        backend.transcriptionSegments = []
        backend.diarizationSegments = [
            RawTranscriptSegment(start: 0, end: 2, text: "Theirs.", speaker: "A")
        ]
        let pipeline = PipelineFixtures.makePipeline(repository: meeting.repository, backend: backend)
        await pipeline.process(meetingID: meeting.metadata.id)

        let processed = try meeting.store.readMetadata()
        #expect(processed.processing.state == .complete)
    }

    @Test("reasoning effort is requested only from models that accept it")
    func reasoningEffortIsRequestedOnlyFromModelsThatAcceptIt() async throws {
        #expect(AIModelSettings.acceptsReasoningEffort("gpt-5.6-luna"))
        #expect(AIModelSettings.acceptsReasoningEffort("gpt-5.1-mini"))
        #expect(AIModelSettings.acceptsReasoningEffort("o4-mini"))
        // GPT-4-generation models reject the field with a 400.
        #expect(!AIModelSettings.acceptsReasoningEffort("gpt-4.1"))
        #expect(!AIModelSettings.acceptsReasoningEffort("gpt-4o-transcribe-diarize"))
        #expect(!AIModelSettings.acceptsReasoningEffort("whisper-1"))
    }

    @Test("splitting a turn names the words after the boundary only")
    func splittingATurnNamesTheWordsAfterTheBoundaryOnly() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        // "so what do you think" | "i think we ship on friday": the
        // question and its answer, run together by the diarizer. A
        // split runs to the end of the turn, which is already a
        // boundary, so it records one cut and not two.
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 5, to: 11)
        )

        let map = try meeting.store.readSpeakerMap()
        #expect(map.lineCuts.count == 1, "one boundary, recorded once")
        #expect(
            abs((map.lineCuts.first?.atSeconds ?? 0) - 5) <= 0.001,
            "expected \(5) ± \(0.001), got \(map.lineCuts.first?.atSeconds ?? 0)"
        )

        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        #expect(lines.count == 2, "the line reads as two")
        #expect(lines[0].text == "so what do you think")
        #expect(lines[1].text == "i think we ship on friday")
        #expect(map.resolvedName(for: lines[1], numbers: SpeakerNumbers()) == "Dara")
        #expect(
            map.resolvedName(for: lines[0], numbers: SpeakerNumbers()) == "Nadia",
            "the words before the boundary stay with the cluster"
        )
        let markdown = try String(
            contentsOf: meeting.store.layout.transcriptMarkdown, encoding: .utf8
        )
        #expect(markdown.contains("Dara"), "and the markdown says so too")
        #expect(markdown.contains("Nadia"), "on the half that kept its name")
    }

    @Test("pulling a phrase out leaves the words either side alone")
    func pullingAPhraseOutLeavesTheWordsEitherSideAlone() async throws {
        // What an interjection needs: the diarizer missed someone
        // chiming in, and correcting the whole turn would move the
        // speaker's own words with it.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 5, to: 7)
        )

        let map = try meeting.store.readSpeakerMap()
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        #expect(lines.count == 3, "two boundaries, three pieces")
        #expect(lines.map { map.resolvedName(for: $0, numbers: SpeakerNumbers()) } == ["Nadia", "Dara", "Nadia"])
        #expect(lines[1].text == "i think", "only the phrase moved")
    }

    @Test("a name set before the split stays on the piece nobody touched")
    func aNameSetBeforeTheSplitStaysOnThePieceNobodyTouched() async throws {
        // Both pieces sit inside the correction's span, so a correction
        // on one of them would take the wide override off the other and
        // the first half would silently revert to the cluster.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        let first = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances[0]
        _ = try await pipeline.applyUtteranceSpeaker(
            "Sam", utteranceIDs: [first.id], meetingID: meeting.id
        )
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 5, to: 11)
        )

        let map = try meeting.store.readSpeakerMap()
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        #expect(lines.map { map.resolvedName(for: $0, numbers: SpeakerNumbers()) } == ["Sam", "Dara"])
    }

    @Test("splitting a line keeps a narrow correction narrow")
    func splittingALineKeepsANarrowCorrectionNarrow() async throws {
        // A name set on a short interjection displays across the turn
        // it was merged into and confirms none of it. Stretching that
        // correction to the piece it lands in would confirm the whole
        // piece, and the words before the interjection are somebody
        // else's voice going into that person's profile.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        // Confirmed on "what do" alone, two seconds of an 11 s line.
        var speakers = try meeting.store.readSpeakerMap()
        speakers.utteranceOverrides.append(
            UtteranceOverride(
                track: .remote, anchorSeconds: 2, startSeconds: 1, endSeconds: 3,
                assignment: SpeakerAssignment(displayName: "Sam", origin: .human),
                createdAt: Date(), chunkID: "c1"
            ))
        try meeting.store.writeSpeakerMap(speakers)

        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 5, to: 11)
        )

        let map = try meeting.store.readSpeakerMap()
        let sam = try #require(
            map.utteranceOverrides.first { $0.assignment.displayName == "Sam" }
        )
        #expect(
            abs((sam.startSeconds ?? 0) - 1) <= 0.001,
            "expected \(1) ± \(0.001), got \(sam.startSeconds ?? 0) — the correction still starts where the person put it"
        )
        #expect(
            abs((sam.endSeconds ?? 0) - 3) <= 0.001,
            "expected \(3) ± \(0.001), got \(sam.endSeconds ?? 0) — and still ends there, rather than growing to the piece"
        )
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        #expect(lines.count == 2)
        #expect(map.resolvedName(for: lines[0], numbers: SpeakerNumbers()) == "Sam", "it still names its line")
        #expect(
            !map.confirms(lines[0]),
            "and still confirms none of it, so the other four seconds of that piece cannot reach Sam's voice profile"
        )
    }

    @Test("a split reaches the line the reader clicked, not an overlapping twin")
    func aSplitReachesTheLineTheReaderClickedNotAnOverlappingTwin() async throws {
        // Chunks overlap by eight seconds and a near-duplicate is only
        // dropped above a similarity bar, so two lines on one track
        // routinely hold the same second. Placed by time alone the
        // boundary went into whichever sorted first, and the other
        // speaker's words were handed to the person being named.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root, withOverlappingTwin: true)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        // The reader clicked the second chunk's line, which sorts after
        // the first line and sits entirely inside its span.
        let all = try #require(try meeting.store.readCanonicalTranscript()).utterances
        let clicked = try #require(all.first { $0.chunkID == "c2" })
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: [
                SpeakerRangePart(
                    utteranceID: clicked.id, startSeconds: 6, endSeconds: 10
                )
            ]
        )

        let map = try meeting.store.readSpeakerMap()
        #expect(
            map.lineCuts.first?.chunkID == "c2", "the boundary went in the line clicked"
        )
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        let untouched = try #require(lines.first { $0.chunkID == "c1" })
        #expect(
            abs((untouched.end - untouched.start) - 11) <= 0.001,
            "expected \(11) ± \(0.001), got \(untouched.end - untouched.start) — the other chunk's line was not divided"
        )
        #expect(
            map.resolvedName(for: untouched, numbers: SpeakerNumbers()) == "Nadia",
            "and did not change hands"
        )
        #expect(map.utteranceOverrides.count == 1, "one piece changed hands")
        #expect(
            lines.filter { $0.chunkID == "c2" }.map(\.text)
                == ["the other", "chunk heard this too"]
        )
    }

    @Test("pulling out the first words of a turn names them")
    func pullingOutTheFirstWordsOfATurnNamesThem() async throws {
        // A line starts before its first word and ends after its last,
        // and the outermost piece keeps those edges. Compared against
        // the span rather than the words, the first phrase of a turn
        // matched no piece: the boundary was written, the name was not,
        // and the paragraph split in two with one name on both halves.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root, padded: true)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        // "so", the first word, which starts a second after the line
        // does and lasts less than that second.
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 1, to: 1.7)
        )

        let map = try meeting.store.readSpeakerMap()
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        #expect(lines.count == 2)
        #expect(lines[0].text == "so")
        #expect(map.resolvedName(for: lines[0], numbers: SpeakerNumbers()) == "Dara")
        #expect(map.resolvedName(for: lines[1], numbers: SpeakerNumbers()) == "Nadia", "the rest is untouched")
    }

    @Test("pulling out the last words of a turn names them")
    func pullingOutTheLastWordsOfATurnNamesThem() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root, padded: true)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        // "friday", the last word, which ends a second before the line
        // does and lasts less than that second.
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 11, to: 11.7)
        )

        let map = try meeting.store.readSpeakerMap()
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        #expect(lines.count == 2)
        #expect(lines[1].text == "friday")
        #expect(map.resolvedName(for: lines[1], numbers: SpeakerNumbers()) == "Dara")
        #expect(map.resolvedName(for: lines[0], numbers: SpeakerNumbers()) == "Nadia")
    }

    @Test("a split names the rest of the turn as it is printed")
    func aSplitNamesTheRestOfTheTurnAsItIsPrinted() async throws {
        // The turn shows the first chunk's line and then the second
        // chunk's, which began earlier. Everything after the boundary
        // on screen belongs to the person named, including the line
        // whose clock says it started before the boundary.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root, withOverlappingTwin: true)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )

        let all = try #require(try meeting.store.readCanonicalTranscript()).utterances
        let clicked = try #require(all.first { $0.chunkID == "c1" })
        let printedAfter = try #require(all.first { $0.chunkID == "c2" })
        #expect(
            printedAfter.start < 6, "the later line really does begin before the boundary"
        )
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: [
                SpeakerRangePart(
                    utteranceID: clicked.id, startSeconds: 6, endSeconds: clicked.end
                ),
                SpeakerRangePart(
                    utteranceID: printedAfter.id,
                    startSeconds: printedAfter.start, endSeconds: printedAfter.end
                ),
            ]
        )

        let map = try meeting.store.readSpeakerMap()
        let lines = try #require(
            try meeting.store.readCanonicalTranscript()
        ).utterances
        let head = try #require(lines.first { $0.chunkID == "c1" && $0.start < 6 })
        let tail = try #require(lines.first { $0.chunkID == "c1" && $0.start >= 6 })
        let after = try #require(lines.first { $0.chunkID == "c2" })
        #expect(map.resolvedName(for: head, numbers: SpeakerNumbers()) == "Nadia", "before the boundary")
        #expect(map.resolvedName(for: tail, numbers: SpeakerNumbers()) == "Dara", "after it")
        #expect(
            map.resolvedName(for: after, numbers: SpeakerNumbers()) == "Dara",
            "and the line printed after it, whose clock says otherwise"
        )
    }

    @Test("a boundary is kept when the transcript is assembled again")
    func aBoundaryIsKeptWhenTheTranscriptIsAssembledAgain() async throws {
        // A cut is a claim about the audio, so it outlives re-assembly
        // and re-analysis the way a line correction does.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try Self.makeTranscribedMeeting(root: root)
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend()
        )
        _ = try await pipeline.applySpeakerRange(
            "Dara", meetingID: meeting.id, track: .remote,
            parts: try Self.windows(of: meeting.store, from: 5, to: 11)
        )
        // Whatever else re-assembly does, the boundary and the name it
        // carries are still there to apply.
        let map = try meeting.store.readSpeakerMap()
        #expect(map.lineCuts.count == 1)
        #expect(map.utteranceOverrides.count == 1)
        #expect(map.utteranceOverrides.first?.assignment.displayName == "Dara")
    }

    /// Every line the panel would be showing, each windowed to the same
    /// stretch, which is what the panel sends for a selection inside one turn.
    private static func windows(
        of store: MeetingStore, from start: Double, to end: Double
    ) throws -> [SpeakerRangePart] {
        ((try store.readCanonicalTranscript())?.utterances ?? []).map {
            SpeakerRangePart(utteranceID: $0.id, startSeconds: start, endSeconds: end)
        }
    }

    /// A meeting with one transcript line: a question and its answer run
    /// together on one speaker, with word timings a second apart.
    /// - Parameter padded: the line starts a second before its first word and
    ///   ends a second after its last, which is what a decoder reports.
    private static func makeTranscribedMeeting(
        root: URL, withOverlappingTwin: Bool = false, padded: Bool = false
    ) throws -> (id: String, store: MeetingStore, repository: MeetingRepository) {
        let repository = MeetingRepository(root: root)
        let started = Date(timeIntervalSince1970: 1_787_070_000)
        let created = try repository.createMeeting(
            source: .googleMeet, provider: .googleMeet, startedAt: started,
            titles: TitleCandidates(provider: "Weekly sync", timestampFallback: "f"), now: started
        )
        _ = try created.store.updateMetadata { $0.durationSeconds = 30 }
        let texts = ["so", "what", "do", "you", "think", "i", "think", "we", "ship", "on", "friday"]
        // A padded line begins a second before its first word and ends a
        // second after its last, which is what a decoder reports.
        let lead = padded ? 1.0 : 0.0
        let words = texts.enumerated().map {
            RawTranscriptWord(
                start: lead + Double($0.offset), end: lead + Double($0.offset) + 0.7,
                text: " \($0.element)"
            )
        }
        let lineStart = 0.0
        let lineEnd = padded ? 12.7 : 11.0
        var utterances = [
            Utterance(
                id: Utterance.identifier(
                    chunkID: "c1", track: .remote, start: lineStart, end: lineEnd
                ),
                start: lineStart, end: lineEnd, track: .remote,
                rawSpeakerLabel: "remote-001_speaker_00",
                speakerKey: "remote-001_speaker_00", text: texts.joined(separator: " "),
                chunkID: "c1", model: "m", words: words
            )
        ]
        if withOverlappingTwin {
            // The next chunk's own transcription of the same audio, segmented
            // differently and kept because it is not similar enough to drop.
            let twinWords = ["the", "other", "chunk", "heard", "this", "too"].enumerated().map {
                RawTranscriptWord(
                    start: 4 + Double($0.offset), end: 4 + Double($0.offset) + 0.7,
                    text: " \($0.element)"
                )
            }
            utterances.append(
                Utterance(
                    id: Utterance.identifier(chunkID: "c2", track: .remote, start: 4, end: 10),
                    start: 4, end: 10, track: .remote, rawSpeakerLabel: "remote-001_speaker_00",
                    speakerKey: "remote-001_speaker_00", text: "the other chunk heard this too",
                    chunkID: "c2", model: "m", words: twinWords
                ))
        }
        try created.store.writeCanonicalTranscript(
            CanonicalTranscript(generatedAt: started, utterances: utterances)
        )
        var map = SpeakerMap()
        map.assign("Nadia", to: "remote-001_speaker_00")
        try created.store.writeSpeakerMap(map)
        return (created.metadata.id, created.store, repository)
    }
}

/// Blocks each diarization request until another one is running alongside it,
/// which distinguishes concurrent uploads from sequential ones.
private final class ConcurrencyProbeBackend: AIBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private(set) var peakInFlight = 0
    private(set) var requestCount = 0

    func isConfigured() async -> Bool { true }

    func verifyCredentials(model: String) async throws {}

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResponse {
        try await diarize(DiarizationRequest(audio: request.audio, model: request.model))
    }

    func diarize(_ request: DiarizationRequest) async throws -> TranscriptionResponse {
        lock.withLock {
            inFlight += 1
            requestCount += 1
            peakInFlight = max(peakInFlight, inFlight)
        }
        // Wait for a companion request; a sequential caller times out here
        // with peakInFlight stuck at 1. The deadline is clock time, generous
        // for a slow machine exporting the next chunk, and only a sequential
        // pipeline ever waits it out.
        let deadline = ContinuousClock.now + .seconds(15)
        while !lock.withLock({ peakInFlight >= 2 }), ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        lock.withLock { inFlight -= 1 }
        return TranscriptionResponse(
            segments: [RawTranscriptSegment(start: 0, end: 1, text: "Chunk.", speaker: "A")],
            text: "Chunk.",
            durationSeconds: nil,
            rawBody: Data("{}".utf8)
        )
    }

    func resolveSpeakers(
        _ request: SpeakerResolutionRequest, model: String
    ) async throws -> [SpeakerSuggestion] { [] }

    func enrich(_ request: EnrichmentRequest, model: String) async throws -> MeetingEnrichment {
        MeetingEnrichment()
    }
}

/// An error the pipeline has no mapping for, which it files as a failure of
/// local work that costs nothing to run again.
private struct ProcessingPipelineTestsUnknownError: Error {}
