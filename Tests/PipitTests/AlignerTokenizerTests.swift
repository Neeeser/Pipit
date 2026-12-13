import PipitLocalAI
import Testing

/// The aligner spells a transcript in the CTC model's own vocabulary. The
/// expected identifiers are the output columns of Parakeet CTC 0.6B, from
/// NVIDIA's tokenizer for it. The tokenizer that ships with the model's Core
/// ML conversion spells these words as other tokens, which put aligned words
/// tens of seconds from where they were said.
@Suite("AlignerTokenizer")
struct AlignerTokenizerTests {
    @Test("words are spelled with the CTC model's token identifiers")
    func wordsUseTheModelsTokenIdentifiers() async throws {
        let tokenizer = try await AlignerTokenizer.load()
        #expect(tokenizer.encode("the") == [5])
        #expect(tokenizer.encode("yeah") == [439])
        #expect(tokenizer.encode("uh") == [457])
        #expect(tokenizer.encode("i") == [4])
    }
}
