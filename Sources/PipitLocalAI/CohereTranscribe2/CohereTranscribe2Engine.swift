import Accelerate
import CoreML
import Foundation
import PipitAudio
import PipitCore

enum CohereTranscribe2Error: Error, CustomStringConvertible {
    case badFile(String)
    case missingOutput(String)
    case alignment(String)

    var description: String {
        switch self {
        case .badFile(let detail): "Cohere Transcribe 2 files: \(detail)"
        case .missingOutput(let name): "Cohere Transcribe 2 model gave no \(name)"
        case .alignment(let detail): "Cohere Transcribe 2 word timing: \(detail)"
        }
    }
}

/// Cohere Transcribe 2 from a Core ML build that carries the model's word
/// timing heads, such as FluidVoice's 8-bit builds.
///
/// A recording is cut into windows of at most 35 s at the quietest 100 ms near
/// each cut, the same cuts the reference implementation makes. Each window is
/// encoded, decoded greedily one token at a time, and its words timed by the
/// model's own heads. A window whose text repeats one 8-word run three times
/// has fallen into a decoding loop, which this model does on some audio; that
/// window is cut in two at its quietest point near the middle and each half
/// decoded again. An empty window with one isolated burst gets one shorter
/// pass in case the model missed a brief reply.
///
/// Not `Sendable`: the loaded models are used from `LocalModelManager`'s actor
/// only.
final class CohereTranscribe2Engine {
    let contract: CohereTranscribe2Contract
    private let features: CohereTranscribe2Features
    private let tokenizer: CohereTranscribe2Tokenizer
    private let aligner: CohereTranscribe2Aligner
    private let encoders: [MLModel]
    private let timingHeads: MLModel
    private let crossKV: MLModel
    private let decoderStep: MLModel

    static let searchSeconds = 5.0
    static let quietFrameSamples = 1_600

    init(directory: URL) throws {
        let contract = try CohereTranscribe2Contract.read(from: directory)
        guard contract.format == 1 else {
            throw CohereTranscribe2Error.badFile("format \(contract.format) is not supported")
        }
        self.contract = contract
        features = try CohereTranscribe2Features(contract: contract, directory: directory)
        tokenizer = try CohereTranscribe2Tokenizer(contentsOf: directory.appendingPathComponent(contract.tokenizer))
        let vocabulary = try JSONDecoder().decode(
            [String].self, from: Data(contentsOf: directory.appendingPathComponent(contract.timing.ctcVocab)))
        aligner = try CohereTranscribe2Aligner(
            tokenizer: tokenizer, ctcVocabulary: vocabulary, timing: contract.timing, melHop: contract.mel.hopLength)

        func load(_ file: String, _ units: String?, fallback: MLComputeUnits) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = Self.computeUnits(units) ?? fallback
            return try MLModel(contentsOf: directory.appendingPathComponent(file), configuration: configuration)
        }
        let units = contract.computeUnits
        // The 2B build names no units, so its encoder and decoder both go to
        // the Neural Engine. On the GPU, Core ML expands the 8-bit palettized
        // encoder weights to 16-bit, which holds about 4 GB for as long as the
        // model is loaded; on the Neural Engine the peak stays near 0.3 GB.
        // Wall time on 24- and 44-minute meetings matched the GPU. The
        // decoder, measured on its own earlier, gave the same word error on
        // both and ran twice as fast on the Neural Engine.
        encoders = try contract.files.encoderFiles.map { try load($0, units?.encoder, fallback: .cpuAndNeuralEngine) }
        guard !encoders.isEmpty else { throw CohereTranscribe2Error.badFile("no encoder") }
        timingHeads = try load(contract.files.timingHeads.file, units?.timingHeads, fallback: .cpuOnly)
        crossKV = try load(contract.files.crossKV.file, units?.decoder, fallback: .cpuAndNeuralEngine)
        decoderStep = try load(contract.files.decoderStep.file, units?.decoder, fallback: .cpuAndNeuralEngine)
    }

    /// Whether a download finished: the checksum list is written last, and
    /// every file it names is there. Sizes and digests are checked by the
    /// download itself, not on every launch.
    static func filesPresent(in directory: URL) -> Bool {
        let list = directory.appendingPathComponent("SHA256SUMS")
        guard let text = try? String(contentsOf: list, encoding: .utf8),
            let entries = try? HuggingFaceSnapshot.parseChecksums(text)
        else { return false }
        return entries.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.path).path)
        }
    }

    static func computeUnits(_ name: String?) -> MLComputeUnits? {
        switch name {
        case "ane": .cpuAndNeuralEngine
        case "gpu": .cpuAndGPU
        case "cpu": .cpuOnly
        case "all": .all
        default: nil
        }
    }

    /// Timed words and text for a 16 kHz mono recording.
    func transcribe(_ samples: [Float], mode: TranscriptWording) throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord]
    ) {
        var texts: [String] = []
        var words: [CtcForcedAlignment.AlignedWord] = []
        for span in Self.windows(samples, rate: contract.sampleRate, windowSeconds: contract.largestWindow.seconds) {
            // Between windows, so a cancelled meeting stops within one window.
            try Task.checkCancellation()
            let results = try Self.transcribeGuarded(samples, span: span, rate: contract.sampleRate) {
                try transcribeWindow(samples, span: $0, mode: mode)
            }
            for result in results where !result.text.isEmpty {
                texts.append(result.text)
                words += result.words
            }
        }
        // Chinese and Japanese are written without spaces between words, so
        // their windows join without one too.
        let separator = CohereTranscribe2Aligner.isNoSpaceScript(texts.joined()) ? "" : " "
        return (texts.joined(separator: separator), words)
    }

    typealias WindowTranscript = (text: String, words: [CtcForcedAlignment.AlignedWord])

    static func transcribeGuarded(
        _ samples: [Float], span: Range<Int>, rate: Int, decode: (Range<Int>) throws -> WindowTranscript
    ) throws -> [WindowTranscript] {
        let first = try decode(span)
        if first.text.isEmpty, let burst = isolatedBurst(in: samples, span: span, rate: rate) {
            // Keep the original sample indices so the retry returns meeting
            // times. With less than half a second of context the model
            // mistook a laugh for a reply in an AMI call.
            try Task.checkCancellation()
            let pad = rate / 2
            let start = max(span.lowerBound, burst.lowerBound - pad)
            let end = min(span.upperBound, burst.upperBound + pad)
            let reply = try decode(start..<end)
            // A single short sound cannot support a whole sentence. Reject
            // words the model placed in the padding around the sound.
            if reply.words.count == 1, let word = reply.words.first,
                word.start < Double(burst.upperBound) / Double(rate),
                word.end > Double(burst.lowerBound) / Double(rate)
            {
                return [reply]
            }
            return [first]
        }
        let search = Int(Self.searchSeconds * Double(rate))
        guard Self.loops(first.text), span.count > 2 * search else { return [first] }
        let middle = (span.lowerBound + span.upperBound) / 2
        let cut = Self.quietest(samples, from: middle - search / 2, to: middle + search / 2)
        return [try decode(span.lowerBound..<cut), try decode(cut..<span.upperBound)]
    }

    /// One window: features, encoder, decoder, word timings.
    ///
    /// Core ML returns prediction outputs as autoreleased objects backed by
    /// IOSurface buffers. The callers run on an actor with no run loop to drain
    /// them, so without this pool every window's buffers stayed alive until the
    /// whole transcription returned, about 50 MB a minute of audio.
    func transcribeWindow(_ samples: [Float], span: Range<Int>, mode: TranscriptWording) throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord]
    ) {
        try autoreleasepool { try transcribeWindowInPool(samples, span: span, mode: mode) }
    }

    private func transcribeWindowInPool(_ samples: [Float], span: Range<Int>, mode: TranscriptWording) throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord]
    ) {
        let window = contract.window(forSamples: span.count)
        let computed = features.compute(samples[span], frameCapacity: window.melFrames)
        guard computed.validFrames > 0 else { return ("", []) }
        let mels = contract.mel.mels
        let featureArray = try MLMultiArray(
            shape: [1, NSNumber(value: window.melFrames), NSNumber(value: mels)], dataType: .float32)
        computed.features.withUnsafeBufferPointer { source in
            featureArray.withUnsafeMutableBytes { pointer, strides in
                let target = pointer.bindMemory(to: Float.self)
                for frame in 0..<window.melFrames {
                    for band in 0..<mels {
                        target[frame * strides[1] + band * strides[2]] = source[frame * mels + band]
                    }
                }
            }
        }
        let featureMask = try Self.mask(count: window.melFrames, valid: computed.validFrames)
        let encoderValid = contract.encoderFrames(forMelFrames: computed.validFrames)
        let frameMask = try Self.mask(count: window.encoderFrames, valid: encoderValid)

        // Each encoder piece takes its inputs by name from what came before.
        var values: [String: MLMultiArray] = [
            "features": featureArray, "feature_mask": featureMask, "frame_mask": frameMask,
        ]
        for encoder in encoders {
            var inputs: [String: MLFeatureValue] = [:]
            for name in encoder.modelDescription.inputDescriptionsByName.keys {
                let source = name == "hidden_in" ? "hidden_out" : name
                guard let value = values[source] else { throw CohereTranscribe2Error.missingOutput(source) }
                inputs[name] = MLFeatureValue(multiArray: value)
            }
            let output = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
            for name in output.featureNames {
                if let array = output.featureValue(for: name)?.multiArrayValue { values[name] = array }
            }
        }
        guard let encoded = values["encoder_hidden"] else {
            throw CohereTranscribe2Error.missingOutput("encoder_hidden")
        }
        guard let timestampHidden = values["timestamp_hidden"] else {
            throw CohereTranscribe2Error.missingOutput("timestamp_hidden")
        }
        guard let boundaryHidden = values["boundary_hidden"] else {
            throw CohereTranscribe2Error.missingOutput("boundary_hidden")
        }

        let tokens = try decode(
            encoded: encoded, validFrames: encoderValid, encoderFrames: window.encoderFrames, mode: mode)
        let text = tokenizer.decode(tokens).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("", []) }

        let heads = try timingHeads.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "timestamp_hidden": MLFeatureValue(multiArray: timestampHidden),
                "boundary_hidden": MLFeatureValue(multiArray: boundaryHidden),
                "features": MLFeatureValue(multiArray: featureArray),
                "feature_mask": MLFeatureValue(multiArray: featureMask),
            ]))
        guard let ctc = heads.featureValue(for: "ctc_logits")?.multiArrayValue else {
            throw CohereTranscribe2Error.missingOutput("ctc_logits")
        }
        guard let boundary = heads.featureValue(for: "boundary_logits")?.multiArrayValue else {
            throw CohereTranscribe2Error.missingOutput("boundary_logits")
        }
        let ctcReader = FloatReader(ctc)
        let boundaryReader = FloatReader(boundary)
        let offset = Double(span.lowerBound) / Double(contract.sampleRate)
        let noSpaces = CohereTranscribe2Aligner.isNoSpaceScript(text)
        // A window the timing heads cannot place, such as a fraction of a
        // second left at the end of a recording, keeps its words with times
        // spread over the window rather than failing the whole recording.
        let aligned = try? aligner.align(
            tokens: tokens, noSpaces: noSpaces,
            ctcScore: { frame, label in ctcReader.value(0, frame, label) },
            boundary: { frame in (boundaryReader.value(0, frame, 0), boundaryReader.value(0, frame, 1)) },
            samples: samples[span], melFrames: computed.validFrames, offset: offset)
        if let aligned, !aligned.isEmpty { return (text, aligned) }
        let end = Double(span.upperBound) / Double(contract.sampleRate)
        return (text, aligner.evenlySpaced(tokens: tokens, noSpaces: noSpaces, from: offset, to: end))
    }

    /// Greedy decoding with the build's fixed-length key and value cache.
    private func decode(encoded: MLMultiArray, validFrames: Int, encoderFrames: Int, mode: TranscriptWording) throws
        -> [Int]
    {
        guard let prompt = contract.prompt(mode: mode.rawValue, language: "auto") else {
            throw CohereTranscribe2Error.badFile("no prompt for \(mode.rawValue)")
        }
        let cross = try crossKV.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["encoder_hidden": MLFeatureValue(multiArray: encoded)]))
        guard var crossKeys = cross.featureValue(for: "cross_keys")?.multiArrayValue,
            var crossValues = cross.featureValue(for: "cross_values")?.multiArrayValue
        else { throw CohereTranscribe2Error.missingOutput("cross_keys") }
        // The decoder is built for the largest window; a smaller window's
        // keys and values are padded with zeros and masked out.
        let fullFrames = contract.largestWindow.encoderFrames
        if encoderFrames < fullFrames {
            crossKeys = try Self.padLastAxis(crossKeys, to: fullFrames)
            crossValues = try Self.padAxis2(crossValues, to: fullFrames)
        }
        let crossMask = try Self.mask(count: fullFrames, valid: validFrames)

        let d = contract.decoder
        let cacheShape: [NSNumber] = [d.layers, d.kvHeads, d.cacheLength, d.headDim].map { NSNumber(value: $0) }
        let selfKeys = try MLMultiArray(shape: cacheShape, dataType: .float16)
        let selfValues = try MLMultiArray(shape: cacheShape, dataType: .float16)
        Self.zero(selfKeys)
        Self.zero(selfValues)
        let token = try MLMultiArray(shape: [1], dataType: .int32)
        let position = try MLMultiArray(shape: [1], dataType: .int32)
        let fixed: [String: MLFeatureValue] = [
            "self_keys": MLFeatureValue(multiArray: selfKeys),
            "self_values": MLFeatureValue(multiArray: selfValues),
            "cross_keys": MLFeatureValue(multiArray: crossKeys),
            "cross_values": MLFeatureValue(multiArray: crossValues),
            "cross_mask": MLFeatureValue(multiArray: crossMask),
            "token": MLFeatureValue(multiArray: token),
            "position": MLFeatureValue(multiArray: position),
        ]
        let provider = try MLDictionaryFeatureProvider(dictionary: fixed)
        var sequence = prompt
        var written: [Int] = []
        for step in 0..<d.cacheLength {
            token[0] = NSNumber(value: sequence[step])
            position[0] = NSNumber(value: step)
            // A pool per step, with every output read inside it, so a long
            // window's steps do not pile up until the window's own pool drains.
            let next: Int? = try autoreleasepool {
                let output = try decoderStep.prediction(from: provider)
                guard let newKeys = output.featureValue(for: "new_keys")?.multiArrayValue,
                    let newValues = output.featureValue(for: "new_values")?.multiArrayValue
                else { throw CohereTranscribe2Error.missingOutput("new_keys") }
                Self.writeCacheRow(newKeys, into: selfKeys, at: step)
                Self.writeCacheRow(newValues, into: selfValues, at: step)
                if step + 1 < prompt.count { return nil }
                guard let logits = output.featureValue(for: "logits")?.multiArrayValue else {
                    throw CohereTranscribe2Error.missingOutput("logits")
                }
                return Self.argmax(logits, count: d.vocabSize)
            }
            guard let next else { continue }
            if next == contract.tokens.eos { break }
            sequence.append(next)
            written.append(next)
        }
        return written
    }

    // MARK: - Windows and the loop guard

    /// Cuts at most `windowSeconds` long, each moved back to the quietest
    /// 100 ms of its last five seconds.
    static func windows(_ samples: [Float], rate: Int, windowSeconds: Double) -> [Range<Int>] {
        let size = Int(windowSeconds * Double(rate))
        let search = Int(searchSeconds * Double(rate))
        var spans: [Range<Int>] = []
        var position = 0
        while position < samples.count {
            var end = min(position + size, samples.count)
            if end < samples.count { end = quietest(samples, from: end - search, to: end) }
            spans.append(position..<end)
            position = end
        }
        return spans
    }

    /// Find one brief sound in an otherwise quiet long window. Scattered
    /// clicks, steady noise and turns spread across the window should never
    /// trigger a second decode.
    private static func isolatedBurst(in samples: [Float], span: Range<Int>, rate: Int) -> Range<Int>? {
        guard span.count >= 30 * rate else { return nil }
        let frame = rate / 50
        let power = stride(from: span.lowerBound, through: span.upperBound - frame, by: frame).map { start in
            samples[start..<(start + frame)].reduce(Float(0)) { $0 + $1 * $1 } / Float(frame)
        }
        // Use the level reached for at least 120 ms. A single click can
        // exceed the voice by enough to bury it under a peak-based cutoff.
        let minimumFrames = 6
        let sorted = power.sorted()
        let sustained = sorted[sorted.count - minimumFrames]
        let floor = sorted[sorted.count / 2]
        // Stay within 8 dB of that level, above -58 dBFS and 15 dB above
        // the background.
        let threshold = max(sustained / powf(10, 0.8), powf(10, -5.8), floor * powf(10, 1.5))
        let active = power.indices.filter { index in
            guard power[index] >= threshold else { return false }
            // An isolated knock can last three frames. Keep a short sound
            // only when there is more activity in the surrounding 60 ms.
            let nearby = max(0, index - 3)...min(power.count - 1, index + 3)
            return power[nearby].count(where: { $0 >= threshold }) >= 4
        }
        guard active.count >= minimumFrames, let first = active.first, let last = active.last,
            last - first + 1 <= 40
        else { return nil }
        return (span.lowerBound + first * frame)..<(span.lowerBound + (last + 1) * frame)
    }

    /// The start of the quietest 100 ms block in `from..<to`, stepping a block
    /// at a time.
    static func quietest(_ samples: [Float], from start: Int, to end: Int) -> Int {
        let block = quietFrameSamples
        var best = start
        var bestEnergy = Float.infinity
        var index = max(0, start)
        while index < end - block, index + block <= samples.count {
            var energy: Float = 0
            for sample in samples[index..<(index + block)] { energy += sample * sample }
            if energy < bestEnergy {
                bestEnergy = energy
                best = index
            }
            index += block
        }
        return best
    }

    /// Whether one 8-word run comes three or more times.
    static func loops(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace)
        guard words.count >= 8 else { return false }
        var counts: [ArraySlice<Substring>: Int] = [:]
        for start in 0...(words.count - 8) {
            let run = words[start..<(start + 8)]
            counts[run, default: 0] += 1
            if counts[run, default: 0] >= 3 { return true }
        }
        return false
    }

    // MARK: - Array helpers

    private static func mask(count: Int, valid: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32)
        array.withUnsafeMutableBytes { pointer, strides in
            let values = pointer.bindMemory(to: Float.self)
            for index in 0..<count { values[index * strides[1]] = index < valid ? 1 : 0 }
        }
        return array
    }

    private static func zero(_ array: MLMultiArray) {
        array.withUnsafeMutableBytes { pointer, _ in
            if let base = pointer.baseAddress { memset(base, 0, pointer.count) }
        }
    }

    /// Copies `[layers, heads, 1, dim]` into position `step` of a
    /// `[layers, heads, cache, dim]` cache.
    private static func writeCacheRow(_ row: MLMultiArray, into cache: MLMultiArray, at step: Int) {
        let shape = cache.shape.map(\.intValue)
        row.withUnsafeBytes { source in
            let from = source.bindMemory(to: Float16.self)
            let rowStrides = row.strides.map(\.intValue)
            cache.withUnsafeMutableBytes { target, strides in
                let to = target.bindMemory(to: Float16.self)
                for layer in 0..<shape[0] {
                    for head in 0..<shape[1] {
                        let fromBase = layer * rowStrides[0] + head * rowStrides[1]
                        let toBase = layer * strides[0] + head * strides[1] + step * strides[2]
                        for index in 0..<shape[3] {
                            to[toBase + index * strides[3]] = from[fromBase + index * rowStrides[3]]
                        }
                    }
                }
            }
        }
    }

    /// `[a, b, c, frames]` padded with zeros to `frames` along the last axis.
    private static func padLastAxis(_ array: MLMultiArray, to length: Int) throws -> MLMultiArray {
        let shape = array.shape.map(\.intValue)
        let padded = try MLMultiArray(
            shape: [shape[0], shape[1], shape[2], length].map { NSNumber(value: $0) }, dataType: .float16)
        zero(padded)
        copy4(array, into: padded, shape: shape)
        return padded
    }

    /// `[a, b, frames, d]` padded with zeros to `frames` along the third axis.
    private static func padAxis2(_ array: MLMultiArray, to length: Int) throws -> MLMultiArray {
        let shape = array.shape.map(\.intValue)
        let padded = try MLMultiArray(
            shape: [shape[0], shape[1], length, shape[3]].map { NSNumber(value: $0) }, dataType: .float16)
        zero(padded)
        copy4(array, into: padded, shape: shape)
        return padded
    }

    private static func copy4(_ source: MLMultiArray, into target: MLMultiArray, shape: [Int]) {
        let sourceStrides = source.strides.map(\.intValue)
        source.withUnsafeBytes { from in
            let values = from.bindMemory(to: Float16.self)
            target.withUnsafeMutableBytes { to, strides in
                let out = to.bindMemory(to: Float16.self)
                for a in 0..<shape[0] {
                    for b in 0..<shape[1] {
                        for c in 0..<shape[2] {
                            for d in 0..<shape[3] {
                                out[a * strides[0] + b * strides[1] + c * strides[2] + d * strides[3]] =
                                    values[
                                        a * sourceStrides[0] + b * sourceStrides[1] + c * sourceStrides[2] + d
                                            * sourceStrides[3]]
                            }
                        }
                    }
                }
            }
        }
    }

    private static func argmax(_ logits: MLMultiArray, count: Int) -> Int {
        let stride = logits.strides[logits.strides.count - 1].intValue
        if logits.dataType == .float32 {
            return logits.withUnsafeBytes { raw in
                let values = raw.bindMemory(to: Float.self)
                var best: Float = 0
                var index: vDSP_Length = 0
                vDSP_maxvi(values.baseAddress!, vDSP_Stride(stride), &best, &index, vDSP_Length(count))
                return Int(index) / stride
            }
        }
        let reader = FloatReader(logits)
        var best = 0
        var bestValue = -Double.infinity
        for index in 0..<count where reader.value(0, index) > bestValue {
            bestValue = reader.value(0, index)
            best = index
        }
        return best
    }
}

/// Reads a float16 or float32 `MLMultiArray` by index, honouring its strides.
struct FloatReader {
    private let array: MLMultiArray
    private let strides: [Int]
    private let isHalf: Bool

    init(_ array: MLMultiArray) {
        self.array = array
        strides = array.strides.map(\.intValue)
        isHalf = array.dataType == .float16
    }

    func value(_ a: Int, _ b: Int) -> Double {
        read(a * strides[0] + b * strides[1])
    }

    func value(_ a: Int, _ b: Int, _ c: Int) -> Double {
        read(a * strides[0] + b * strides[1] + c * strides[2])
    }

    private func read(_ offset: Int) -> Double {
        if isHalf {
            return Double(array.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
        }
        return Double(array.dataPointer.assumingMemoryBound(to: Float.self)[offset])
    }
}

/// One Cohere Transcribe 2 build on its own actor.
///
/// Loading compiles the models for this Mac's chips the first time, and a
/// long track takes tens of seconds to transcribe. Both run here rather than
/// on `LocalModelManager`'s actor, which would otherwise make every other
/// call to the manager wait, a recording's own model use included. The
/// engine never leaves this actor, so it is used by one transcription at a
/// time.
actor CohereTranscribe2Runner {
    private let directory: URL
    private var engine: CohereTranscribe2Engine?

    init(directory: URL) {
        self.directory = directory
    }

    func load() throws {
        if engine == nil { engine = try CohereTranscribe2Engine(directory: directory) }
    }

    /// A whole file: decoded to 16 kHz mono here too, so a long file's decode
    /// does not hold the manager either.
    func transcribe(audio: URL, mode: TranscriptWording) throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord], durationSeconds: Double
    ) {
        try load()
        guard let engine else { throw LocalModelError.notInstalled }
        let samples = try MonoAudioDecoder.loadMono16k(audio)
        guard !samples.isEmpty else { return ("", [], 0) }
        let result = try engine.transcribe(samples, mode: mode)
        return (result.text, result.words, Double(samples.count) / Double(engine.contract.sampleRate))
    }

    /// Samples already at 16 kHz mono, such as one phrase of a live track.
    func transcribe(samples: [Float], mode: TranscriptWording) throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord]
    ) {
        try load()
        guard let engine else { throw LocalModelError.notInstalled }
        guard !samples.isEmpty else { return ("", []) }
        return try engine.transcribe(samples, mode: mode)
    }
}
