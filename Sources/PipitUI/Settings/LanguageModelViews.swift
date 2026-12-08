import PipitCore
import PipitIntegrations
import PipitServices
import SwiftUI

/// The providers, one choice. Ollama says when it is running, so a person who
/// has it finds that out without opening it.
struct ProviderChoice: View {
    let model: SettingsModel

    var body: some View {
        ForEach(offered) { provider in
            ChoiceRow(
                title: provider.displayName, caption: provider.blurb, isSelected: model.provider == provider,
                availability: .ready(detail: provider == .ollama && model.ollamaIsRunning ? "Found" : nil),
                detailTint: .green,
                select: { model.selectProvider(provider) })
        }
    }

    /// Apple Intelligence is left out on a Mac that can never run it, unless
    /// it is already chosen, so the choice stays visible to change.
    private var offered: [LanguageModelProvider] {
        guard AppleIntelligenceAvailability.current.isPermanent, model.provider != .appleIntelligence
        else { return LanguageModelProvider.allCases }
        return LanguageModelProvider.allCases.filter { $0 != .appleIntelligence }
    }
}

/// What the chosen provider needs: a key, an address, a model.
struct ProviderSettingsRows: View {
    let model: SettingsModel

    var body: some View {
        switch model.provider {
        case .appleIntelligence:
            AppleIntelligenceRows()
        case .openAI:
            ProviderKeyRows(model: model)
            Text("Model").foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            MetadataModelRows(runtime: model.runtime)
        case .openRouter:
            ProviderKeyRows(model: model)
            LabeledContent("Model") { ModelListPicker(model: model) }
        case .ollama:
            OllamaRows(model: model)
        case .custom:
            CustomEndpointRows(model: model)
        }
        if model.runtime.settings.models.metadata.isEmpty, model.provider != .ollama || model.ollamaIsRunning {
            Text("Choose a model")
                .font(.caption).foregroundStyle(.orange)
        }
    }
}

/// The key field and the buttons that go with it, for any provider that takes
/// one.
struct ProviderKeyRows: View {
    let model: SettingsModel

    private var needsKey: Bool { model.provider.keyRequirement == .required }

    /// OpenRouter lists its models to anyone, so only a request for a model
    /// shows whether the key works.
    private var needsModelToTest: Bool {
        model.provider == .openRouter && model.runtime.settings.models.metadata.isEmpty
    }

    var body: some View {
        SecureField("API key", text: model.text(\.apiKey), prompt: Text(model.provider.keyPlaceholder))
        // The result on the left and the buttons on the right of the row,
        // as System Settings places the actions on a field.
        HStack {
            testStatus
            Spacer()
            Button("Remove") { model.removeKey() }.disabled(!model.hasStoredKey)
            Button("Test Connection") { Task { await model.testConnection() } }
                .disabled((needsKey && !model.hasStoredKey && model.apiKey.isEmpty) || needsModelToTest)
            Button("Save") { model.saveKey() }.disabled(model.apiKey.isEmpty)
        }
    }

    @ViewBuilder
    private var testStatus: some View {
        switch model.testState {
        case .idle: EmptyView()
        case .testing: ProgressView().controlSize(.small)
        case .success:
            Label(
                model.provider == .openAI ? "The key works" : "Connected",
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green).font(.caption)
        case .failure(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red).font(.caption)
        }
    }
}

/// A model chosen from what the server lists, with a search box for the
/// lists that run to hundreds. Falls back to a field to type into when the
/// server lists nothing.
struct ModelListPicker: View {
    let model: SettingsModel

    private var current: String { model.runtime.settings.models.metadata }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if model.typesModelName || (model.modelListState != .loaded && model.modelListState != .loading) {
                TextField("Model", text: model.binding(\.models.metadata), prompt: Text("model identifier"))
                    .labelsHidden()
                    .frame(width: 280)
            } else if model.modelListState == .loading {
                ProgressView().controlSize(.small)
            } else {
                chooser
            }
            if model.modelListState == .loaded {
                Button(model.typesModelName ? "Choose from the list" : "Type a model name") {
                    model.typesModelName.toggle()
                }
                .buttonStyle(.link).font(.caption)
            }
            if let detail = Self.detail(of: current, in: model.modelList) {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var chooser: some View {
        Button {
            model.isChoosingModel = true
        } label: {
            HStack {
                Text(current.isEmpty ? "Choose a model" : current)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .frame(width: 280)
        }
        .popover(
            isPresented: Binding(get: { model.isChoosingModel }, set: { newValue in model.isChoosingModel = newValue }),
            arrowEdge: .bottom
        ) {
            ModelSearchList(model: model)
        }
    }

    /// What the server says about the chosen model: its window and its price.
    static func detail(of id: String, in options: [LanguageModelOption]) -> String? {
        guard let option = options.first(where: { $0.id == id }) else { return nil }
        var parts: [String] = []
        if let tokens = option.contextTokens {
            parts.append("\(ContextWindow.publishedLabel(tokens)) context")
        }
        if let price = ModelSearchList.price(of: option) { parts.append(price) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The popover behind `ModelListPicker`.
struct ModelSearchList: View {
    let model: SettingsModel

    var body: some View {
        let options = model.visibleModels
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                TextField("Search", text: model.text(\.modelSearch))
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("\(options.count) of \(model.modelList.count) models")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.modelList.contains(where: { $0.isFree }) {
                        Toggle(
                            "Free only",
                            isOn: Binding(
                                get: { model.showsFreeModelsOnly },
                                set: { newValue in model.showsFreeModelsOnly = newValue }
                            )
                        )
                        .toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(options) { option in row(option) }
                }
            }
        }
        .frame(width: 460, height: 380)
    }

    private func row(_ option: LanguageModelOption) -> some View {
        let context = option.contextTokens.map { "\(ContextWindow.publishedLabel($0)) context" }
        return ChoiceRow(
            // The context window first: the end of an id, such as ":free",
            // is what tells variants apart, and truncation keeps it.
            title: option.name, caption: [context, option.id].compactMap { $0 }.joined(separator: " · "),
            isSelected: option.id == model.runtime.settings.models.metadata,
            availability: .ready(detail: Self.price(of: option)),
            detailTint: option.isFree ? .green : .secondary,
            insets: EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12),
            select: {
                model.chooseOption(option)
                model.isChoosingModel = false
            }
        )
    }

    /// "Free", or the price in and out per million tokens.
    static func price(of option: LanguageModelOption) -> String? {
        if option.isFree { return "Free" }
        guard let prompt = option.promptPrice, let completion = option.completionPrice else { return nil }
        return "\(dollars(prompt)) in, \(dollars(completion)) out per million tokens"
    }

    private static func dollars(_ amount: Double) -> String {
        var text = String(format: "%.3f", amount)
        // Cents, unless the price needs the third digit.
        if text.hasSuffix("0") { text.removeLast() }
        return "$\(text)"
    }
}

/// Whether Apple Intelligence can write summaries on this Mac, and what to do
/// when it cannot. There is no key, address or model to choose.
struct AppleIntelligenceRows: View {
    private let availability = AppleIntelligenceAvailability.current

    var body: some View {
        switch availability {
        case .available:
            Label("Ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.caption)
        case .notInThisBuild:
            unavailable("This version of Pipit cannot use Apple Intelligence")
        case .needsNewerMacOS:
            unavailable("Needs macOS 27 or later")
        case .deviceNotEligible:
            unavailable("This Mac does not support Apple Intelligence")
        case .notEnabled:
            unavailable("Turn on Apple Intelligence in System Settings")
        case .modelNotReady:
            unavailable("Apple Intelligence is still downloading")
        }
    }

    private func unavailable(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .foregroundStyle(.orange).font(.caption)
    }
}

/// Ollama on this Mac: whether it is there, and which of its models to use.
struct OllamaRows: View {
    let model: SettingsModel

    private static let downloadURL = URL(string: "https://ollama.com/download")

    var body: some View {
        if let status = model.ollamaStatus {
            switch status {
            case .notInstalled:
                statusRow("Ollama not installed", color: .secondary) {
                    if let url = Self.downloadURL { Link("Get Ollama", destination: url) }
                    checkAgain
                }
            case .installedNotRunning:
                statusRow("Ollama not running", color: .orange) {
                    if model.canOpenOllama { Button("Open Ollama") { model.openOllama() } }
                    checkAgain
                }
            case .running(let models):
                statusRow("Ollama running", color: .green) { checkAgain }
                modelChoice(models)
                ContextWindowRow(model: model)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Looking for Ollama…")
            }
        }
    }

    private var checkAgain: some View {
        Button("Check Again") { Task { await model.probeOllama() } }
    }

    private func statusRow<Actions: View>(
        _ title: String, color: Color, @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
            Spacer()
            actions()
        }
    }

    @ViewBuilder
    private func modelChoice(_ models: [OllamaModel]) -> some View {
        if models.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("No models installed").fontWeight(.medium)
                Text("Run this in Terminal, then check again:")
                    .font(.caption).foregroundStyle(.secondary)
                Text("ollama pull llama3.1:8b")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        } else {
            Text("Model").foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            ForEach(models) { installed in
                ChoiceRow(
                    title: installed.name, caption: Self.caption(of: installed),
                    isSelected: model.runtime.settings.models.metadata == installed.name,
                    availability: .ready(
                        detail: installed.sizeBytes > 0
                            ? ByteCountFormatter.string(fromByteCount: installed.sizeBytes, countStyle: .file) : nil),
                    select: { model.chooseModel(installed.name) })
            }
        }
    }

    private static func caption(of installed: OllamaModel) -> String? {
        let parts = [installed.parameterSize.map { "\($0) parameters" }, installed.quantization].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// An address the person typed, for a server this app has no preset for.
struct CustomEndpointRows: View {
    let model: SettingsModel

    var body: some View {
        TextField(
            "Server address", text: model.binding(\.models.customEndpoint),
            prompt: Text("http://localhost:1234/v1")
        )
        .onSubmit { Task { await model.loadModelList() } }
        ProviderKeyRows(model: model)
        modelRows
        ContextWindowRow(model: model)
    }

    @ViewBuilder
    private var modelRows: some View {
        if model.modelListState == .loaded, !model.typesModelName, model.modelList.count <= 6 {
            Text("Model").foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            ForEach(model.modelList) { option in
                ChoiceRow(
                    title: option.id, isSelected: model.runtime.settings.models.metadata == option.id,
                    availability: .ready(), select: { model.chooseModel(option.id) })
            }
            Button("Type a model name instead") { model.typesModelName = true }
                .buttonStyle(.link).font(.caption)
        } else {
            LabeledContent("Model") { ModelListPicker(model: model) }
        }
    }
}

/// How much of a transcript one request can carry, and so how long a meeting
/// is read in one piece. Longer ones are read in parts.
struct ContextWindowRow: View {
    let model: SettingsModel

    var body: some View {
        let sizes = model.contextSizes
        let current = ContextWindow.nearest(model.contextTokens, in: sizes)
        let index = sizes.firstIndex(of: current) ?? 0
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Context window")
                Spacer()
                Text("\(ContextWindow.label(current)) tokens").fontWeight(.semibold)
            }
            Slider(
                value: Binding(
                    get: { Double(index) },
                    set: { newValue in
                        let chosen = min(max(Int(newValue.rounded()), 0), sizes.count - 1)
                        model.setContext(sizes[chosen])
                    }
                ),
                in: 0...Double(max(sizes.count - 1, 1)),
                step: 1
            ) {
                EmptyView()
            } minimumValueLabel: {
                Text(ContextWindow.label(sizes.first ?? current)).font(.caption)
            } maximumValueLabel: {
                Text(ContextWindow.label(sizes.last ?? current)).font(.caption)
            }
            .disabled(sizes.count < 2)
            Text("Fits \(ContextWindow.fitDescription(context: current)) of meeting")
                .font(.caption).foregroundStyle(.secondary)
            if model.provider == .custom {
                Text("Match the server's setting")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
