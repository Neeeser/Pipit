import Foundation
import PipitCore
import PipitServices
import Testing

@testable import PipitEval

/// `pipit-eval --attribution` changes what a run measures, so a command that
/// would ignore it refuses it, and a reprocess that would write the app's own
/// meetings refuses any mode but the one the app runs.
@Suite("Eval attribution flag")
struct EvalAttributionFlagTests {
    @Test("only bench and reprocess accept an attribution mode")
    func onlyBenchAndReprocessAcceptAnAttributionMode() {
        #expect(Arguments.attributionRefusal(command: "bench") == nil)
        #expect(Arguments.attributionRefusal(command: "reprocess") == nil)
        for command in ["echo", "aec", "gate", "reanalyze", "live", "summaries", "voices"] {
            #expect(
                Arguments.attributionRefusal(command: command) != nil,
                "\(command) ignores the flag, so it must refuse it")
        }
    }

    @Test("a reprocess in the app's own archive keeps to the mode the app runs")
    func aReprocessInTheAppsOwnArchiveKeepsToTheModeTheAppRuns() {
        let app = URL(fileURLWithPath: "/Users/someone/Documents/Pipit/Meetings")
        let copy = URL(fileURLWithPath: "/Users/someone/Documents/experiment/Meetings")
        #expect(
            ReprocessCommand.refusal(attribution: .sensorFirst, archive: app, appArchive: app) != nil)
        #expect(
            ReprocessCommand.refusal(attribution: .current, archive: app, appArchive: app) == nil)
        #expect(
            ReprocessCommand.refusal(attribution: .sensorFirst, archive: copy, appArchive: app) == nil)
    }
}

/// `pipit-eval reprocess` reads its engine from the support folder's settings,
/// which no longer decode to a retired engine, so `--engine` names one directly.
@Suite("Eval reprocess engine")
struct EvalReprocessEngineTests {
    @Test("reprocess takes any local engine, retired ones included")
    func reprocessTakesAnyLocalEngine() {
        for engine in ["whisper", "cohere", "parakeet"] {
            let arguments = Arguments(["reprocess", "--meeting", "/tmp/meeting", "--engine", engine])
            #expect(arguments?.reprocessEngine?.rawValue == engine)
        }
        #expect(Arguments(["reprocess", "--meeting", "/tmp/meeting"])?.reprocessEngine == nil)
    }

    @Test("reprocess refuses an engine name it does not know")
    func reprocessRefusesAnUnknownEngine() {
        #expect(Arguments(["reprocess", "--meeting", "/tmp/meeting", "--engine", "parkeet"]) == nil)
    }

    @Test("live and live-session read the engine and the -clean wording")
    func liveCommandsReadTheEngineAndWording() {
        for command in ["live", "live-session"] {
            let plain = Arguments([command, "--meeting", "/tmp/meeting", "--engine", "parakeet"])
            #expect(plain?.liveSessionEngine == .parakeet)
            #expect(plain?.liveSessionWording == .verbatim)
            let clean = Arguments([command, "--meeting", "/tmp/meeting", "--engine", "cohere-2-clean"])
            #expect(clean?.liveSessionEngine == .cohere2)
            #expect(clean?.liveSessionWording == .clean)
        }
    }

    @Test("live and live-session refuse a run that names no engine")
    func liveCommandsRefuseAMissingEngine() {
        for command in ["live", "live-session"] {
            #expect(
                Arguments([command, "--meeting", "/tmp/meeting"]) == nil,
                "\(command) must not pick an engine nobody asked for")
        }
        // Commands that read an engine from elsewhere keep working without the flag.
        #expect(Arguments(["reprocess", "--meeting", "/tmp/meeting"]) != nil)
    }

    @Test("live and live-session refuse an engine name they do not know")
    func liveCommandsRefuseAnUnknownEngine() {
        for command in ["live", "live-session"] {
            for engine in ["parkeet", "parkeet-clean", "-clean", ""] {
                #expect(
                    Arguments([command, "--meeting", "/tmp/meeting", "--engine", engine]) == nil,
                    "\(command) must not run another engine for \"\(engine)\"")
            }
        }
    }
}

@Suite("Reprocessing copies of a meeting")
struct EvalReprocessTests {
    @Test("Discarding one replay leaves the other replay's audio intact")
    func separateAudioForTheSameMeeting() throws {
        let files = FileManager.default
        let support = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: support) }
        let first = ReprocessCommand.makeScratch(applicationSupport: support)
        let second = ReprocessCommand.makeScratch(applicationSupport: support)
        let id = UUID().uuidString
        let directory = second.directory(for: id)
        let app = ProcessingScratch(root: ProcessingScratch.defaultRoot())
        #expect(first.directory(for: id) != app.directory(for: id))
        try #require(first.directory(for: id) != directory)

        for replay in [first, second] {
            let folder = replay.directory(for: id)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("remote.wav"))
        }
        first.discard(meetingID: id)
        #expect(!files.fileExists(atPath: first.directory(for: id).path))
        #expect(files.fileExists(atPath: directory.appendingPathComponent("remote.wav").path))
    }

    @Test("The replay reports the finished meeting after its folder moves")
    func movedMeeting() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = MeetingRepository(root: root)
        let now = Date()
        let meeting = try repository.createMeeting(
            source: .googleMeet, provider: .googleMeet, startedAt: now,
            titles: TitleCandidates(provider: "Weekly sync", timestampFallback: "fallback"), now: now)
        _ = try meeting.store.updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: now)
        }
        try MeetingFolderStore(archive: MeetingArchiveLayout(root: root)).create(name: "Team")
        _ = try repository.move(meetingID: meeting.metadata.id, toFolder: "Team")

        let result = try #require(
            ReprocessCommand.resultStore(id: meeting.metadata.id, repository: repository))
        #expect(try result.readMetadata().processing.state == .complete)
    }
}
