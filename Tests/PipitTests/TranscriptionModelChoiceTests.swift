import Foundation
import PipitCore
import Testing

@testable import PipitLocalAI
@testable import PipitServices

/// Settings offers an on-device engine as a choice only once its model is on
/// this Mac, so a selected engine whose model is gone falls back instead of
/// downloading at the next meeting.
@Suite("Transcription model choice")
struct TranscriptionModelChoiceTests {
    private static func receipt() -> LocalUnitReceipt {
        LocalUnitReceipt(revision: "test", bytes: 1_000, installedAt: Date())
    }

    private static func snapshot(_ units: Set<LocalModelUnit>) -> LocalModelSnapshot {
        LocalModelSnapshot(receipts: Dictionary(uniqueKeysWithValues: units.map { ($0, receipt()) }))
    }

    // MARK: the rule

    @Test("an engine whose model is on disk stays chosen")
    func anEngineWhoseModelIsOnDiskStaysChosen() {
        #expect(LocalTranscriptionModel.fallback(for: .cohere2, installed: [.cohere2]) == nil)
        #expect(LocalTranscriptionModel.fallback(for: .apple, installed: []) == nil)
    }

    @Test("a missing engine falls back to Apple Speech wherever it is offered")
    func aMissingEngineFallsBackToAppleSpeechWhereverItIsOffered() {
        let offered: [LocalTranscriptionModel] = [.apple, .parakeet, .cohere2Nano, .cohere2]
        #expect(
            LocalTranscriptionModel.fallback(for: .cohere2, installed: [.parakeet], offered: offered) == .apple)
    }

    @Test("without Apple Speech, a missing engine falls back to an installed one, or stays")
    func withoutAppleSpeechAMissingEngineFallsBackToAnInstalledOneOrStays() {
        let offered: [LocalTranscriptionModel] = [.parakeet, .cohere2Nano, .cohere2]
        #expect(
            LocalTranscriptionModel.fallback(for: .cohere2, installed: [.cohere2Nano], offered: offered)
                == .cohere2Nano)
        #expect(
            LocalTranscriptionModel.fallback(for: .cohere2, installed: [], offered: offered) == nil,
            "with nothing installed the next meeting downloads the choice")
    }

    @Test("each engine's download is what the configuration requires for it")
    func eachEnginesDownloadIsWhatTheConfigurationRequiresForIt() {
        var settings = AppSettings()
        settings.processing.transcription = .local
        for model in [
            LocalTranscriptionModel.apple, .parakeet, .parakeetUltra, .cohere, .cohere2Nano, .cohere2,
            .canary, .whisper,
        ] {
            settings.processing.localTranscriptionModel = model
            #expect(
                LocalModelUnit.required(for: settings) == Set([.diarizer, .voiceActivity]).union(model.downloadUnits))
            if let unit = model.modelUnit { #expect(model.downloadUnits.contains(unit)) }
        }
    }

    // MARK: the runtime

    @MainActor
    private static func runtime(choosing model: LocalTranscriptionModel) throws -> PipitRuntime {
        let root = try TestPaths.makeTemporaryDirectory()
        let runtime = PipitRuntime(settingsDirectory: root)
        var settings = runtime.settings
        settings.processing.transcription = .local
        settings.processing.localTranscriptionModel = model
        runtime.update(settings: settings)
        return runtime
    }

    @Test("a chosen engine with no model on disk falls back")
    @MainActor
    func aChosenEngineWithNoModelOnDiskFallsBack() throws {
        let runtime = try Self.runtime(choosing: .cohere2)
        runtime.localModelState = .installed(Self.snapshot([.diarizer, .voiceActivity, .parakeet]))
        runtime.fallBackFromMissingTranscriptionModel()
        let expected = LocalTranscriptionModel.offered.contains(.apple) ? LocalTranscriptionModel.apple : .parakeet
        #expect(runtime.settings.processing.localTranscriptionModel == expected)
    }

    @Test("a download in progress keeps the choice")
    @MainActor
    func aDownloadInProgressKeepsTheChoice() throws {
        let runtime = try Self.runtime(choosing: .cohere2)
        runtime.localModelState = .downloading(fraction: 0.4, detail: "", present: Self.snapshot([.parakeet]))
        runtime.fallBackFromMissingTranscriptionModel()
        #expect(runtime.settings.processing.localTranscriptionModel == .cohere2)

        runtime.localModelState = .installed(Self.snapshot([.parakeet]))
        runtime.transcriptionDownload = .cohere2
        runtime.fallBackFromMissingTranscriptionModel()
        #expect(runtime.settings.processing.localTranscriptionModel == .cohere2)
    }

    @Test("cloud transcription leaves the stored on-device choice alone")
    @MainActor
    func cloudTranscriptionLeavesTheStoredOnDeviceChoiceAlone() throws {
        let runtime = try Self.runtime(choosing: .cohere2)
        var settings = runtime.settings
        settings.processing.transcription = .openAI
        runtime.update(settings: settings)
        runtime.localModelState = .installed(Self.snapshot([]))
        runtime.fallBackFromMissingTranscriptionModel()
        #expect(runtime.settings.processing.localTranscriptionModel == .cohere2)
    }

    @Test("deleting the chosen engine's model switches away from it")
    @MainActor
    func deletingTheChosenEnginesModelSwitchesAwayFromIt() async throws {
        let runtime = try Self.runtime(choosing: .parakeet)
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        runtime.models = LocalModelManager(applicationSupport: root, required: [])
        await runtime.deleteTranscriptionModel(.parakeet)
        if LocalTranscriptionModel.offered.contains(.apple) {
            #expect(runtime.settings.processing.localTranscriptionModel == .apple)
        } else {
            #expect(runtime.settings.processing.localTranscriptionModel == .parakeet, "nothing else to use")
        }
    }
}
