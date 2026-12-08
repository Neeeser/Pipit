import AppKit
import Foundation
import PipitCore
import PipitIntegrations
import SwiftUI
import Testing

@testable import PipitServices
@testable import PipitUI

/// The pick-one lists outside the Processing page, each drawn through
/// `ChoiceRow`, in both appearances.
///
/// Set `PIPIT_RENDER_DIR` to a folder to keep the drawings as PNG files.
@Suite("Choice row drawing", .tags(.slow))
@MainActor
struct ChoiceRowRenderTests {
    private static func settingsModel(root: URL, _ change: (inout AppSettings) -> Void = { _ in }) -> SettingsModel {
        let runtime = RuntimeFixtures.makeRuntime(root: root)
        var settings = runtime.settings
        change(&settings)
        runtime.update(settings: settings)
        return SettingsModel(runtime: runtime, storedKeyLookup: { _ in false })
    }

    private static func draw(_ view: some View, size: CGSize, name: String) async throws {
        for (look, appearance) in WindowRender.looks {
            try await WindowRender.render(view, size: size, appearance: appearance, name: "\(name)-\(look)")
        }
    }

    @Test("AI Features lists its providers and the OpenAI models in rows")
    func aiFeaturesLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = Self.settingsModel(root: root) { settings in
            settings.models.metadataProvider = .openAI
            settings.models.setMetadataModel(AIModelSettings.metadataChoices[0], for: .openAI)
        }
        model.pane = .aiFeatures
        try await Self.draw(SettingsView(model: model), size: CGSize(width: 720, height: 1_000), name: "ai-features")
    }

    @Test("Ollama's installed models are rows with their size")
    func ollamaModelsLayOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = Self.settingsModel(root: root) { settings in
            settings.models.metadataProvider = .ollama
            settings.models.metadata = "example-model:8b"
        }
        model.ollamaStatus = .running(models: [
            OllamaModel(
                name: "example-model:8b", sizeBytes: 4_900_000_000, parameterSize: "8.0B", quantization: "Q4_K_M"),
            OllamaModel(name: "other-model:3b", sizeBytes: 2_000_000_000, parameterSize: "3.2B"),
        ])
        try await Self.draw(
            Form { OllamaRows(model: model) }.formStyle(.grouped), size: CGSize(width: 560, height: 420),
            name: "ollama-models")
    }

    @Test("a long model list's search popover uses the same rows")
    func modelSearchListLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = Self.settingsModel(root: root) { settings in
            settings.models.metadataProvider = .openRouter
            settings.models.metadata = "example/model-a"
        }
        model.modelList = [
            LanguageModelOption(id: "example/model-a", name: "Model A", contextTokens: 128_000),
            // Long names and a price, as a real catalogue has.
            LanguageModelOption(
                id: "example-vendor/an-unusually-long-model-identifier-8b-instruct",
                name: "Example Vendor: An Unusually Long Model Name 8B Instruct", contextTokens: 131_072,
                promptPrice: 0.15, completionPrice: 0.6),
            LanguageModelOption(
                id: "example/model-free", name: "Model Free", contextTokens: 32_000, promptPrice: 0, completionPrice: 0),
        ]
        model.modelListState = .loaded
        try await Self.draw(ModelSearchList(model: model), size: CGSize(width: 460, height: 380), name: "model-search")
    }

    @Test("a model typed by hand shows its field under the Custom row")
    func customModelLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = Self.settingsModel(root: root) { settings in
            settings.models.metadataProvider = .openAI
            settings.models.setMetadataModel("example-model", for: .openAI)
        }
        model.pane = .aiFeatures
        try await Self.draw(
            SettingsView(model: model), size: CGSize(width: 720, height: 1_000), name: "ai-features-custom")
    }

    @Test("setup's AI Features step lists the OpenAI models in rows")
    func setupAIFeaturesLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let runtime = PipitRuntime(settingsDirectory: root)
        var settings = runtime.settings
        settings.models.metadataProvider = .openAI
        runtime.update(settings: settings)
        let model = SetupModel(runtime: runtime, install: { _, _ in })
        try await Self.draw(
            AIFeaturesStep(model: model).padding(24), size: CGSize(width: 560, height: 760), name: "setup-ai-features")
    }

    @Test("Folders lists how far suggestions reach in rows")
    func foldersLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = Self.settingsModel(root: root)
        model.pane = .folders
        try await Self.draw(SettingsView(model: model), size: CGSize(width: 720, height: 640), name: "folders")
        let off = Self.settingsModel(root: root) { $0.enrichment.suggestFolders = false }
        off.pane = .folders
        try await Self.draw(SettingsView(model: off), size: CGSize(width: 720, height: 640), name: "folders-off")
    }

    @Test("Recording lists the live transcript engines in rows, on and off")
    func recordingEnginesLayOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, isOn) in [("recording", true), ("recording-live-off", false)] {
            let model = Self.settingsModel(root: root) { $0.live.isEnabled = isOn }
            model.pane = .recording
            try await Self.draw(SettingsView(model: model), size: CGSize(width: 720, height: 900), name: name)
        }
    }

    @Test("setup's transcription step lists where it runs in rows")
    func setupBackendLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = SetupModel(runtime: PipitRuntime(settingsDirectory: root), install: { _, _ in })
        try await Self.draw(
            BackendStep(model: model).padding(24), size: CGSize(width: 560, height: 320), name: "setup-backend")
    }
}
