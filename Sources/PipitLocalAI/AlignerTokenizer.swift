import FluidAudio
import Foundation

/// The tokenizer the forced aligner spells a transcript with.
///
/// The Core ML conversion of Parakeet CTC 0.6B that FluidAudio downloads,
/// `FluidInference/parakeet-ctc-0.6b-coreml`, carries a `tokenizer.json` and
/// `vocab.json` from another model: 1,002 of its 1,024 token identifiers name
/// a different piece than the model's output columns do. Spelled with it, a
/// transcript asks the alignment for tokens the model is not emitting, so the
/// path follows little more than where there is speech and on five-minute
/// pieces slides by tens of seconds. Pipit ships NVIDIA's tokenizer for the
/// model instead and never reads the downloaded one.
///
/// The file is `tokenizer.json` from `nvidia/parakeet-ctc-0.6b` (CC BY 4.0),
/// with its merges rewritten from pairs to the `"a b"` strings FluidAudio's
/// parser reads. `scripts/make-aligner-tokenizer.py` makes it, and the
/// folder's `NOTICE.md` carries the attribution the license asks for.
public enum AlignerTokenizer {
    static let directory = "AlignerTokenizer"

    public enum TokenizerError: Error, Equatable {
        case missing
    }

    /// Where `tokenizer.json` is.
    ///
    /// In the app, `scripts/bundle-app.sh` copies the folder into the
    /// application bundle's Resources. Under `swift test` and `swift run` it is
    /// in this module's resource bundle, and an Xcode build puts that bundle
    /// inside the app, where the module accessor finds it.
    public static func tokenizerDirectory() throws -> URL {
        if let url = Bundle.main.url(forResource: directory, withExtension: nil) {
            return url
        }
        guard let url = Bundle.module.url(forResource: directory, withExtension: nil) else {
            throw TokenizerError.missing
        }
        return url
    }

    public static func load() async throws -> CtcTokenizer {
        try await CtcTokenizer.load(from: tokenizerDirectory())
    }
}
