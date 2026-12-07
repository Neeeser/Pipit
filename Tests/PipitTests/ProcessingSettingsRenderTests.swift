import AppKit
import Foundation
import PipitCore
import SwiftUI
import Testing

@testable import PipitUI

/// The Processing page of Settings, drawn in the window Settings uses, with
/// each engine kind selected and in both appearances.
///
/// Set `PIPIT_RENDER_DIR` to a folder to keep the drawings as PNG files.
@Suite("Processing settings drawing")
@MainActor
struct ProcessingSettingsRenderTests {
    @Test("the engine picker lays out with Parakeet and with a Cohere model chosen")
    func pickerLaysOut() async throws {
        for (name, choice) in [("parakeet", LocalTranscriptionModel.parakeet), ("cohere-2-nano", .cohere2Nano)] {
            let root = try TestPaths.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runtime = RuntimeFixtures.makeRuntime(root: root)
            var settings = runtime.settings
            settings.processing.transcription = .local
            settings.processing.localTranscriptionModel = choice
            runtime.update(settings: settings)
            let model = SettingsModel(runtime: runtime, storedKeyLookup: { _ in false })
            model.pane = .processing
            for (look, appearance) in WindowRender.looks {
                try await WindowRender.render(
                    SettingsView(model: model), size: CGSize(width: 720, height: 640), appearance: appearance,
                    name: "processing-settings-\(name)-\(look)")
            }
        }
    }
}
