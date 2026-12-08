import Foundation

/// The byte-fallback BPE tokenizer in a Cohere Transcribe 2 build's
/// `tokenizer.json`, as far as transcription needs it: token ids to text, and
/// a short normalised word to pieces for the word timing aligner.
///
/// The file's normaliser also applies a precompiled character map. The aligner
/// only encodes text it has already put through NFKC and case folding, which
/// covers what that map does for it, so the map is not applied.
struct CohereTranscribe2Tokenizer: Sendable {
    static let wordStart = "\u{2581}"

    private let pieces: [String]
    private let ids: [String: Int]
    private let ranks: [String: Int]
    private let special: Set<Int>

    init(data: Data) throws {
        struct File: Decodable {
            struct Model: Decodable {
                var vocab: [String: Int]
                var merges: [[String]]
            }

            struct Added: Decodable {
                var id: Int
                var content: String
                var special: Bool
            }

            var model: Model
            var addedTokens: [Added]

            enum CodingKeys: String, CodingKey {
                case model
                case addedTokens = "added_tokens"
            }
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        var pieces = [String](repeating: "", count: (file.model.vocab.values.max() ?? -1) + 1)
        for (piece, id) in file.model.vocab { pieces[id] = piece }
        var ids = file.model.vocab
        for added in file.addedTokens {
            if added.id >= pieces.count { pieces += [String](repeating: "", count: added.id - pieces.count + 1) }
            pieces[added.id] = added.content
            ids[added.content] = added.id
        }
        var ranks: [String: Int] = [:]
        for (rank, pair) in file.model.merges.enumerated() where pair.count == 2 {
            ranks[pair[0] + " " + pair[1]] = rank
        }
        self.pieces = pieces
        self.ids = ids
        self.ranks = ranks
        special = Set(file.addedTokens.filter(\.special).map(\.id))
    }

    init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    func piece(_ id: Int) -> String { id >= 0 && id < pieces.count ? pieces[id] : "" }

    func isSpecial(_ id: Int) -> Bool { special.contains(id) }

    /// Text for token ids, special tokens left out: word-start marks become
    /// spaces, byte pieces become the bytes they stand for, and the one space
    /// the first word starts with is removed.
    func decode(_ tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        for token in tokens where !isSpecial(token) {
            let piece = self.piece(token)
            if let byte = Self.byteValue(piece) {
                bytes.append(byte)
            } else {
                bytes += Array(piece.replacingOccurrences(of: Self.wordStart, with: " ").utf8)
            }
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix(" ") { text.removeFirst() }
        return text
    }

    /// Pieces for already-normalised text, the way the tokenizer encodes it:
    /// a word-start mark in front and for every space, then merges in rank
    /// order, and any character outside the vocabulary as its UTF-8 bytes.
    func encode(_ text: String) -> [String] {
        let marked = Self.wordStart + text.replacingOccurrences(of: " ", with: Self.wordStart)
        // Code points, not grapheme clusters: the vocabulary is built on them.
        var symbols = marked.unicodeScalars.map { String($0) }
        while symbols.count > 1 {
            var best: (rank: Int, index: Int)?
            for index in 0..<(symbols.count - 1) {
                if let rank = ranks[symbols[index] + " " + symbols[index + 1]], rank < (best?.rank ?? Int.max) {
                    best = (rank, index)
                }
            }
            guard let best else { break }
            symbols[best.index] += symbols[best.index + 1]
            symbols.remove(at: best.index + 1)
        }
        return symbols.flatMap { symbol -> [String] in
            if ids[symbol] != nil { return [symbol] }
            return symbol.utf8.map { String(format: "<0x%02X>", $0) }
        }
    }

    static func byteValue(_ piece: String) -> UInt8? {
        guard piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        return UInt8(piece.dropFirst(3).prefix(2), radix: 16)
    }
}
