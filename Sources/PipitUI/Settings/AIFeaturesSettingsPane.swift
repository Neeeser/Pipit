import PipitCore
import PipitServices
import SwiftUI

/// Which model writes titles, summaries and notes, and what it writes.
struct AIFeaturesSettingsPane: View {
    let model: SettingsModel
    private var runtime: PipitRuntime { model.runtime }

    var body: some View {
        Form {
            Section("Provider") { ProviderChoice(model: model) }
            Section(model.provider.displayName) { ProviderSettingsRows(model: model) }
            Section("Features") {
                EnrichmentToggles(runtime: runtime)
            }
        }
        .formStyle(.grouped)
        // Reads the keychain, which can block on an authorisation prompt.
        .task { await model.refresh() }
        .task(id: model.provider) { await model.refreshProvider() }
    }
}

/// The OpenAI models that write titles, summaries and notes, then a row for
/// one typed by hand. Shared by Settings and the setup wizard.
struct MetadataModelRows: View {
    let runtime: PipitRuntime

    var body: some View {
        let current = runtime.settings.models.metadataModel(for: .openAI)
        let isPreset = AIModelSettings.metadataChoices.contains(current)
        ForEach(AIModelSettings.metadataChoices, id: \.self) { choice in
            ChoiceRow(
                title: choice, isSelected: current == choice, availability: .ready(),
                select: { choose(choice) })
        }
        ChoiceRow(
            title: "Custom", isSelected: !isPreset, availability: .ready(),
            select: { if isPreset { choose("") } })
        if !isPreset {
            TextField(
                "Model identifier",
                text: Binding(
                    get: { runtime.settings.models.metadataModel(for: .openAI) },
                    set: { newValue in choose(newValue) }
                )
            )
        }
    }

    private func choose(_ identifier: String) {
        var settings = runtime.settings
        settings.models.setMetadataModel(identifier, for: .openAI)
        runtime.update(settings: settings)
    }
}

/// The five switches for what the model writes. Shared by Settings and the setup
/// wizard so both offer the same list.
struct EnrichmentToggles: View {
    let runtime: PipitRuntime

    var body: some View {
        toggle("Generate a title", keyPath: \.generateTitle)
        toggle("Generate a description", keyPath: \.generateDescription)
        toggle("Generate notes", keyPath: \.generateNotes)
        toggle("Generate a summary", keyPath: \.generateSummary)
        toggle("Suggest speaker names", keyPath: \.suggestSpeakers)
    }

    private func toggle(
        _ title: String, keyPath: WritableKeyPath<EnrichmentSettings, Bool>
    ) -> some View {
        Toggle(
            title,
            isOn: Binding(
                get: { runtime.settings.enrichment[keyPath: keyPath] },
                set: { newValue in
                    var settings = runtime.settings
                    settings.enrichment[keyPath: keyPath] = newValue
                    runtime.update(settings: settings)
                }
            ))
    }
}
