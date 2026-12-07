import Foundation

/// `cohere_v2.json`, the file that describes a Core ML build of Cohere
/// Transcribe 2: which compiled models it holds, the audio front end, the
/// windows the encoder accepts, the decoder cache, the prompt and the word
/// timing heads.
///
/// The Nano build splits its encoder into pieces; the 2B build has one encoder.
/// Both are read through the same fields, and the engine finds each piece's
/// inputs and outputs by name.
struct CohereTranscribe2Contract: Decodable, Sendable {
    struct File: Decodable, Sendable {
        var file: String
    }

    struct Files: Decodable, Sendable {
        var encoder: File?
        var encoderPieces: [File]?
        var timingHeads: File
        var crossKV: File
        var decoderStep: File

        enum CodingKeys: String, CodingKey {
            case encoder
            case encoderPieces = "encoder_pieces"
            case timingHeads = "timing_heads"
            case crossKV = "cross_kv"
            case decoderStep = "decoder_step"
        }

        /// The encoder files in the order they run.
        var encoderFiles: [String] {
            (encoderPieces ?? encoder.map { [$0] } ?? []).map(\.file)
        }
    }

    struct Mel: Decodable, Sendable {
        var nFFT: Int
        var winLength: Int
        var hopLength: Int
        var mels: Int
        var preemphasis: Float
        var dither: Float
        var logGuard: Float
        var normalizeEpsilon: Float
        var filters: String

        enum CodingKeys: String, CodingKey {
            case nFFT = "n_fft"
            case winLength = "win_length"
            case hopLength = "hop_length"
            case mels, preemphasis, dither
            case logGuard = "log_guard"
            case normalizeEpsilon = "normalize_epsilon"
            case filters
        }
    }

    struct Window: Decodable, Sendable {
        var seconds: Double
        var melFrames: Int
        var encoderFrames: Int

        enum CodingKeys: String, CodingKey {
            case seconds
            case melFrames = "mel_frames"
            case encoderFrames = "encoder_frames"
        }
    }

    struct Decoder: Decodable, Sendable {
        var layers: Int
        var kvHeads: Int
        var headDim: Int
        var cacheLength: Int
        var vocabSize: Int

        enum CodingKeys: String, CodingKey {
            case layers
            case kvHeads = "kv_heads"
            case headDim = "head_dim"
            case cacheLength = "cache_length"
            case vocabSize = "vocab_size"
        }
    }

    /// One entry of the prompt: a fixed token, or a slot filled with the
    /// transcript mode or the language.
    enum PromptPiece: Decodable, Sendable, Equatable {
        case token(Int)
        case transcriptMode
        case language

        init(from decoder: Swift.Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let token = try? container.decode(Int.self) {
                self = .token(token)
                return
            }
            let slot = try container.decode(String.self)
            switch slot {
            case "<|{transcript_mode}|>": self = .transcriptMode
            case "<|{language}|>": self = .language
            default:
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "Unknown prompt slot \(slot)")
            }
        }
    }

    struct Tokens: Decodable, Sendable {
        var eos: Int
        var promptTemplate: [PromptPiece]
        var languages: [String: Int]
        var transcriptModes: [String: Int]

        enum CodingKeys: String, CodingKey {
            case eos
            case promptTemplate = "prompt_template"
            case languages
            case transcriptModes = "transcript_modes"
        }
    }

    struct Timing: Decodable, Sendable {
        var ctcClasses: Int
        var blank: Int
        var ctcVocab: String
        var boundaryWindowFrames: Int
        var boundaryPenalty: Double
        var boundaryMinDurationFrames: Int

        enum CodingKeys: String, CodingKey {
            case ctcClasses = "ctc_classes"
            case blank
            case ctcVocab = "ctc_vocab"
            case boundaryWindowFrames = "boundary_window_frames"
            case boundaryPenalty = "boundary_penalty"
            case boundaryMinDurationFrames = "boundary_min_duration_frames"
        }
    }

    /// Where each stage should run, as the build's author measured it. Absent
    /// on a build that leaves the choice to the caller.
    struct ComputeUnits: Decodable, Sendable {
        var encoder: String?
        var timingHeads: String?
        var decoder: String?

        enum CodingKeys: String, CodingKey {
            case encoder
            case timingHeads = "timing_heads"
            case decoder
        }
    }

    var format: Int
    var files: Files
    var sampleRate: Int
    var mel: Mel
    var windows: [Window]
    var subsamplingFactor: Int
    var decoder: Decoder
    var tokens: Tokens
    var timing: Timing
    var tokenizer: String
    var computeUnits: ComputeUnits?

    enum CodingKeys: String, CodingKey {
        case format, files
        case sampleRate = "sample_rate"
        case mel, windows
        case subsamplingFactor = "subsampling_factor"
        case decoder, tokens, timing, tokenizer
        case computeUnits = "compute_units"
    }

    static func read(from directory: URL) throws -> CohereTranscribe2Contract {
        let url = directory.appendingPathComponent("cohere_v2.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    /// The smallest window that holds `samples`, or the largest.
    func window(forSamples samples: Int) -> Window {
        let sorted = windows.sorted { $0.seconds < $1.seconds }
        for window in sorted where Double(samples) <= window.seconds * Double(sampleRate) {
            return window
        }
        return sorted[sorted.count - 1]
    }

    var largestWindow: Window {
        windows.max { $0.seconds < $1.seconds } ?? windows[0]
    }

    /// The prompt tokens for a transcript mode and a language code, or nil when
    /// the build does not know one of them.
    func prompt(mode: String, language: String) -> [Int]? {
        guard let modeToken = tokens.transcriptModes[mode], let languageToken = tokens.languages[language]
        else { return nil }
        return tokens.promptTemplate.map { piece in
            switch piece {
            case .token(let token): token
            case .transcriptMode: modeToken
            case .language: languageToken
            }
        }
    }

    /// Mel frames left after the encoder's three stride-2 convolutions.
    func encoderFrames(forMelFrames frames: Int) -> Int {
        var count = frames
        var factor = subsamplingFactor
        while factor > 1 {
            count = (count - 1) / 2 + 1
            factor /= 2
        }
        return count
    }
}
