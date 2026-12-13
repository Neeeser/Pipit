import Foundation
import PipitAudio
import PipitCore
import Testing

@testable import PipitLocalAI
@testable import PipitServices
@testable import PipitUI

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

    @Test("an installed engine keeps its row after it leaves the offered list")
    func anInstalledEngineKeepsItsRowAfterItLeavesTheOfferedList() {
        let offered: [LocalTranscriptionModel] = [.apple, .parakeet, .cohere2Nano, .cohere2]
        #expect(
            LocalTranscriptionModel.settingsRows(selected: .apple, installed: [.canary], offered: offered)
                == offered + [.canary])
        #expect(LocalTranscriptionModel.settingsRows(selected: .apple, installed: [], offered: offered) == offered)
        #expect(
            LocalTranscriptionModel.settingsRows(selected: .canary, installed: [], offered: offered)
                == offered + [.canary], "the selected engine always has a row")
    }

    @Test("a retired engine has no row, even with its model on disk")
    func aRetiredEngineHasNoRow() {
        let offered: [LocalTranscriptionModel] = [.apple, .parakeet, .cohere2Nano, .cohere2]
        #expect(
            LocalTranscriptionModel.settingsRows(
                selected: .whisper, installed: [.whisper, .cohere, .ctcAligner], offered: offered) == offered)
        #expect(LocalTranscriptionModel.pickerRows(selected: .cohere) == LocalTranscriptionModel.offered)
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

    @Test("deleting the chosen engine during another download still switches away from it")
    @MainActor
    func deletingTheChosenEngineDuringAnotherDownloadStillSwitchesAwayFromIt() async throws {
        let runtime = try Self.runtime(choosing: .parakeet)
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        runtime.models = LocalModelManager(applicationSupport: root, required: [])
        runtime.transcriptionDownload = .cohere2Nano
        await runtime.deleteTranscriptionModel(.parakeet)
        if LocalTranscriptionModel.offered.contains(.apple) {
            #expect(runtime.settings.processing.localTranscriptionModel == .apple)
        }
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

    // MARK: live text

    @Test("a live engine with no model on disk falls back to one that runs")
    @MainActor
    func aLiveEngineWithNoModelOnDiskFallsBack() throws {
        let runtime = try Self.runtime(choosing: .parakeet)
        runtime.applyLiveEngine(.cohere2Nano)
        runtime.localModelState = .installed(Self.snapshot([.diarizer, .voiceActivity, .parakeet]))
        runtime.fallBackFromMissingLiveEngine()
        let expected = LiveTranscriptSettings.engines.contains(.apple) ? LocalTranscriptionModel.apple : .parakeet
        #expect(runtime.settings.live.engine == expected)
        #expect(runtime.settings.processing.localTranscriptionModel == .parakeet)
    }

    @Test("a live engine whose model is on disk stays chosen")
    @MainActor
    func aLiveEngineWhoseModelIsOnDiskStays() throws {
        let runtime = try Self.runtime(choosing: .apple)
        runtime.applyLiveEngine(.cohere2Nano)
        runtime.localModelState = .installed(Self.snapshot([.cohere2Nano]))
        runtime.fallBackFromMissingLiveEngine()
        #expect(runtime.settings.live.engine == .cohere2Nano)
    }

    @Test("until someone picks a live engine, Nano is used whenever its model is on this Mac")
    func liveTextUsesNanoWhenInstalled() {
        let offered: [LocalTranscriptionModel] = [.apple, .parakeet, .cohere2Nano, .cohere2]
        #expect(LiveTranscriptSettings.automaticEngine(installed: [.cohere2Nano], offered: offered) == .cohere2Nano)
        #expect(LiveTranscriptSettings.automaticEngine(installed: [.cohere2], offered: offered) == .apple)
        #expect(
            LiveTranscriptSettings.automaticEngine(installed: [], offered: [.parakeet, .cohere2Nano]) == .parakeet,
            "before macOS 26, the first engine on offer")
    }

    @Test("a live engine nobody picked moves to Nano once Nano is on this Mac")
    @MainActor
    func anUnpickedLiveEngineMovesToNano() throws {
        let runtime = try Self.runtime(choosing: .cohere2)
        runtime.applyLiveEngine(.apple)
        runtime.localModelState = .installed(Self.snapshot([.cohere2, .cohere2Nano]))
        runtime.followRecommendedLiveEngine()
        #expect(runtime.settings.live.engine == .cohere2Nano)
        #expect(!runtime.settings.live.enginePickedInSettings)
    }

    @Test("a live engine the person picked stays, even with Nano on this Mac")
    @MainActor
    func aPickedLiveEngineStays() throws {
        let runtime = try Self.runtime(choosing: .cohere2)
        runtime.pickLiveEngine(.apple)
        runtime.localModelState = .installed(Self.snapshot([.cohere2Nano]))
        runtime.followRecommendedLiveEngine()
        #expect(runtime.settings.live.engine == .apple)
        #expect(runtime.settings.live.enginePickedInSettings)
    }

    @Test("settings saved before the pick was recorded follow the recommendation")
    func olderSettingsAreUnpicked() throws {
        let data = Data(#"{"isEnabled": true, "engine": "apple"}"#.utf8)
        #expect(!(try JSONDecoder().decode(LiveTranscriptSettings.self, from: data)).enginePickedInSettings)
    }

    @Test("an engine other than the default, saved before the pick was recorded, counts as picked")
    func olderSettingsKeepAnEngineThePersonChose() throws {
        let chosen = try #require(LiveTranscriptSettings.engines.first { $0 != LiveTranscriptSettings.preferredEngine })
        let data = Data(#"{"isEnabled": true, "engine": "\#(chosen.rawValue)"}"#.utf8)
        let settings = try JSONDecoder().decode(LiveTranscriptSettings.self, from: data)
        #expect(settings.engine == chosen)
        #expect(settings.enginePickedInSettings)
    }

    @Test("deleting the live engine's model switches live text away from it")
    @MainActor
    func deletingTheLiveEnginesModelSwitchesAwayFromIt() async throws {
        let runtime = try Self.runtime(choosing: .apple)
        runtime.applyLiveEngine(.cohere2Nano)
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        runtime.models = LocalModelManager(applicationSupport: root, required: [])
        await runtime.deleteTranscriptionModel(.cohere2Nano)
        if LiveTranscriptSettings.engines.contains(.apple) {
            #expect(runtime.settings.live.engine == .apple)
        } else {
            #expect(runtime.settings.live.engine == .cohere2Nano, "nothing else to use")
        }
    }
}

/// Downloading, cancelling and deleting an engine from its row, against a
/// fake fetch so no network is involved.
@Suite("Transcription model download")
@MainActor
struct TranscriptionModelDownloadTests {
    /// Writes what `CohereTranscribe2Engine.filesPresent` looks for.
    nonisolated static func writeCohere2Files(into directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: directory.appendingPathComponent("weights.bin"))
        try Data("\(String(repeating: "0", count: 64))  weights.bin\n".utf8)
            .write(to: directory.appendingPathComponent("SHA256SUMS"))
    }

    /// A fetch that waits for `open`, then writes the files or throws.
    final class Gate: @unchecked Sendable {
        let opened = LockedBox(false)
        let started = LockedBox(0)
        var failure: (any Error)?
    }

    private static func runtime(
        choosing model: LocalTranscriptionModel, gate: Gate, installed: [LocalModelUnit] = []
    ) async throws -> (PipitRuntime, LocalModelManager) {
        let root = try TestPaths.makeTemporaryDirectory()
        let locations = LocalModelLocations(applicationSupport: root)
        var receipts: [LocalModelUnit: LocalUnitReceipt] = [:]
        for unit in installed {
            try writeCohere2Files(into: locations.directory(for: unit))
            receipts[unit] = LocalUnitReceipt(
                revision: LocalSpeechStack.revision(for: unit), bytes: 1, installedAt: Date())
        }
        try LocalModelReceiptStore(locations: locations).write(receipts)
        let runtime = PipitRuntime(settingsDirectory: root)
        var settings = runtime.settings
        settings.processing.transcription = .local
        settings.processing.localTranscriptionModel = model
        runtime.update(settings: settings)
        let manager = LocalModelManager(applicationSupport: root, required: [])
        await manager.setUnitFetchOverride { _, directory, _ in
            gate.started.withLock { $0 += 1 }
            while !gate.opened.withLock({ $0 }) {
                // URLSession reports its own cancellation as a URL error, not
                // as `CancellationError`, which is what a Cancel looks like.
                if Task.isCancelled { throw URLError(.cancelled) }
                try? await Task.sleep(for: .milliseconds(5))
            }
            if let failure = gate.failure { throw failure }
            try writeCohere2Files(into: directory)
        }
        runtime.models = manager
        await runtime.refreshLocalModelState()
        return (runtime, manager)
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    @Test("a finished download switches to the model")
    func aFinishedDownloadSwitchesToTheModel() async throws {
        let gate = Gate()
        gate.opened.withLock { $0 = true }
        let (runtime, _) = try await Self.runtime(choosing: .apple, gate: gate)
        await runtime.downloadTranscriptionModel(.cohere2Nano)
        #expect(runtime.settings.processing.localTranscriptionModel == .cohere2Nano)
        #expect(runtime.transcriptionDownloadFailed == nil)
        #expect(runtime.transcriptionDownload == nil)
    }

    @Test("a download from the live list switches live text and leaves the saved transcript's model")
    func aLiveDownloadSwitchesOnlyLiveText() async throws {
        let gate = Gate()
        gate.opened.withLock { $0 = true }
        let (runtime, _) = try await Self.runtime(choosing: .apple, gate: gate)
        runtime.applyLiveEngine(.apple)
        await runtime.downloadTranscriptionModel(.cohere2Nano, for: .liveText)
        #expect(runtime.settings.live.engine == .cohere2Nano)
        #expect(runtime.settings.live.enginePickedInSettings)
        #expect(runtime.settings.processing.localTranscriptionModel == .apple)
        // One copy on disk: the saved transcript's list offers it as a
        // choice without a second download.
        guard case .ready = ProcessingSettingsPane.availability(of: .cohere2Nano, for: .savedTranscript, in: runtime)
        else {
            Issue.record("the model downloaded for live text still asks to be downloaded for transcripts")
            return
        }
    }

    @Test("a download keeps a choice the person made while it ran")
    func aDownloadKeepsAChoiceThePersonMadeWhileItRan() async throws {
        let gate = Gate()
        let (runtime, _) = try await Self.runtime(choosing: .apple, gate: gate, installed: [.cohere2])
        let download = Task { await runtime.downloadTranscriptionModel(.cohere2Nano) }
        try await Self.waitUntil { gate.started.withLock { $0 } == 1 }
        var settings = runtime.settings
        settings.processing.localTranscriptionModel = .cohere2
        runtime.update(settings: settings)
        gate.opened.withLock { $0 = true }
        await download.value
        #expect(runtime.settings.processing.localTranscriptionModel == .cohere2)
    }

    @Test("a download that fails says so and keeps the choice")
    func aDownloadThatFailsSaysSoAndKeepsTheChoice() async throws {
        let gate = Gate()
        gate.failure = URLError(.notConnectedToInternet)
        gate.opened.withLock { $0 = true }
        let (runtime, _) = try await Self.runtime(choosing: .apple, gate: gate)
        await runtime.downloadTranscriptionModel(.cohere2Nano)
        #expect(runtime.transcriptionDownloadFailed == .cohere2Nano)
        #expect(runtime.settings.processing.localTranscriptionModel == .apple)
    }

    @Test("Cancel stops the download without reporting a failure")
    func cancelStopsTheDownloadWithoutReportingAFailure() async throws {
        let gate = Gate()
        let (runtime, manager) = try await Self.runtime(choosing: .apple, gate: gate)
        let download = Task { await runtime.downloadTranscriptionModel(.cohere2Nano) }
        try await Self.waitUntil { gate.started.withLock { $0 } == 1 }
        await runtime.cancelTranscriptionDownload()
        await download.value
        #expect(runtime.transcriptionDownloadFailed == nil)
        #expect(runtime.localModelState.present.bytes(for: .cohere2Nano) == nil)
        if case .failed = await manager.currentState { Issue.record("a cancel published a failure") }
        #expect(runtime.settings.processing.localTranscriptionModel == .apple)
    }

    @Test("launch refetches a model an older build installed, and leaves current ones alone")
    func launchRefetchesAModelAnOlderBuildInstalled() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = LocalModelLocations(applicationSupport: root)
        try Self.writeCohere2Files(into: locations.directory(for: .cohere2Nano))
        try LocalModelReceiptStore(locations: locations).write([
            .cohere2Nano: LocalUnitReceipt(revision: "an-older-build", bytes: 1, installedAt: Date())
        ])
        let fetched = LockedBox<[LocalModelUnit]>([])
        let manager = LocalModelManager(applicationSupport: root, required: [.cohere2Nano])
        await manager.setUnitFetchOverride { unit, directory, _ in
            fetched.withLock { $0.append(unit) }
            try TranscriptionModelDownloadTests.writeCohere2Files(into: directory)
        }
        #expect(try await manager.updateOutdated() == [.cohere2Nano])
        #expect(fetched.withLock { $0 } == [.cohere2Nano])
        if case .installed = await manager.currentState {} else { Issue.record("the refetch left it not installed") }
        #expect(try await manager.updateOutdated().isEmpty, "a current install is not fetched again")
        #expect(fetched.withLock { $0 }.count == 1)
    }

    @Test("an update that fails offline leaves the model it found")
    func anUpdateThatFailsOfflineLeavesTheModelItFound() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = LocalModelLocations(applicationSupport: root)
        let directory = locations.directory(for: .cohere2Nano)
        try Self.writeCohere2Files(into: directory)
        try LocalModelReceiptStore(locations: locations).write([
            .cohere2Nano: LocalUnitReceipt(revision: "an-older-build", bytes: 1, installedAt: Date())
        ])
        let manager = LocalModelManager(applicationSupport: root, required: [.cohere2Nano])
        await manager.setUnitFetchOverride { _, _, _ in throw URLError(.notConnectedToInternet) }
        _ = try? await manager.updateOutdated()
        #expect(CohereTranscribe2Engine.filesPresent(in: directory))
        #expect(await manager.currentState.present.bytes(for: .cohere2Nano) != nil)
        #expect(await manager.currentState.isUsable, "the older copy still runs meetings")
    }

    @Test("Cancel during the step after the download does not report a failure")
    func cancelDuringTheStepAfterTheDownloadDoesNotReportAFailure() async throws {
        let gate = Gate()
        let (runtime, manager) = try await Self.runtime(choosing: .apple, gate: gate)
        // A compile that cannot be interrupted, and fails with an ordinary
        // error once its files are deleted under it.
        await manager.setUnitFetchOverride { _, _, _ in
            gate.started.withLock { $0 += 1 }
            while !gate.opened.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            throw CocoaError(.fileNoSuchFile)
        }
        let download = Task { await runtime.downloadTranscriptionModel(.cohere2Nano) }
        try await Self.waitUntil { gate.started.withLock { $0 } == 1 }
        await runtime.cancelTranscriptionDownload()
        gate.opened.withLock { $0 = true }
        await download.value
        #expect(runtime.transcriptionDownloadFailed == nil)
        if case .failed = await manager.currentState { Issue.record("a cancel published a failure") }
    }

    @Test("installs that waited on the same running install run one after another")
    func installsThatWaitedOnTheSameRunningInstallRunOneAfterAnother() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = LocalModelManager(applicationSupport: root, required: [])
        let gate = Gate()
        let running = LockedBox(0)
        let mostAtOnce = LockedBox(0)
        await manager.setUnitFetchOverride { _, directory, _ in
            let now = running.withLock {
                $0 += 1
                return $0
            }
            mostAtOnce.withLock { $0 = max($0, now) }
            gate.started.withLock { $0 += 1 }
            while !gate.opened.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            try? await Task.sleep(for: .milliseconds(20))
            try TranscriptionModelDownloadTests.writeCohere2Files(into: directory)
            running.withLock { $0 -= 1 }
        }
        let first = Task { try await manager.install(units: [.cohere2Nano]) }
        try await Self.waitUntil { gate.started.withLock { $0 } == 1 }
        // Both wait on the first; when it ends, only one may start.
        let second = Task { try await manager.install(units: [.cohere2]) }
        let third = Task { try await manager.install(units: [.cohere2, .cohere2Nano]) }
        try await Task.sleep(for: .milliseconds(50))
        gate.opened.withLock { $0 = true }
        _ = try await first.value
        _ = try await second.value
        _ = try await third.value
        #expect(mostAtOnce.withLock { $0 } == 1)
    }
}
