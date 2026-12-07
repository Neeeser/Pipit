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
    @Test("the engine picker lays out with Parakeet and with a Cohere model chosen, in both wordings")
    func pickerLaysOut() async throws {
        let cases: [(String, LocalTranscriptionModel, TranscriptWording)] = [
            ("parakeet", .parakeet, .verbatim), ("cohere-2-nano", .cohere2Nano, .verbatim),
            ("cohere-2-nano-cleaned", .cohere2Nano, .clean),
        ]
        for (name, choice, wording) in cases {
            let root = try TestPaths.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runtime = RuntimeFixtures.makeRuntime(root: root)
            var settings = runtime.settings
            settings.processing.transcription = .local
            settings.processing.localTranscriptionModel = choice
            settings.processing.localTranscriptWording = wording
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

@Suite("Transcript wording example")
struct TranscriptWordingExampleTests {
    @Test("the cleaned-up example is the word-for-word one without the hesitations and repeats")
    func examplesDifferOnlyByWhatCleaningDrops() {
        let words = { (text: String) in
            text.lowercased().split { !$0.isLetter }.map(String.init)
        }
        let verbatim = words(ProcessingSettingsPane.wordingExample(.verbatim))
        let clean = words(ProcessingSettingsPane.wordingExample(.clean))
        #expect(verbatim.filter { !["um", "uh"].contains($0) }.count == clean.count + 1)
        #expect(Set(clean).isSubset(of: Set(verbatim)))
    }
}
