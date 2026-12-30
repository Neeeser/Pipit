// The alignment steps below are adapted from the word aligner in Hugging Face
// Transformers' Cohere ASR v2 processor (Apache License 2.0) and from
// mlx-audio's port of it (MIT License, Copyright (c) 2024 Prince Canuma).

import Foundation
import PipitCore

/// Word timings from Cohere Transcribe 2's two timing heads.
///
/// A port of the word aligner in Transformers' Cohere ASR v2 processor (Apache
/// 2.0), by way of mlx-audio's port. Each written word is spelled in the CTC
/// head's vocabulary, a Viterbi pass over the CTC head places every word
/// roughly, and a second pass moves each start and end to where the boundary
/// head is most confident, within a window of that rough place.
struct CohereTranscribe2Aligner: Sendable {
    /// One frame of the CTC head covers this many mel frames.
    static let ctcStride = 8
    /// A mel frame is 10 ms.
    static let melFrameSeconds = 0.01

    private let tokenizer: CohereTranscribe2Tokenizer
    private let vocabulary: [String: Int]
    private let timing: CohereTranscribe2Contract.Timing
    private let melHop: Int

    init(
        tokenizer: CohereTranscribe2Tokenizer, ctcVocabulary: [String],
        timing: CohereTranscribe2Contract.Timing, melHop: Int
    ) throws {
        guard ctcVocabulary.count + 1 == timing.ctcClasses, timing.blank == ctcVocabulary.count else {
            throw CohereTranscribe2Error.badFile(
                "CTC vocabulary holds \(ctcVocabulary.count) pieces for \(timing.ctcClasses) classes")
        }
        self.tokenizer = tokenizer
        var vocabulary: [String: Int] = [:]
        for (index, piece) in ctcVocabulary.enumerated() where vocabulary[piece] == nil {
            vocabulary[piece] = index
        }
        self.vocabulary = vocabulary
        self.timing = timing
        self.melHop = melHop
    }

    /// Timed words for one window.
    ///
    /// - Parameters:
    ///   - tokens: what the decoder wrote, prompt left out.
    ///   - ctcScore: the CTC head's score for a frame and a class.
    ///   - boundary: the boundary head's start and end logits for a mel frame.
    ///   - samples: the audio in this window, before feature extraction.
    ///   - melFrames: mel frames that hold audio.
    ///   - offset: seconds from the start of the recording to the window.
    func align(
        tokens: [Int], noSpaces: Bool,
        ctcScore: (_ frame: Int, _ label: Int) -> Double,
        boundary: (_ frame: Int) -> (start: Double, end: Double),
        samples: ArraySlice<Float>, melFrames: Int, offset: Double
    ) throws -> [CtcForcedAlignment.AlignedWord] {
        var words: [(text: String, labels: [Int])] = []
        for group in Self.wordGroups(tokens: tokens, tokenizer: tokenizer, noSpaces: noSpaces) {
            let word = tokenizer.decode(group)
            let normalized = Self.normalize(word, keepSpaces: !noSpaces)
            var labels: [Int] = []
            for piece in normalized.isEmpty ? [] : tokenizer.encode(normalized) {
                let ctcPiece = piece == "<unk>" ? "<unk>" : Self.normalizePiece(piece)
                if let label = vocabulary[ctcPiece] {
                    labels.append(label)
                } else if !ctcPiece.isEmpty {
                    throw CohereTranscribe2Error.alignment("piece outside the CTC vocabulary")
                }
            }
            if !labels.isEmpty { words.append((word, labels)) }
        }
        let labels = words.flatMap(\.labels)
        guard !labels.isEmpty else { return [] }
        let ctcFrames = (melFrames + Self.ctcStride - 1) / Self.ctcStride
        let pauses = Self.pauseFrames(samples: samples, melHop: melHop, frames: ctcFrames)
        let spans = try Self.ctcSpans(
            frames: ctcFrames, labels: labels, blank: timing.blank, pauses: pauses,
            wordLengths: words.map { $0.labels.count }, score: ctcScore)
        var anchors: [(Double, Double)] = []
        var next = 0
        for word in words {
            let first = spans[next]
            let last = spans[next + word.labels.count - 1]
            next += word.labels.count
            anchors.append((Double(first.start * Self.ctcStride), Double(last.end * Self.ctcStride)))
        }
        // Log-sigmoid of each logit, with the last frame repeated so a word can
        // end after the final frame.
        var starts: [Double] = []
        var ends: [Double] = []
        starts.reserveCapacity(melFrames + 1)
        ends.reserveCapacity(melFrames + 1)
        for frame in 0..<melFrames {
            let logits = boundary(frame)
            starts.append(Self.logSigmoid(logits.start))
            ends.append(Self.logSigmoid(logits.end))
        }
        if let lastStart = starts.last, let lastEnd = ends.last {
            starts.append(lastStart)
            ends.append(lastEnd)
        }
        guard
            let placed = Self.placeWordBoundaries(
                startScores: starts, endScores: ends, anchors: anchors,
                window: Double(timing.boundaryWindowFrames), penalty: timing.boundaryPenalty,
                minimumDuration: timing.boundaryMinDurationFrames)
        else {
            throw CohereTranscribe2Error.alignment("no word boundary placement fits")
        }
        return zip(words, placed).map { word, frames in
            CtcForcedAlignment.AlignedWord(
                text: word.text,
                start: Self.round(offset + Double(frames.start) * Self.melFrameSeconds),
                end: Self.round(offset + Double(frames.end) * Self.melFrameSeconds))
        }
    }

    /// The window's words with times spread evenly from `start` to `end`,
    /// for a window the timing heads could not place.
    func evenlySpaced(tokens: [Int], noSpaces: Bool, from start: Double, to end: Double)
        -> [CtcForcedAlignment.AlignedWord]
    {
        let texts = Self.wordGroups(tokens: tokens, tokenizer: tokenizer, noSpaces: noSpaces)
            .map { tokenizer.decode($0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !texts.isEmpty, end > start else { return [] }
        let step = (end - start) / Double(texts.count)
        return texts.enumerated().map { index, text in
            CtcForcedAlignment.AlignedWord(
                text: text, start: Self.round(start + Double(index) * step),
                end: Self.round(start + Double(index + 1) * step))
        }
    }

    private static func round(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }

    private static func logSigmoid(_ x: Double) -> Double {
        // -log(1 + exp(-x)), stable for large |x|.
        x >= 0 ? -log1p(exp(-x)) : x - log1p(exp(x))
    }

    /// Tokens grouped into words: a word starts at a piece that starts with
    /// the word-start mark. Without spaces (Chinese and Japanese) every piece
    /// is a word.
    static func wordGroups(tokens: [Int], tokenizer: CohereTranscribe2Tokenizer, noSpaces: Bool) -> [[Int]] {
        var groups: [[Int]] = []
        for token in tokens where !tokenizer.isSpecial(token) {
            if noSpaces || groups.isEmpty || tokenizer.piece(token).hasPrefix(CohereTranscribe2Tokenizer.wordStart) {
                groups.append([token])
            } else {
                groups[groups.count - 1].append(token)
            }
        }
        return groups
    }

    /// Text as the CTC vocabulary spells it: NFKC, case folded, no control
    /// characters, punctuation or symbols except a decimal point between
    /// digits, single spaces (none when `keepSpaces` is false).
    static func normalize(_ text: String, keepSpaces: Bool) -> String {
        let scalars = Array(text.precomposedStringWithCompatibilityMapping.unicodeScalars)
        var out = String.UnicodeScalarView()
        var lastWasSpace = false
        for (index, scalar) in scalars.enumerated() {
            if scalar.properties.isWhitespace {
                if keepSpaces, !out.isEmpty, !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            lastWasSpace = false
            switch category(scalar) {
            case "C":
                continue
            case "P", "S":
                let betweenDigits =
                    index > 0 && index < scalars.count - 1
                    && isDigit(scalars[index - 1]) && isDigit(scalars[index + 1])
                if scalar == "." || scalar == "\u{066B}", betweenDigits || !keepSpaces {
                    out.append(".")
                }
                continue
            default:
                out.append(contentsOf: String(scalar).folding(options: .caseInsensitive, locale: nil).unicodeScalars)
            }
        }
        let normalized = String(out).trimmingCharacters(in: .whitespaces)
        return keepSpaces ? normalized : normalized.replacingOccurrences(of: " ", with: "")
    }

    /// A tokenizer piece as the CTC vocabulary spells it: byte pieces kept, the
    /// word-start mark kept, the rest normalised without spaces.
    static func normalizePiece(_ piece: String) -> String {
        if CohereTranscribe2Tokenizer.byteValue(piece) != nil { return piece }
        let mark = CohereTranscribe2Tokenizer.wordStart
        let prefix = piece.hasPrefix(mark) ? mark : ""
        let body = normalize(String(piece.dropFirst(prefix.isEmpty ? 0 : 1)), keepSpaces: false)
        return body.isEmpty ? "" : prefix + body
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.numericType == .decimal || scalar.properties.numericType == .digit
    }

    /// The first letter of the scalar's Unicode general category.
    private static func category(_ scalar: Unicode.Scalar) -> Character {
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned: "C"
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
            .initialPunctuation, .finalPunctuation, .otherPunctuation:
            "P"
        case .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: "S"
        default: "L"
        }
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }

    /// Whether most letters of `text` are Chinese characters or kana, the
    /// scripts written without spaces.
    static func isNoSpaceScript(_ text: String) -> Bool {
        var letters = 0
        var cjk = 0
        for scalar in text.unicodeScalars where Self.isLetter(scalar) {
            letters += 1
            let value = scalar.value
            if (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value)
                || (0x20000...0x2A6DF).contains(value) || (0x2A700...0x2B73F).contains(value)
                || (0x2B740...0x2B81F).contains(value) || (0x2B820...0x2CEAF).contains(value)
                || (0xF900...0xFAFF).contains(value) || (0x2F800...0x2FA1F).contains(value)
                || (0x3040...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value)
                || (0xFF66...0xFF9F).contains(value)
            {
                cjk += 1
            }
        }
        return 2 * cjk > letters
    }

    /// The timing heads can give a word a high score even in background noise.
    /// Only constrain sustained pauses. Keep one frame of slack on each speech
    /// edge for quiet consonants and the timing head's 80 ms resolution.
    private static func pauseFrames(samples: ArraySlice<Float>, melHop: Int, frames: Int) -> [Bool] {
        let stride = melHop * ctcStride
        let power = (0..<frames).map { frame -> Float in
            let start = min(samples.startIndex + frame * stride, samples.endIndex)
            let end = min(start + stride, samples.endIndex)
            guard end > start else { return 0 }
            return samples[start..<end].reduce(0) { $0 + $1 * $1 } / Float(end - start)
        }
        guard let peak = power.max(), peak > 0 else { return [] }
        // At most -55 dBFS and at least 30 dB below the loudest frame in this
        // window. A quiet recording on its own is no evidence of a pause.
        let threshold = min(powf(10, -5.5), peak / 1_000)
        var pauses = [Bool](repeating: false, count: frames)
        // Twelve frames cover just under a second. Shorter breaks can fall
        // inside a word.
        let minimumPause = 12
        var start = 0
        for end in 0...frames where end == frames || power[end] > threshold {
            if end - start >= minimumPause {
                let lower = start == 0 ? start : start + 1
                let upper = end == frames ? end : end - 1
                for frame in lower..<upper { pauses[frame] = true }
            }
            start = end + 1
        }
        return pauses
    }

    /// Viterbi CTC forced alignment: for every label, the first and one past
    /// the last frame it holds on the best path.
    static func ctcSpans(
        frames: Int, labels: [Int], blank: Int, pauses: [Bool] = [], wordLengths: [Int] = [],
        score: (_ frame: Int, _ label: Int) -> Double
    ) throws -> [(start: Int, end: Int)] {
        guard !labels.isEmpty else { return [] }
        guard frames > 0 else { throw CohereTranscribe2Error.alignment("no frames for the labels") }
        var targets = [Int](repeating: blank, count: 2 * labels.count + 1)
        for (index, label) in labels.enumerated() { targets[2 * index + 1] = label }
        let states = targets.count
        // A CTC blank may separate two pieces of the same word. Only the
        // blanks between whole words can carry the path through a pause.
        var betweenWords = [Bool](repeating: false, count: states)
        betweenWords[0] = true
        var wordEnd = 0
        for length in wordLengths {
            wordEnd += length
            betweenWords[2 * wordEnd] = true
        }
        var skip = [Bool](repeating: false, count: states)
        for state in 2..<max(states, 2) where targets[state] != blank && targets[state] != targets[state - 2] {
            skip[state] = true
        }
        var previous = [Double](repeating: -.infinity, count: states)
        previous[0] = score(0, blank)
        previous[1] = pauses.first == true ? -.infinity : score(0, labels[0])
        var back = [UInt8](repeating: 0, count: frames * states)
        var current = [Double](repeating: -.infinity, count: states)
        for frame in 1..<max(frames, 1) {
            let inPause = !pauses.isEmpty && pauses[frame]
            for state in 0..<states {
                if inPause && !betweenWords[state] {
                    current[state] = -.infinity
                    continue
                }
                var best = previous[state]
                var step: UInt8 = 0
                if state >= 1, previous[state - 1] > best {
                    best = previous[state - 1]
                    step = 1
                }
                if state >= 2, skip[state], previous[state - 2] > best {
                    best = previous[state - 2]
                    step = 2
                }
                back[frame * states + state] = step
                current[state] = best + score(frame, targets[state])
            }
            swap(&previous, &current)
        }
        var state = states == 1 || previous[states - 1] >= previous[states - 2] ? states - 1 : states - 2
        guard previous[state].isFinite else {
            // If the remaining speech cannot fit the text, keep the model's
            // unconstrained path before falling back to evenly spaced words.
            if pauses.contains(true) {
                return try ctcSpans(frames: frames, labels: labels, blank: blank, score: score)
            }
            throw CohereTranscribe2Error.alignment("not enough frames for the labels")
        }
        var path = [Int](repeating: 0, count: frames)
        for frame in stride(from: frames - 1, through: 0, by: -1) {
            path[frame] = state
            state -= Int(back[frame * states + state])
        }
        var spans: [(start: Int, end: Int)] = []
        spans.reserveCapacity(labels.count)
        for target in stride(from: 1, to: states, by: 2) {
            guard let first = path.firstIndex(of: target), let last = path.lastIndex(of: target) else {
                throw CohereTranscribe2Error.alignment("a label got no frame")
            }
            spans.append((first, last + 1))
        }
        return spans
    }

    /// Places the start and end of every word, `start₁ < end₁ ≤ start₂ < …`,
    /// each word at least `minimumDuration` frames long and each boundary
    /// within `window` frames of its anchor, maximising the boundary scores
    /// less `penalty` per frame away from the anchors. Nil when no placement
    /// fits.
    static func placeWordBoundaries(
        startScores: [Double], endScores: [Double], anchors: [(Double, Double)],
        window: Double, penalty: Double, minimumDuration: Int
    ) -> [(start: Int, end: Int)]? {
        guard !anchors.isEmpty else { return [] }
        let positions = startScores.count
        let unreachable = -1e18
        var previousStart = 0
        var previousValues: [Double] = []
        var previousBest: [Double] = []
        var previousBestIndex: [Int] = []
        var backpointers: [(start: Int, index: [Int])?] = []
        for boundary in 0..<(2 * anchors.count) {
            let anchor = boundary % 2 == 0 ? anchors[boundary / 2].0 : anchors[boundary / 2].1
            let low = Int(max(0, (anchor - window).rounded(.down)))
            let high = Int(min(Double(positions - 1), (anchor + window).rounded(.up)))
            guard low <= high else { return nil }
            let source = boundary % 2 == 0 ? startScores : endScores
            var values = [Double](repeating: unreachable, count: high - low + 1)
            if boundary == 0 {
                for (offset, position) in (low...high).enumerated() {
                    values[offset] = source[position] - penalty * abs(Double(position) - anchor)
                }
                backpointers.append(nil)
            } else {
                let gap = boundary % 2 == 1 ? minimumDuration : 0
                var indices = [Int](repeating: 0, count: values.count)
                for (offset, position) in (low...high).enumerated() {
                    let latest = min(position - gap, previousStart + previousValues.count - 1) - previousStart
                    guard latest >= 0 else { continue }
                    let best = previousBest[latest]
                    indices[offset] = previousBestIndex[latest]
                    if best > unreachable / 2 {
                        values[offset] = source[position] - penalty * abs(Double(position) - anchor) + best
                    }
                }
                backpointers.append((previousStart, indices))
            }
            guard let maximum = values.max(), maximum >= unreachable / 2 else { return nil }
            previousStart = low
            previousValues = values
            previousBest = values
            previousBestIndex = [Int](repeating: 0, count: values.count)
            var runningIndex = 0
            for index in values.indices {
                if index > 0 { previousBest[index] = max(previousBest[index - 1], values[index]) }
                // Among equal running maxima, the latest position.
                if values[index] >= previousBest[index] { runningIndex = index }
                previousBestIndex[index] = runningIndex
            }
        }
        var bestOffset = 0
        for index in previousValues.indices where previousValues[index] > previousValues[bestOffset] {
            bestOffset = index
        }
        var position = previousStart + bestOffset
        var path = [position]
        var windowStart = previousStart
        for boundary in stride(from: 2 * anchors.count - 1, to: 0, by: -1) {
            guard let pointer = backpointers[boundary] else { return nil }
            position = pointer.start + pointer.index[position - windowStart]
            windowStart = pointer.start
            path.append(position)
        }
        path.reverse()
        return (0..<anchors.count).map { (path[2 * $0], path[2 * $0 + 1]) }
    }
}
