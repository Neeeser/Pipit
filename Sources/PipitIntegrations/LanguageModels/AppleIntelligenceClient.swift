import Foundation
// Internal, so the framework's conformances on standard types stay out of
// every module that imports this one. Visible there, they slowed type checking
// in unrelated SwiftUI views until an older compiler gave up.
internal import FoundationModels
import PipitCore

/// Whether Apple's on-device model can be used on this Mac, and if not, why.
///
/// Asked without an availability check of its own, so the provider list,
/// Settings and the first-launch default can all ask on any macOS.
public enum AppleIntelligenceAvailability: Sendable, Hashable {
    case available
    /// Built with an SDK older than macOS 27's, so the client is not in it.
    case notInThisBuild
    case needsNewerMacOS
    case deviceNotEligible
    case notEnabled
    case modelNotReady

    public static var current: AppleIntelligenceAvailability {
        #if compiler(>=6.4)
            guard #available(macOS 27.0, *) else { return .needsNewerMacOS }
            switch SystemLanguageModel.default.availability {
            case .available: return .available
            case .unavailable(.deviceNotEligible): return .deviceNotEligible
            case .unavailable(.appleIntelligenceNotEnabled): return .notEnabled
            case .unavailable(.modelNotReady): return .modelNotReady
            @unknown default: return .modelNotReady
            }
        #else
            return .notInThisBuild
        #endif
    }

    /// Whether this Mac will never run it, so it is not worth offering.
    public var isPermanent: Bool {
        switch self {
        case .notInThisBuild, .needsNewerMacOS, .deviceNotEligible: true
        case .available, .notEnabled, .modelNotReady: false
        }
    }
}

// The macOS 27 SDK's types are needed to compile the client, the same way the
// SpeechAnalyzer engine needs the macOS 26 SDK. Swift 6.4 arrived with that
// SDK, so an older toolchain builds the app without Apple Intelligence.
#if compiler(>=6.4)

    /// Writes about a meeting with Apple's Foundation Models: the model on this Mac,
    /// or Apple's server model through Private Cloud Compute.
    ///
    /// The on-device window is small (8,192 tokens on macOS 27), so the app wraps
    /// this in `ChunkedLanguageModel` with `LanguageModelProvider.appleContextTokens`.
    /// Each request opens a new session, because a session keeps its transcript and
    /// a second request in the same one would carry the first meeting part along
    /// with it. macOS 27 is the floor because reading Pipit's JSON schemas into a
    /// `GenerationSchema` and the Private Cloud Compute model both arrived there.
    @available(macOS 27.0, *)
    public struct AppleIntelligenceClient: LanguageModelBackend, StructuredLanguageModel {
        public enum Model: String, Sendable {
            case onDevice = "on-device"
            case privateCloud = "private-cloud"
        }

        private let model: Model

        public init(model: Model) {
            self.model = model
        }

        private func languageModel() -> any LanguageModel {
            switch model {
            case .onDevice: SystemLanguageModel.default
            case .privateCloud: PrivateCloudComputeLanguageModel()
            }
        }

        public func isConfigured() async -> Bool {
            switch model {
            case .onDevice: SystemLanguageModel.default.isAvailable
            case .privateCloud: PrivateCloudComputeLanguageModel().isAvailable
            }
        }

        public func verifyCredentials(model: String) async throws {
            guard await isConfigured() else { throw Self.failure(.unreachable) }
        }

        public func resolveSpeakers(
            _ request: SpeakerResolutionRequest, model: String
        ) async throws -> [SpeakerSuggestion] {
            let prompt = LanguageModelPrompts.speakerResolution(request)
            let object = try await answer(to: prompt)
            return LanguageModelPrompts.speakerSuggestions(from: object, labels: request.labels) ?? []
        }

        public func enrich(_ request: EnrichmentRequest, model: String) async throws -> MeetingEnrichment {
            guard let prompt = LanguageModelPrompts.enrichment(request) else { return MeetingEnrichment() }
            let object = try await answer(to: prompt)
            return LanguageModelPrompts.enrichment(from: object, for: request)
        }

        public func structuredAnswer(_ prompt: LanguageModelPrompt, model: String) async throws -> Data {
            try JSONSerialization.data(withJSONObject: try await answer(to: prompt))
        }

        /// Guided generation holds the model to the schema while it writes, which a
        /// small model needs to return valid JSON. A schema the framework cannot
        /// read falls back to asking for JSON in words.
        ///
        /// About one meeting in five in the benchmark had a part whose answer ran
        /// past the 8,192-token window, and the safety filter also judges the
        /// answer. A fresh session samples differently, so asking again usually
        /// brings an overrun part back whole, and sometimes a filtered one. Only
        /// the part that failed is asked again, not the meeting. A rate limit
        /// would answer the same way.
        private func answer(to prompt: LanguageModelPrompt) async throws -> [String: Any] {
            try await Self.namingFailures { try await guidedAnswer(to: prompt) }
        }

        private func guidedAnswer(to prompt: LanguageModelPrompt) async throws -> [String: Any] {
            if let schema = try? Self.generationSchema(prompt.schema) {
                let object = try await Self.askingAgain {
                    let session = LanguageModelSession(model: languageModel(), instructions: prompt.instructions)
                    let response = try await session.respond(to: prompt.userContent, schema: schema)
                    return ModelJSON.object(from: response.content.jsonString)
                }
                if let object { return object }
            }
            let fallback = LanguageModelSession(
                model: languageModel(),
                instructions: prompt.instructions
                    + "\n\nReply with only a JSON object that matches this JSON Schema. "
                    + "Add no other text and no code fence.\n\(ChatCompletionsClient.schemaText(prompt.schema))"
            )
            let text = try await fallback.respond(to: prompt.userContent).content
            guard let object = ModelJSON.object(from: text) else { throw Self.failure(.unexpectedResponse) }
            return object
        }

        /// Makes the same request until an answer comes back whole, at most
        /// `attempts` times. Nil when the last answer held no JSON object.
        static func askingAgain<Answer>(_ ask: () async throws -> Answer?) async throws -> Answer? {
            for attempt in 1...attempts {
                do {
                    if let answer = try await ask() { return answer }
                } catch let error where attempt < attempts && isWorthAskingAgain(error) {
                    let code = DiagnosticCode(describing: error).rawValue
                    Log.processing.info("apple model asked again after \(code, privacy: .public)")
                }
            }
            return nil
        }

        /// Runs a request and throws the framework's errors as `ProcessingError`.
        static func namingFailures<Answer>(_ request: () async throws -> Answer) async throws -> Answer {
            do {
                return try await request()
            } catch {
                guard let failure = failure(of: error) else { throw error }
                throw Self.failure(failure)
            }
        }

        /// The framework's errors in the terms every provider's failures use, so a
        /// meeting says what went wrong and whether a retry would help. Nil for
        /// an error that is not the framework's.
        ///
        /// macOS 27 replaced `GenerationError` with several types, and the framework
        /// picks which to throw from the SDK the running program was linked
        /// against. `bundle-app.sh` records the macOS 27 SDK in the app, while a
        /// test or tool binary from the same build records the deployment target,
        /// so the app gets the new types and they get the old one.
        static func failure(of error: any Error) -> LanguageModelFailure? {
            switch error {
            case let error as LanguageModelError:
                switch error {
                case .rateLimited(let limit):
                    .rateLimited(retryAfter: limit.resetDate.map { max($0.timeIntervalSinceNow, 0) })
                case .timeout: .unreachable
                case .guardrailViolation, .refusal: .declined
                default: .unexpectedResponse
                }
            case is SystemLanguageModel.Error: .unreachable
            case let error as PrivateCloudComputeLanguageModel.Error:
                switch error {
                case .quotaLimitReached(let limit):
                    .rateLimited(retryAfter: limit.resetDate.map { max($0.timeIntervalSinceNow, 0) })
                default: .unreachable
                }
            case is LanguageModelSession.Error: .rateLimited(retryAfter: nil)
            case is GeneratedContent.ParsingError: .unexpectedResponse
            case let error as LanguageModelSession.GenerationError:
                switch error {
                case .assetsUnavailable: .unreachable
                case .rateLimited, .concurrentRequests: .rateLimited(retryAfter: nil)
                case .guardrailViolation, .refusal: .declined
                default: .unexpectedResponse
                }
            default: nil
            }
        }

        /// Whether another answer to the same request could come back whole: the
        /// last one ran past the window, did not decode, or was stopped by the
        /// safety filter, which has let the same request through a second time.
        static func isWorthAskingAgain(_ error: any Error) -> Bool {
            switch error {
            case LanguageModelError.contextSizeExceeded, LanguageModelError.guardrailViolation,
                is GeneratedContent.ParsingError,
                LanguageModelSession.GenerationError.exceededContextWindowSize,
                LanguageModelSession.GenerationError.guardrailViolation,
                LanguageModelSession.GenerationError.decodingFailure:
                true
            default: false
            }
        }

        private static func failure(_ failure: LanguageModelFailure) -> ProcessingError {
            .languageModel(provider: LanguageModelProvider.appleIntelligence.displayName, failure: failure)
        }

        static let attempts = 3

        static func generationSchema(_ schema: [String: Any]) throws -> GenerationSchema {
            let data = try RequestJSON.data(schema)
            return try JSONDecoder().decode(GenerationSchema.self, from: data)
        }
    }
#endif
