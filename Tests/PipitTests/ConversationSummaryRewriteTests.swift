import Foundation
import PipitCore
import PipitIntegrations
import PipitLocalAI
import PipitServices
import Synchronization
import Testing

/// Writing a conversation's summary again after recordings were linked: when
/// it waits, what it reads, and that a failure leaves the meeting finished.
@Suite("ConversationSummaryRewrite")
struct ConversationSummaryRewriteTests {
    static let base = Date(timeIntervalSince1970: 1_787_070_000)

    /// Two recordings an hour apart, both with words, the second linked under
    /// the first the way `combine` links it.
    static func makeLinkedPair(
        root: URL, secondState: ProcessingState = .complete, days: Double = 0
    ) throws -> (repository: MeetingRepository, ids: [String], stores: [MeetingStore]) {
        let words = ["opening budget question", "closing hiring answer"]
        let made = try words.enumerated().map { index, text in
            try RuntimeFixtures.makeMeeting(
                root: root, clusters: ["remote-001_speaker_00"], words: text, title: "Part \(index)",
                startedAt: base.addingTimeInterval(days * 86_400 + Double(index) * 3_600))
        }
        _ = try made[0].store.updateMetadata { $0.absorbedMeetingIDs = [made[1].id] }
        _ = try made[1].store.updateMetadata {
            $0.mergedIntoMeetingID = made[0].id
            $0.processing = ProcessingStatus(state: secondState, updatedAt: base)
        }
        return (
            MeetingRepository(root: root.appendingPathComponent("Meetings")), made.map(\.id),
            made.map(\.store)
        )
    }

    final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func add(_ id: String) { lock.withLock { ids.append(id) } }
        var all: [String] { lock.withLock { ids } }
    }

    static func makePipeline(
        repository: MeetingRepository, backend: FakeAIBackend, failures: Failures = Failures(),
        summaryFailures: Failures = Failures(), summaryBackups: URL? = nil,
        onProgress: @escaping @Sendable (ProcessingPipeline.Progress) -> Void = { _ in },
        onSummaryRewritten: @escaping @Sendable (String) -> Void = { _ in },
        onSummaryRewriting: @escaping @Sendable (String, Bool) -> Void = { _, _ in }
    ) -> ProcessingPipeline {
        ProcessingPipeline(
            repository: repository, backend: backend, clock: ManualClock(),
            settingsProvider: { AppSettings() },
            onProgress: onProgress,
            onFailure: { id, _ in failures.add(id) },
            onSummaryRewritten: onSummaryRewritten,
            onSummaryFailure: { id, _ in summaryFailures.add(id) },
            onSummaryRewriting: onSummaryRewriting,
            summaryBackups: summaryBackups,
            wait: { _ in })
    }

    @Test("a rewrite asked while a recording is processing is written when that recording ends")
    func owedRewriteIsPaidWhenTheRecordingEnds() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root, secondState: .transcribing)
        let backend = FakeAIBackend()
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])
        #expect(backend.enrichmentRequests.isEmpty, "nothing is asked while a part is still being processed")

        // The part finishes; the job that ran it ends by asking for what is owed.
        _ = try pair.stores[1].updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: Self.base)
        }
        await pipeline.process(meetingID: pair.ids[1])

        let request = try #require(backend.enrichmentRequests.last)
        #expect(request.transcript.contains("opening budget question"))
        #expect(request.transcript.contains("closing hiring answer"))
        #expect(pair.stores[0].readSummaryDocument().summary == "Discussed retrieval.")
    }

    @Test("a change made while a rewrite is in flight is written afterwards, from the conversation as it is then")
    func askDuringARewriteIsPaidAfterIt() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        let backend = FakeAIBackend()
        let open = Mutex(false)
        backend.enrichInterference = {
            while !open.withLock({ $0 }) { try? await Task.sleep(nanoseconds: 2_000_000) }
        }
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)
        let first = Task { await pipeline.refreshConversationSummary(meetingID: pair.ids[0]) }
        while backend.enrichmentRequests.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }

        // The second recording is separated while the model is still reading
        // both, and the person's change asks again.
        _ = try pair.stores[0].updateMetadata { $0.absorbedMeetingIDs = [] }
        _ = try pair.stores[1].updateMetadata { $0.mergedIntoMeetingID = nil }
        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])
        #expect(backend.enrichmentRequests.count == 1, "one rewrite at a time")
        open.withLock { $0 = true }
        await first.value

        #expect(backend.enrichmentRequests.count == 2)
        let last = try #require(backend.enrichmentRequests.last)
        #expect(last.transcript.contains("opening budget question"))
        #expect(!last.transcript.contains("closing hiring answer"), "the part that left is not in it")
    }

    @Test("a rewrite reports no progress, so no meeting is announced as ready")
    func rewriteDoesNotAnnounceReady() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        let backend = FakeAIBackend()
        let reports = Failures()
        let pipeline = Self.makePipeline(
            repository: pair.repository, backend: backend,
            onProgress: { reports.add($0.meetingID) })

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        #expect(backend.enrichmentRequests.count == 1)
        #expect(pair.stores[0].readSummaryDocument().summary == "Discussed retrieval.")
        #expect(reports.all.isEmpty, "a completed report is what posts the notification")
    }

    @Test("notes typed during a later recording reach the request on the conversation's clock")
    func laterNotesAreInTheRequest() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        try pair.stores[0].appendNote("first note", at: Self.base.addingTimeInterval(300))
        try pair.stores[1].appendNote("later note", at: Self.base.addingTimeInterval(3_720))
        let backend = FakeAIBackend()
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        let notes = try #require(backend.enrichmentRequests.last?.humanNotes)
        #expect(notes.contains("first note"))
        #expect(notes.contains("[1:02:00] later note"), "two minutes into a part that began an hour in")
    }

    @Test("a rewrite that cannot run for want of a key is still owed at the next launch")
    func debtSurvivesNoKeyAndRelaunch() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        let offline = FakeAIBackend()
        offline.configured = false
        await Self.makePipeline(repository: pair.repository, backend: offline)
            .refreshConversationSummary(meetingID: pair.ids[0])
        #expect(offline.enrichmentRequests.isEmpty)
        #expect(try pair.stores[0].readMetadata().summaryNeedsRewrite == true)
        #expect(
            try pair.stores[0].readMetadata().processing.skippedForMissingKey == true,
            "the pane can say why nothing happened")

        // A new run of the app, with a key.
        let backend = FakeAIBackend()
        await Self.makePipeline(repository: pair.repository, backend: backend)
            .payLaunchSummaryRewrites()

        #expect(backend.enrichmentRequests.count == 1)
        #expect(pair.stores[0].readSummaryDocument().summary == "Discussed retrieval.")
        #expect(try pair.stores[0].readMetadata().summaryNeedsRewrite == nil, "paid, so not owed again")
        #expect(try pair.stores[0].readMetadata().processing.skippedForMissingKey == false)
    }

    @Test("the rewrite replaces the description and leaves a newer processing state alone")
    func rewriteWritesOnlyItsFields() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        _ = try pair.stores[0].updateMetadata { $0.descriptionText = "About the first part." }
        let backend = FakeAIBackend()
        backend.enrichment = MeetingEnrichment(
            title: "Whole call", summary: "Covers both.", description: "About both parts.")
        let store = pair.stores[0]
        backend.enrichInterference = {
            // A retry started while the model was answering.
            _ = try? store.updateMetadata {
                $0.processing = ProcessingStatus(state: .transcribing, updatedAt: Self.base)
            }
        }
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        let metadata = try pair.stores[0].readMetadata()
        #expect(metadata.descriptionText == "About both parts.")
        #expect(metadata.titles.ai == "Whole call")
        #expect(metadata.processing.state == .transcribing, "the newer state is not overwritten")
    }

    @Test("a conversation too long for one request keeps how each recording opened and ended")
    func longConversationKeepsEveryRecordingsEnds() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let filler = String(repeating: "filler ", count: 200)
        let made = try (0..<5).map { index in
            let part = try RuntimeFixtures.makeMeeting(
                root: root, clusters: ["remote-001_speaker_00"], title: "Part \(index)",
                startedAt: Self.base.addingTimeInterval(Double(index) * 3_600))
            let utterances = (0..<20).map { line in
                let text =
                    line == 0
                    ? "start\(index) " + filler : line == 19 ? "end\(index) " + filler : filler
                return Utterance(
                    id: "u\(line)", start: Double(line) * 10, end: Double(line) * 10 + 8,
                    track: .remote, rawSpeakerLabel: "remote-001_speaker_00",
                    speakerKey: "remote-001_speaker_00", text: text, chunkID: "c1", model: "m")
            }
            try part.store.writeCanonicalTranscript(
                CanonicalTranscript(generatedAt: Self.base, utterances: utterances))
            return part
        }
        _ = try made[0].store.updateMetadata { $0.absorbedMeetingIDs = made.dropFirst().map(\.id) }
        for part in made.dropFirst() {
            _ = try part.store.updateMetadata { $0.mergedIntoMeetingID = made[0].id }
        }
        let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
        let conversation = try #require(repository.logicalMeeting(id: made[0].id))

        let request = try #require(
            try ProcessingPipeline.enrichmentRequest(
                conversation: conversation, metadata: conversation.primary.metadata,
                settings: AppSettings(), folders: []))

        #expect(request.transcript.count <= 120_000)
        for index in 0..<5 {
            #expect(request.transcript.contains("start\(index) "), "recording \(index) opening")
            #expect(request.transcript.contains("end\(index) "), "recording \(index) ending")
        }
        #expect(
            request.transcript.contains("[The rest of this recording is left out here.]"),
            "a reader of the request is told where the middle went")
    }

    @Test("a rewrite paid at the end of a job tells the window, which no report of the job does")
    func rewritePaidAfterAJobIsAnnounced() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root, secondState: .transcribing)
        let announced = Failures()
        let pipeline = Self.makePipeline(
            repository: pair.repository, backend: FakeAIBackend(),
            onSummaryRewritten: { announced.add($0) })
        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])
        #expect(announced.all.isEmpty)

        _ = try pair.stores[1].updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: Self.base)
        }
        await pipeline.process(meetingID: pair.ids[1])

        #expect(announced.all == [pair.ids[0]])
    }

    @Test("a conversation with nothing to summarize stops owing a rewrite")
    func noWordsClearsTheDebt() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        for store in pair.stores { try FileManager.default.removeItem(at: store.layout.canonicalTranscript) }
        let backend = FakeAIBackend()
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        #expect(backend.enrichmentRequests.isEmpty)
        #expect(try pair.stores[0].readMetadata().summaryNeedsRewrite == nil)
        #expect(try pair.stores[0].readMetadata().summaryCoversParts == true)

        // A summary with no words behind it is not marked again at launch.
        try pair.stores[0].writeSummary("Typed by hand.")
        await pipeline.payLaunchSummaryRewrites()
        #expect(try pair.stores[0].readMetadata().summaryNeedsRewrite == nil)
    }

    @Test("a link made while the rewrite is being written keeps the debt on disk until it is paid")
    func newerDebtKeepsTheFlag() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        let backend = FakeAIBackend()
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)
        let store = pair.stores[0]
        let id = pair.ids[0]
        let calls = Mutex(0)
        let flagAtSecondRequest = Mutex<Bool?>(nil)
        backend.enrichInterference = {
            let call = calls.withLock {
                $0 += 1
                return $0
            }
            if call == 1 {
                // Another link arrives while the model is answering.
                await pipeline.refreshConversationSummary(meetingID: id)
            } else {
                // The app could quit here, before the second request is answered.
                flagAtSecondRequest.withLock { $0 = (try? store.readMetadata())?.summaryNeedsRewrite }
            }
        }

        await pipeline.refreshConversationSummary(meetingID: id)

        #expect(backend.enrichmentRequests.count == 2)
        #expect(flagAtSecondRequest.withLock { $0 } == true)
        #expect(try store.readMetadata().summaryNeedsRewrite == nil, "paid in the end")
    }

    @Test("a part that failed does not stop the summary from being written from the rest")
    func failedPartDoesNotBlockTheRewrite() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root, secondState: .failed)
        let backend = FakeAIBackend()
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        let request = try #require(backend.enrichmentRequests.last)
        #expect(request.transcript.contains("opening budget question"))
        #expect(pair.stores[0].readSummaryDocument().summary == "Discussed retrieval.")
        #expect(try pair.stores[1].readMetadata().processing.state == .failed, "the failed part stays failed")
    }

    @Test("a failed rewrite is reported and leaves the finished meeting finished")
    func failedRewriteLeavesTheMeetingComplete() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        _ = try pair.stores[0].updateMetadata { $0.titles.ai = "Earlier title" }
        let backend = FakeAIBackend()
        backend.failEnrichment = .transport(reason: "offline")
        let failures = Failures()
        let summaryFailures = Failures()
        let pipeline = Self.makePipeline(
            repository: pair.repository, backend: backend, failures: failures,
            summaryFailures: summaryFailures)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        let metadata = try pair.stores[0].readMetadata()
        #expect(metadata.processing.state == .complete)
        #expect(metadata.titles.ai == "Earlier title")
        #expect(summaryFailures.all == [pair.ids[0]], "the person is told")
        #expect(failures.all.isEmpty, "without the Retry that runs no rewrite")

        // Not blocked afterwards: the next ask writes the summary.
        backend.failEnrichment = nil
        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])
        #expect(pair.stores[0].readSummaryDocument().summary == "Discussed retrieval.")
        #expect(try pair.stores[0].readMetadata().processing.state == .complete)
    }

    @Test("without a key nothing is asked and nothing about the meeting changes")
    func noKeyNoRewrite() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pair = try Self.makeLinkedPair(root: root)
        var before = try pair.stores[0].readMetadata()
        before.summaryNeedsRewrite = true  // what is owed is recorded
        before.processing.skippedForMissingKey = true  // and why nothing happened
        let backend = FakeAIBackend()
        backend.configured = false
        let failures = Failures()
        let pipeline = Self.makePipeline(repository: pair.repository, backend: backend, failures: failures)

        await pipeline.refreshConversationSummary(meetingID: pair.ids[0])

        #expect(backend.enrichmentRequests.isEmpty)
        #expect(failures.all.isEmpty)
        #expect(try pair.stores[0].readMetadata() == before)
    }

    /// The local path with the models replaced, for a recording that is
    /// processed for real.
    static func makeLocalPipeline(
        repository: MeetingRepository, backend: FakeAIBackend, root: URL,
        onAudioArchived: @escaping @Sendable (String) -> Void = { _ in }
    ) -> ProcessingPipeline {
        var settings = AppSettings()
        settings.enrichment = EnrichmentSettings(
            generateTitle: true, generateDescription: false, generateNotes: false,
            generateSummary: true, suggestSpeakers: false)
        return PipelineFixtures.makePipeline(
            repository: repository, backend: backend,
            transcriber: StubLocalTranscriber(segments: [
                RawTranscriptSegment(
                    start: 0, end: 5, text: "we ship friday", speaker: nil,
                    words: [RawTranscriptWord(start: 0, end: 2, text: " we ship friday")])
            ]),
            diarizer: StubLocalDiarizer(
                intervals: [DiarizationInterval(start: 0, end: 5, clusterID: "S1")],
                chunkEmbeddings: []),
            speakers: nil, settings: settings, scratchRoot: root.appendingPathComponent("scratch"),
            onAudioArchived: onAudioArchived)
    }

    static func occurrences(of word: String, in text: String) -> Int {
        text.components(separatedBy: word).count - 1
    }

    @Test("a call rejoined before it is processed writes one summary from both recordings")
    func rejoinedRecordingAsksForTheConversationSummary() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let later = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let backend = FakeAIBackend()
        let pipeline = Self.makeLocalPipeline(repository: earlier.repository, backend: backend, root: root)
        await pipeline.process(meetingID: earlier.metadata.id)
        #expect(backend.enrichmentRequests.count == 1)

        // The call dropped and was rejoined: the second recording is linked
        // before it has been processed, so it relies on the job that ends.
        _ = try earlier.store.updateMetadata { $0.absorbedMeetingIDs = [later.metadata.id] }
        _ = try later.store.updateMetadata { $0.mergedIntoMeetingID = earlier.metadata.id }
        backend.enrichment = MeetingEnrichment(title: "Whole call", summary: "Covers both halves.")
        await pipeline.process(meetingID: later.metadata.id)

        #expect(backend.enrichmentRequests.count == 2, "the continuation asks nothing of its own")
        let request = try #require(backend.enrichmentRequests.last)
        #expect(
            Self.occurrences(of: "we ship friday", in: request.transcript) == 4, "two tracks in each of two recordings")
        // Its run over, the continuation's folder moved inside the earlier one.
        let laterStore = try #require(
            earlier.repository.findMeeting(id: later.metadata.id, includingMerged: true)
        ).store
        #expect(
            laterStore.layout.root.deletingLastPathComponent().standardizedFileURL
                == earlier.store.layout.parts.standardizedFileURL)
        #expect(earlier.store.readSummaryDocument().summary == "Covers both halves.")
        #expect((laterStore.readSummaryDocument().summary ?? "").isEmpty)
        #expect(try earlier.store.readMetadata().processing.state == .complete)
        #expect(try laterStore.readMetadata().processing.state == .complete)
    }

    @Test("a rewrite whose paid answer cannot be saved is not bought again at launch")
    func anUnsavableRewriteStopsAsking() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        let earlier = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let later = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let summary = earlier.store.layout.summary
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: summary.path)
            try? FileManager.default.removeItem(at: root)
        }
        let backend = FakeAIBackend()
        let pipeline = Self.makeLocalPipeline(repository: earlier.repository, backend: backend, root: root)
        await pipeline.process(meetingID: earlier.metadata.id)
        #expect(backend.enrichmentRequests.count == 1)
        // The first recording is finished; its summary can no longer be replaced.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: summary.path)
        _ = try earlier.store.updateMetadata { $0.absorbedMeetingIDs = [later.metadata.id] }
        _ = try later.store.updateMetadata { $0.mergedIntoMeetingID = earlier.metadata.id }
        await pipeline.process(meetingID: later.metadata.id)
        #expect(backend.enrichmentRequests.count == 2, "the rewrite was asked for and its answer lost")

        await pipeline.payLaunchSummaryRewrites()
        await pipeline.payLaunchSummaryRewrites()

        #expect(backend.enrichmentRequests.count == 2, "no launch buys it again")
        #expect(try earlier.store.readMetadata().summaryRewriteGivenUp == true)
    }

    @Test("a continuation moved into the conversation's folder after its run tells the window")
    func theFinalTidyTellsTheWindow() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let later = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let backend = FakeAIBackend()
        let pipeline = Self.makeLocalPipeline(repository: earlier.repository, backend: backend, root: root)
        await pipeline.process(meetingID: earlier.metadata.id)
        _ = try earlier.store.updateMetadata { $0.absorbedMeetingIDs = [later.metadata.id] }
        _ = try later.store.updateMetadata { $0.mergedIntoMeetingID = earlier.metadata.id }
        let told = Mutex<[String]>([])
        let watched = Self.makeLocalPipeline(
            repository: earlier.repository, backend: backend, root: root,
            onAudioArchived: { id in told.withLock { $0.append(id) } })

        await watched.process(meetingID: later.metadata.id)

        let laterStore = try #require(
            earlier.repository.findMeeting(id: later.metadata.id, includingMerged: true)
        ).store
        #expect(
            laterStore.layout.root.deletingLastPathComponent().standardizedFileURL
                == earlier.store.layout.parts.standardizedFileURL, "the continuation moved")
        #expect(
            told.withLock { $0 }.last == earlier.metadata.id,
            "the conversation was read again after the move: \(told.withLock { $0 })")
    }

    @Test("a recording linked while its own summary is being written does not keep that summary")
    func linkDuringEnrichmentWritesNoSummaryOfItsOwn() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let later = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        let backend = FakeAIBackend()
        let pipeline = Self.makeLocalPipeline(repository: earlier.repository, backend: backend, root: root)
        await pipeline.process(meetingID: earlier.metadata.id)

        // The merge lands while the model is answering the second recording's
        // own request.
        let earlierStore = earlier.store
        let laterStore = later.store
        let earlierID = earlier.metadata.id
        let laterID = later.metadata.id
        let linked = Mutex(false)
        backend.enrichInterference = {
            guard
                linked.withLock({
                    let was = $0
                    $0 = true
                    return !was
                })
            else { return }
            _ = try? earlierStore.updateMetadata { $0.absorbedMeetingIDs = [laterID] }
            _ = try? laterStore.updateMetadata { $0.mergedIntoMeetingID = earlierID }
        }
        backend.enrichment = MeetingEnrichment(title: "Whole call", summary: "Covers both halves.")
        await pipeline.process(meetingID: later.metadata.id)

        #expect((later.store.readSummaryDocument().summary ?? "").isEmpty, "no summary of its own")
        let last = try #require(backend.enrichmentRequests.last)
        #expect(Self.occurrences(of: "we ship friday", in: last.transcript) == 4, "both recordings")
        #expect(earlier.store.readSummaryDocument().summary == "Covers both halves.")
    }

    @Test("a conversation too long for one request is cut across every recording")
    func longConversationIsCutEvenly() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "filler ", count: 3_000)
        let made = try (0..<4).map { index in
            try RuntimeFixtures.makeMeeting(
                root: root, clusters: ["remote-001_speaker_00"], words: "marker\(index) " + long,
                title: "Part \(index)", startedAt: Self.base.addingTimeInterval(Double(index) * 3_600))
        }
        _ = try made[0].store.updateMetadata { $0.absorbedMeetingIDs = made.dropFirst().map(\.id) }
        for part in made.dropFirst() {
            _ = try part.store.updateMetadata { $0.mergedIntoMeetingID = made[0].id }
        }
        let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
        let conversation = try #require(repository.logicalMeeting(id: made[0].id))

        let request = try #require(
            try ProcessingPipeline.enrichmentRequest(
                conversation: conversation, metadata: conversation.primary.metadata,
                settings: AppSettings(), folders: []))

        #expect(request.transcript.count <= 120_000)
        for index in 0..<4 {
            #expect(request.transcript.contains("marker\(index)"), "recording \(index) is in the request")
        }
    }
}
