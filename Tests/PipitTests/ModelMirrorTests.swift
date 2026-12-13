import FluidAudio
import Foundation
import PipitCore
import PipitLocalAI
import Testing

/// Pipit downloads its default FluidAudio models from its own copies, and the
/// record the weekly upstream check reads names the same copies.
@Suite("ModelMirrors")
struct ModelMirrorTests {
    @Test("a model manager sends FluidAudio downloads to Pipit's copies")
    func aModelManagerSendsDownloadsToPipitsCopies() throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        _ = LocalModelManager(applicationSupport: support)

        for (upstream, copy) in LocalSpeechStack.modelMirrors {
            let url = try ModelRegistry.resolveModel(upstream, "config.json")
            #expect(url.path.hasPrefix("/\(copy)/resolve/main/"), "\(upstream) resolves to \(url)")
        }
        // A model with no copy still comes from its own repository.
        let unmirrored = try ModelRegistry.resolveModel(Repo.canary1bV2.remotePath, "config.json")
        #expect(unmirrored.path.hasPrefix("/FluidInference/"))
    }

    @Test("the upstream record lists every copy Pipit downloads from")
    func theUpstreamRecordListsEveryCopy() throws {
        struct Record: Decodable {
            struct Model: Decodable {
                var upstream: String
                var copy: String
            }
            var models: [Model]
        }
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/model-mirrors.json")
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        let recorded = Set(record.models.map(\.copy))

        for copy in LocalSpeechStack.modelMirrors.values {
            #expect(recorded.contains(copy), "\(copy) is missing from model-mirrors.json")
        }
        #expect(recorded.contains(LocalSpeechStack.cohere2Repository))
        #expect(recorded.contains(LocalSpeechStack.cohere2NanoRepository))
    }
}
