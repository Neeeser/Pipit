import Foundation
import PipitCore
import Testing

@testable import PipitEval

@Suite("BenchEngines")
struct BenchEngineTests {
    @Test("the benchmark reports an unwritable results file")
    func unwritableBenchmarkResults() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(throws: CocoaError.self) {
            try BenchCommand.writeOut([], to: file.appendingPathComponent("results.json"))
        }
    }

    @Test("a live replay without reference words cannot report a perfect score")
    func emptyLiveReference() {
        let report = LiveCommand.wordError(reference: [], live: ["test"])
        #expect(!report.contains("%"))
        #expect(report.contains("1 live word"))
    }

    @Test("a live replay stops at the requested word boundary inside a turn")
    func liveReferenceCutoff() {
        var segment = RawTranscriptSegment(
            start: 0, end: 2, text: "before after", speaker: nil,
            words: [
                RawTranscriptWord(start: 0, end: 1, text: "before"),
                RawTranscriptWord(start: 1, end: 2, text: "after"),
            ])
        #expect(LiveCommand.referenceText([segment], before: 1) == ["before"])
        #expect(LiveCommand.referenceText([segment], before: 1.2) == ["before"])
        segment.words = nil
        #expect(LiveCommand.referenceText([segment], before: 1) == nil)
        #expect(LiveCommand.referenceText([segment], before: 2) == ["before after"])
    }

    @Test("every local engine is reachable by its raw value, Parakeet Ultra included")
    func everyLocalEngineIsReachableByItsRawValue() {
        for model in LocalTranscriptionModel.allCases {
            #expect(BenchCommand.Engine.parse(model.rawValue) == .local(model))
        }
        #expect(BenchCommand.Engine.parse("parakeet-ultra") == .local(.parakeetUltra))
        #expect(BenchCommand.Engine.valid.contains("parakeet-ultra"))
    }

    @Test("an external engine is named after the prefix and runs on the local path")
    func anExternalEngineIsNamedAfterThePrefix() {
        #expect(BenchCommand.Engine.parse("external:cohere-nano") == .external("cohere-nano"))
        #expect(BenchCommand.Engine.parse("external:")?.name == nil)
        #expect(BenchCommand.Engine.parse("external:cohere-nano")?.name == "cohere-nano")
        #expect(BenchCommand.Engine.parse("external:cohere-nano")?.isCloud == false)
        let settings = BenchCommand.settings(engine: .external("cohere-nano"), diarizer: "local")
        #expect(settings.processing.usesLocalTranscription)
    }

    @Test("the install size of the Ultra engine counts its own weights, not Parakeet's")
    func theInstallSizeOfTheUltraEngineCountsItsOwnWeights() {
        let ultra = BenchCommand.installSize(engineName: "parakeet-ultra", diarizer: "local")
        let v3 = BenchCommand.installSize(engineName: "parakeet", diarizer: "local")
        #expect(ultra != v3)

        let units = LocalModelUnit.recommended(
            for: BenchCommand.settings(engine: .local(.parakeetUltra), diarizer: "local"))
        #expect(units.contains(.parakeetUltra))
        #expect(!units.contains(.parakeet))
        #expect(
            BenchCommand.installBytes(engineName: "parakeet-ultra", diarizer: "local")
                == units.reduce(Int64(0)) { $0 + $1.approximateBytes }
        )
    }

    @Test("Parakeet Ultra refuses the live flags it would silently ignore")
    func parakeetUltraRefusesTheLiveFlags() {
        var options = BenchCommand.Options(applicationSupport: FileManager.default.temporaryDirectory)
        #expect(BenchCommand.liveFlagConflict(engines: [.local(.parakeetUltra)], options: options) == nil)
        options.livePhrases = true
        options.liveEngine = true
        let message = BenchCommand.liveFlagConflict(engines: [.local(.parakeetUltra)], options: options)
        #expect(message?.contains("--live-phrases") == true)
        #expect(message?.contains("--live-engine") == true)
        #expect(BenchCommand.liveFlagConflict(engines: [.local(.parakeet)], options: options) == nil)
    }
}
