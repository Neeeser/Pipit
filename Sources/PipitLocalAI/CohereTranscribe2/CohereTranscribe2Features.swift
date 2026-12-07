import Accelerate
import Foundation

/// The log-mel features Cohere Transcribe 2 reads, computed the way the
/// model's own processor computes them: dither, pre-emphasis, a 512-point
/// transform of a 400-sample Hann window every 160 samples with the signal
/// zero-padded by half a transform at each end, power, the build's mel
/// filters, a log, and each mel band normalised to zero mean and unit standard
/// deviation over the frames that hold audio.
struct CohereTranscribe2Features: Sendable {
    let settings: CohereTranscribe2Contract.Mel
    /// Frequency bins by mel bands, row-major, so one matrix product turns a
    /// frame's power spectrum into its mel energies.
    private let filtersByBin: [Float]
    private let window: [Float]
    private let bins: Int

    init(settings: CohereTranscribe2Contract.Mel, filters: [Float]) throws {
        let bins = settings.nFFT / 2 + 1
        guard filters.count == bins * settings.mels else {
            throw CohereTranscribe2Error.badFile(
                "mel filters hold \(filters.count) values, expected \(bins * settings.mels)")
        }
        self.settings = settings
        self.bins = bins
        // The file is mel band by frequency bin; the product wants it the other way.
        var transposed = [Float](repeating: 0, count: filters.count)
        vDSP_mtrans(filters, 1, &transposed, 1, vDSP_Length(bins), vDSP_Length(settings.mels))
        filtersByBin = transposed
        // A symmetric Hann window of the window length, centred in the transform.
        var window = [Float](repeating: 0, count: settings.nFFT)
        let left = (settings.nFFT - settings.winLength) / 2
        let denominator = Double(settings.winLength - 1)
        for n in 0..<settings.winLength {
            window[left + n] = Float(0.5 * (1 - cos(2 * Double.pi * Double(n) / denominator)))
        }
        self.window = window
    }

    init(contract: CohereTranscribe2Contract, directory: URL) throws {
        let data = try Data(contentsOf: directory.appendingPathComponent(contract.mel.filters))
        let filters = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        try self.init(settings: contract.mel, filters: filters)
    }

    /// Features for `samples`, padded with zeros to `frameCapacity` frames,
    /// frame-major. `validFrames` is how many frames hold audio, which is what
    /// the feature mask marks.
    func compute(_ samples: ArraySlice<Float>, frameCapacity: Int) -> (features: [Float], validFrames: Int) {
        let count = samples.count
        let hop = settings.hopLength
        let size = settings.nFFT
        let half = size / 2
        let mels = settings.mels
        guard count > 0 else { return ([Float](repeating: 0, count: frameCapacity * mels), 0) }

        // Dither, then pre-emphasis, into a buffer padded by half a transform each side.
        var padded = [Float](repeating: 0, count: count + size)
        var noise = GaussianNoise(seed: UInt64(count))
        var previous: Float = 0
        var index = 0
        for sample in samples {
            let dithered = sample + settings.dither * noise.next()
            padded[half + index] = index == 0 ? dithered : dithered - settings.preemphasis * previous
            previous = dithered
            index += 1
        }

        let frames = min(1 + count / hop, frameCapacity)
        let validFrames = min(count / hop, frames)
        var power = [Float](repeating: 0, count: frames * bins)
        guard let setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else {
            return ([Float](repeating: 0, count: frameCapacity * mels), 0)
        }
        defer { vDSP_DFT_DestroySetup(setup) }
        var segment = [Float](repeating: 0, count: size)
        var evenIn = [Float](repeating: 0, count: half)
        var oddIn = [Float](repeating: 0, count: half)
        var realOut = [Float](repeating: 0, count: half)
        var imagOut = [Float](repeating: 0, count: half)
        for frame in 0..<frames {
            let start = frame * hop
            padded.withUnsafeBufferPointer { source in
                vDSP_vmul(source.baseAddress! + start, 1, window, 1, &segment, 1, vDSP_Length(size))
            }
            for k in 0..<half {
                evenIn[k] = segment[2 * k]
                oddIn[k] = segment[2 * k + 1]
            }
            vDSP_DFT_Execute(setup, evenIn, oddIn, &realOut, &imagOut)
            // The real-input transform returns twice the transform, with the
            // Nyquist bin packed into the first imaginary slot.
            let base = frame * bins
            power[base] = realOut[0] * realOut[0] / 4
            power[base + half] = imagOut[0] * imagOut[0] / 4
            for k in 1..<half {
                power[base + k] = (realOut[k] * realOut[k] + imagOut[k] * imagOut[k]) / 4
            }
        }

        var melEnergies = [Float](repeating: 0, count: frames * mels)
        vDSP_mmul(power, 1, filtersByBin, 1, &melEnergies, 1, vDSP_Length(frames), vDSP_Length(mels), vDSP_Length(bins))
        var guardValue = settings.logGuard
        vDSP_vsadd(melEnergies, 1, &guardValue, &melEnergies, 1, vDSP_Length(melEnergies.count))
        var logCount = Int32(melEnergies.count)
        vvlogf(&melEnergies, melEnergies, &logCount)

        var features = [Float](repeating: 0, count: frameCapacity * mels)
        guard validFrames > 0 else { return (features, 0) }
        for band in 0..<mels {
            var sum: Double = 0
            for frame in 0..<validFrames { sum += Double(melEnergies[frame * mels + band]) }
            let mean = sum / Double(validFrames)
            var squares: Double = 0
            for frame in 0..<validFrames {
                let difference = Double(melEnergies[frame * mels + band]) - mean
                squares += difference * difference
            }
            let deviation = validFrames > 1 ? (squares / Double(validFrames - 1)).squareRoot() : 0
            let scale = 1 / (deviation + Double(settings.normalizeEpsilon))
            for frame in 0..<validFrames {
                features[frame * mels + band] = Float((Double(melEnergies[frame * mels + band]) - mean) * scale)
            }
        }
        return (features, validFrames)
    }
}

/// Normal noise from a fixed seed, so the same audio always gives the same
/// features.
struct GaussianNoise {
    private var state: UInt64
    private var spare: Float?

    init(seed: UInt64) {
        state = seed &+ 0x9E37_79B9_7F4A_7C15
    }

    private mutating func uniform() -> Double {
        // SplitMix64.
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return (Double(z >> 11) + 0.5) / Double(1 << 53)
    }

    mutating func next() -> Float {
        if let spare {
            self.spare = nil
            return spare
        }
        let radius = (-2 * log(uniform())).squareRoot()
        let angle = 2 * Double.pi * uniform()
        spare = Float(radius * sin(angle))
        return Float(radius * cos(angle))
    }
}
