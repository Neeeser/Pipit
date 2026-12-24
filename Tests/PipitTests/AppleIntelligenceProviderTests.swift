import Foundation
import FoundationModels
import Testing

@testable import PipitCore
@testable import PipitIntegrations
@testable import PipitServices

/// Apple Intelligence as the provider that writes about a meeting: what it
/// needs, how it is reported, and when a new install starts with it.
@Suite("AppleIntelligenceProvider")
struct AppleIntelligenceProviderTests {
    @Test("Apple Intelligence needs no key, address or model choice")
    func appleIntelligenceNeedsNoKeyAddressOrModelChoice() {
        var settings = AIModelSettings()
        settings.metadataProvider = .appleIntelligence
        #expect(LanguageModelProvider.appleIntelligence.keyRequirement == .none)
        #expect(!LanguageModelProvider.appleIntelligence.choosesContextWindow)
        // A non-empty model is what lets the summary stages run at all.
        #expect(settings.metadata == LanguageModelProvider.appleOnDeviceModel)
        #expect(settings.metadataContextTokens == LanguageModelProvider.appleContextTokens)
    }

    @Test("a diagnostic report names the on-device model and nothing typed")
    func aDiagnosticReportNamesTheOnDeviceModelAndNothingTyped() {
        #expect(
            DiagnosticSnapshot.metadataModel("on-device", provider: .appleIntelligence) == "on-device"
        )
        #expect(DiagnosticSnapshot.metadataModel("CANARY", provider: .appleIntelligence) == "custom")
    }

    @Test("only no settings and no meetings counts as a new install")
    func onlyNoSettingsAndNoMeetingsCountsAsANewInstall() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = root.appendingPathComponent("support", isDirectory: true)
        let meetings = root.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        let store = SettingsStore(directory: settings)
        // The meetings folder not existing yet is the usual new install.
        #expect(PipitRuntime.isNewInstall(store, meetings: meetings))
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        try Data().write(to: meetings.appendingPathComponent(".DS_Store"))
        #expect(PipitRuntime.isNewInstall(store, meetings: meetings))
        // Someone who recorded without ever changing a setting has no file.
        try FileManager.default.createDirectory(
            at: meetings.appendingPathComponent("2026-11-17 Standup", isDirectory: true),
            withIntermediateDirectories: true
        )
        #expect(!PipitRuntime.isNewInstall(store, meetings: meetings))
        try FileManager.default.removeItem(at: meetings)
        try store.save(AppSettings())
        #expect(!PipitRuntime.isNewInstall(store, meetings: meetings))
    }

    @MainActor
    @Test("saved settings keep their provider when the app passes another")
    func savedSettingsKeepTheirProviderWhenTheAppPassesAnother() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var saved = AppSettings()
        saved.models.metadataProvider = .ollama
        try SettingsStore(directory: root).save(saved)
        let runtime = PipitRuntime(settingsDirectory: root, firstLaunchLanguageModel: .appleIntelligence)
        #expect(runtime.settings.models.metadataProvider == .ollama)
    }

    @MainActor
    @Test("without a first-launch provider a new install keeps the stored default")
    func withoutAFirstLaunchProviderANewInstallKeepsTheStoredDefault() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = PipitRuntime(settingsDirectory: root)
        #expect(runtime.settings.models.metadataProvider == AIModelSettings().metadataProvider)
    }

    #if compiler(>=6.4)
        /// The framework throws the macOS 27 errors only to an app linked
        /// against the macOS 27 SDK. The packaged app is, and a test binary is
        /// not, so these are built by hand rather than provoked.
        @Test("the framework's errors read as the failures every provider reports")
        func theFrameworksErrorsReadAsTheFailuresEveryProviderReports() throws {
            guard #available(macOS 27.0, *) else { return }
            let old = LanguageModelSession.GenerationError.Context(debugDescription: "")
            typealias Old = LanguageModelSession.GenerationError
            let cases: [(any Error, LanguageModelFailure)] = [
                (
                    LanguageModelError.contextSizeExceeded(.init(contextSize: 1, tokenCount: 2, debugDescription: "")),
                    .unexpectedResponse
                ),
                (
                    LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "")),
                    .rateLimited(retryAfter: nil)
                ),
                (LanguageModelError.guardrailViolation(.init(debugDescription: "")), .declined),
                (LanguageModelError.refusal(.init(explanation: "", debugDescription: "")), .declined),
                (LanguageModelError.timeout(.init(debugDescription: "")), .unreachable),
                (SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: "")), .unreachable),
                (LanguageModelSession.Error.concurrentRequests, .rateLimited(retryAfter: nil)),
                (
                    PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(debugDescription: "")),
                    .rateLimited(retryAfter: nil)
                ),
                (GeneratedContent.ParsingError(rawContent: "", debugDescription: ""), .unexpectedResponse),
                (Old.exceededContextWindowSize(old), .unexpectedResponse),
                (Old.rateLimited(old), .rateLimited(retryAfter: nil)),
                (Old.assetsUnavailable(old), .unreachable),
                (Old.guardrailViolation(old), .declined),
            ]
            for (error, expected) in cases {
                #expect(AppleIntelligenceClient.failure(of: error) == expected, "\(type(of: error)) \(error)")
            }
            #expect(
                AppleIntelligenceClient.failure(of: CancellationError()) == nil,
                "a quit is not the model's failure"
            )
        }

        @Test("an answer that overran, did not decode or was filtered is asked for again")
        func anAnswerThatOverranDidNotDecodeOrWasFilteredIsAskedForAgain() throws {
            guard #available(macOS 27.0, *) else { return }
            let old = LanguageModelSession.GenerationError.Context(debugDescription: "")
            typealias Old = LanguageModelSession.GenerationError
            let again: [any Error] = [
                LanguageModelError.contextSizeExceeded(.init(contextSize: 1, tokenCount: 2, debugDescription: "")),
                GeneratedContent.ParsingError(rawContent: "", debugDescription: ""),
                LanguageModelError.guardrailViolation(.init(debugDescription: "")),
                Old.exceededContextWindowSize(old), Old.decodingFailure(old), Old.guardrailViolation(old),
            ]
            let once: [any Error] = [
                LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "")),
                LanguageModelError.refusal(.init(explanation: "", debugDescription: "")),
                Old.rateLimited(old), CancellationError(),
            ]
            for error in again { #expect(AppleIntelligenceClient.isWorthAskingAgain(error), "\(error)") }
            for error in once { #expect(!AppleIntelligenceClient.isWorthAskingAgain(error), "\(error)") }
        }

        @Test("an answer that overran in the packaged app is asked for again, up to three times")
        func anAnswerThatOverranInThePackagedAppIsAskedForAgain() async throws {
            guard #available(macOS 27.0, *) else { return }
            let overran = LanguageModelError.contextSizeExceeded(
                .init(contextSize: 1, tokenCount: 2, debugDescription: "")
            )
            var asked = 0
            let answer = try await AppleIntelligenceClient.askingAgain { () -> String? in
                asked += 1
                if asked < 3 { throw overran }
                return "whole"
            }
            #expect(answer == "whole")
            #expect(asked == 3)

            asked = 0
            await #expect(
                throws: ProcessingError.languageModel(provider: "Apple Intelligence", failure: .unexpectedResponse)
            ) {
                try await AppleIntelligenceClient.namingFailures {
                    try await AppleIntelligenceClient.askingAgain { () -> String? in
                        asked += 1
                        throw overran
                    }
                }
            }
            #expect(asked == 3, "a part that never fits is given up on")
        }

        @Test("a quit during a request stays a quit and is not asked again")
        func aQuitDuringARequestStaysAQuit() async throws {
            guard #available(macOS 27.0, *) else { return }
            var asked = 0
            await #expect(throws: CancellationError.self) {
                try await AppleIntelligenceClient.namingFailures {
                    try await AppleIntelligenceClient.askingAgain { () -> String? in
                        asked += 1
                        throw CancellationError()
                    }
                }
            }
            #expect(asked == 1)
        }
    #endif
}
