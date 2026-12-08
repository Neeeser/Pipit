import AppKit
import Foundation
import PipitCore
import SwiftUI
import Testing

@testable import PipitLocalAI
@testable import PipitServices
@testable import PipitUI

/// The Processing page of Settings, drawn in the window Settings uses, with
/// each engine kind selected and in both appearances.
///
/// Set `PIPIT_RENDER_DIR` to a folder to keep the drawings as PNG files.
@Suite("Processing settings drawing", .tags(.slow))
@MainActor
struct ProcessingSettingsRenderTests {
    @Test("the model rows lay out chosen, installed, downloadable and downloading, in both wordings")
    func modelRowsLayOut() async throws {
        let receipt = LocalUnitReceipt(revision: "test", bytes: 460 * 1_048_576, installedAt: Date())
        let large = LocalUnitReceipt(revision: "test", bytes: 2_175 * 1_048_576, installedAt: Date())
        let present = LocalModelSnapshot(receipts: [
            .diarizer: receipt, .voiceActivity: receipt, .parakeet: receipt, .cohere2: large,
        ])
        let cases: [(String, LocalTranscriptionModel, TranscriptWording, LocalTranscriptionModel?)] = [
            ("parakeet", .parakeet, .verbatim, nil),
            ("cohere-2-cleaned", .cohere2, .clean, nil),
            ("cohere-2-downloading-nano", .cohere2, .verbatim, .cohere2Nano),
        ]
        for (name, choice, wording, downloading) in cases {
            let root = try TestPaths.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runtime = RuntimeFixtures.makeRuntime(root: root)
            runtime.models = nil
            var settings = runtime.settings
            settings.processing.transcription = .local
            settings.processing.localTranscriptionModel = choice
            settings.processing.localTranscriptWording = wording
            runtime.update(settings: settings)
            // The fixture's own manager publishes its state on a task of its
            // own; let that land, then set the state this drawing is about
            // before each drawing in case it lands late.
            try await Task.sleep(for: .milliseconds(100))
            runtime.transcriptionDownload = downloading
            let model = SettingsModel(runtime: runtime, storedKeyLookup: { _ in false })
            model.pane = .processing
            for (look, appearance) in WindowRender.looks {
                runtime.localModelState =
                    downloading == nil
                    ? .installed(present) : .downloading(fraction: 0.41, detail: "", present: present)
                try await WindowRender.render(
                    SettingsView(model: model), size: CGSize(width: 720, height: 640), appearance: appearance,
                    name: "processing-settings-\(name)-\(look)")
            }
        }
    }
}

extension ProcessingSettingsRenderTests {
    @Test("the OpenAI models lay out in the same rows, with a model typed by hand")
    func cloudRowsLayOut() async throws {
        for (name, identifier) in [("openai", "gpt-4o-transcribe-diarize"), ("openai-custom", "gpt-test-model")] {
            let root = try TestPaths.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runtime = RuntimeFixtures.makeRuntime(root: root)
            var settings = runtime.settings
            settings.processing.transcription = .openAI
            settings.models.transcription = identifier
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
