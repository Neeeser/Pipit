import Foundation
import PipitAudio
import PipitCore
import PipitLocalAI
import PipitSpeakers

// Developer tooling. Not part of the application bundle and not something a user
// ever runs: this is how the numbers the local stack ships against get checked
// again, on this machine, against audio somebody is allowed to use.
//
//   pipit-eval asr       --audio FILE [--engine whisper|parakeet|cohere|cohere-2-nano|cohere-2]
//   pipit-eval align     --audio FILE --transcript FILE
//   pipit-eval diarize   --audio FILE [--fa 0.07 --fa 0.20] [--speakers N]
//   pipit-eval diarize   --audio FILE --diarizer nemotron3 [--embed] [--json OUT]
//   pipit-eval identity  --audio FILE [--audio FILE ...]
//   pipit-eval voice-bench [--live-only [--seconds N]] [--out FILE]
//   pipit-eval voices
//   pipit-eval gate      --meeting DIR
//   pipit-eval echo      --meeting DIR [--json OUT] [--offset SECONDS] [--full-id]
//   pipit-eval reprocess --meeting DIR [--recognize] [--support DIR] [--backups DIR] [--engine ENGINE]
//                        [--attribution current|diarizer-names|sensor-first|strict-names]
//   pipit-eval bench     [--suite ami-core|calls] [--engine parakeet ...] [--diarizer local]
//   pipit-eval summaries --model ollama:qwen3.5:4b [--model openai:gpt-6-luna ...]
//   pipit-eval rewrite-summary --meeting DIR [--model openai:gpt-6-luna]
//   pipit-eval live      --meeting DIR --engine ENGINE[-clean] [--pace 1] [--seconds N] [--show-text] [--json OUT]
//
// The audio never leaves the machine and nothing here writes to a meeting.
// `summaries` sends public corpus transcripts to the models it is told to score
// and to its judge, which may be a cloud provider.

struct Arguments {
    var command: String
    var audio: [URL] = []
    var liveVoicesOnly = false
    var acousticScalings: [Double] = []
    var speakerCount: Int?
    var engine = "whisper"
    var transcript: URL?
    var meeting: URL?
    var json: URL?
    /// `aec` only: the microphone recording and the call audio that was played.
    var microphone: URL?
    var reference: URL?
    /// Replaces the reference offset the manifest holds, for measuring a
    /// misaligned pair on purpose. `echo` only.
    var referenceOffset: Double?
    /// Prints the meeting's full identifier, title slug and all, instead of
    /// the content-free one. For a run whose output stays on this Mac.
    var fullIdentifier = false
    /// `reprocess` only: read voice memory so known voices are named.
    var recognize = false
    /// How the meeting client's speaker record and the diarizer share the call
    /// audio. `bench` and `reprocess` only; the application always runs `current`.
    var attribution = SensorAttributionMode.current
    /// `reprocess` only: where the derived files go before they are removed.
    var backups: URL?
    /// `reprocess` only: the local engine to run in place of the one the
    /// support folder's settings name. Settings never decode to a retired
    /// engine, so this is how a reprocess runs one.
    var reprocessEngine: LocalTranscriptionModel?
    /// `live` and `live-session` only: the engine `--engine` names, and whether
    /// its `-clean` suffix asked for cleaned wording.
    var liveSessionEngine = LocalTranscriptionModel.whisper
    var liveSessionWording = TranscriptWording.verbatim
    var applicationSupport: URL
    var bench: BenchCommand.Options
    var summaries = SummaryEvalCommand.Options()
    /// Only recorded speed (1) supports speaker and delay measurements.
    var pace = 0.0
    var checkReplay = false
    var limitSeconds: Double?
    var showText = false
    var cleanedMic = false
    /// `diarize --diarizer nemotron3` only: also run the voice-vector pass.
    var embedVectors = false
    var maximumPhraseSeconds: Double?

    /// Bench flags that take no value.
    static var benchSwitches: [String: WritableKeyPath<BenchCommand.Options, Bool>] {
        [
            "--keep-scratch": \.keepScratch,
            "--resume": \.resume,
            "--allow-missing-baseline": \.allowMissingBaseline,
            "--live-phrases": \.livePhrases,
            "--live-sliding": \.liveSliding,
            "--live-unified": \.liveUnified,
            "--live-engine": \.liveEngine,
        ]
    }

    /// Flags of the other commands that take no value.
    static let switches: Set<String> = [
        "--check-replay", "--full-id", "--recognize", "--show-text", "--cleaned-mic", "--embed", "--live-only",
    ]

    /// The voice benchmark needs disjoint recordings and a fixed enrolment
    /// roster. Reject input overrides rather than silently ignoring them.
    private static func validVoiceFlag(_ flag: String, command: String) -> Bool {
        guard command == "voice-bench" else { return flag != "--live-only" }
        return ["--out", "--support", "--audio-dir", "--live-only", "--seconds"].contains(flag)
    }

    /// The commands that act on `--attribution`.
    static let attributionCommands: Set<String> = ["bench", "reprocess"]

    /// Why `--attribution` cannot go with `command`, or nil where it can. A
    /// command that ignored it would run as `current` and look as though it had
    /// run the mode asked for.
    static func attributionRefusal(command: String) -> String? {
        attributionCommands.contains(command)
            ? nil
            : "--attribution applies to \(attributionCommands.sorted().joined(separator: " and ")) only, not \(command)"
    }

    private static func refuseMisplacedAttribution(_ mode: SensorAttributionMode?, command: String) {
        guard mode != nil, let message = attributionRefusal(command: command) else { return }
        note(message)
        exit(2)
    }

    /// `--embed` measures the pass after a Nemotron run, so anywhere else it
    /// would be ignored and the run written down as having included it.
    private static func refuseMisplacedEmbed(_ embed: Bool, command: String, diarizer: String) {
        guard embed, command != "diarize" || !diarizer.hasPrefix("nemotron3") else { return }
        note("--embed applies to diarize --diarizer nemotron3 only")
        exit(2)
    }

    /// Reads `--attribution MODE` out of the arguments and removes it, so the
    /// loop below keeps its size. An unknown mode stops the run: a dropped one
    /// would measure `current` and be written down as the mode asked for. Nil
    /// where the flag was not given.
    private static func takeAttribution(from raw: inout [String]) -> SensorAttributionMode? {
        guard let index = raw.firstIndex(of: "--attribution") else { return nil }
        guard index + 1 < raw.count, let mode = SensorAttributionMode(rawValue: raw[index + 1]) else {
            note(
                "--attribution takes one of "
                    + SensorAttributionMode.allCases.map(\.rawValue).joined(separator: ", "))
            exit(2)
        }
        raw.removeSubrange(index...(index + 1))
        return mode
    }

    /// The engine an `--engine` value names, with the wording its `-clean`
    /// suffix asks for; nil when no engine has that name.
    static func localEngine(_ value: String) -> (LocalTranscriptionModel, TranscriptWording)? {
        let clean = value.hasSuffix("-clean")
        guard let model = LocalTranscriptionModel(rawValue: clean ? String(value.dropLast("-clean".count)) : value)
        else { return nil }
        return (model, clean ? .clean : .verbatim)
    }

    /// Resolves `--engine` for the commands that run one local engine. False
    /// when the name is no engine, or `live` and `live-session` are given none:
    /// a misspelling is refused rather than dropped or defaulted, since it
    /// would run another engine and be written down as the one asked for.
    private mutating func readEngine(command: String, named: String?) -> Bool {
        switch command {
        case "reprocess":
            guard let named else { return true }
            guard let model = LocalTranscriptionModel(rawValue: named) else { return false }
            reprocessEngine = model
        case "live", "live-session":
            // Required: the default engine is not one anybody chose, and a run
            // would be written down as measuring it.
            guard let named, let resolved = Self.localEngine(named) else { return false }
            (liveSessionEngine, liveSessionWording) = resolved
        default:
            break
        }
        return true
    }

    init?(_ arguments: [String]) {
        var raw = arguments
        let requested = Self.takeAttribution(from: &raw)
        attribution = requested ?? .current
        guard let command = raw.first else { return nil }
        self.command = command
        Self.refuseMisplacedAttribution(requested, command: command)
        var support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pipit", isDirectory: true)
        var benchOptions = BenchCommand.Options(applicationSupport: support)
        benchOptions.attribution = attribution
        var engines: [String] = []
        var switchedOn: Set<String> = []
        var index = 1
        while index < raw.count {
            let flag = raw[index]
            index += 1
            guard Self.validVoiceFlag(flag, command: command) else { return nil }
            // Flags that take no value, read before the value is demanded: a
            // trailing --keep-scratch would otherwise fall off the end and be
            // dropped without a word.
            if let option = Self.benchSwitches[flag] {
                benchOptions[keyPath: option] = true
                continue
            }
            if Self.switches.contains(flag) {
                switchedOn.insert(flag)
                continue
            }
            if flag == "--no-judge" {
                summaries.judge = nil
                continue
            }
            // Every flag left takes a value. A trailing one used to fall off
            // the end and be dropped without a word, so `--offset` written last
            // measured the pair the manifest lines up and would have been
            // written down as a measurement of a misaligned one.
            guard index < raw.count else { return nil }
            let value = raw[index]
            index += 1
            switch flag {
            case "--audio": audio.append(URL(fileURLWithPath: value))
            case "--fa": if let scaling = Double(value) { acousticScalings.append(scaling) }
            case "--speakers": speakerCount = Int(value)
            case "--engine":
                engine = value
                engines.append(value)
            case "--transcript": transcript = URL(fileURLWithPath: value)
            case "--meeting": meeting = URL(fileURLWithPath: value)
            case "--json": json = URL(fileURLWithPath: value)
            case "--mic": microphone = URL(fileURLWithPath: value)
            case "--reference": reference = URL(fileURLWithPath: value)
            case "--backups": backups = URL(fileURLWithPath: value)
            // Refused rather than dropped. A dropped --offset would measure
            // the pair as the manifest lines it up and be written down as a
            // measurement of a misaligned one.
            case "--offset":
                guard let seconds = Double(value) else { return nil }
                referenceOffset = seconds
            case "--support": support = URL(fileURLWithPath: value)
            case "--pace":
                guard let speed = Double(value), speed.isFinite, speed >= 0 else { return nil }
                pace = speed
            case "--max-phrase":
                guard let seconds = Double(value), seconds > 0 else { return nil }
                maximumPhraseSeconds = seconds
            case "--seconds":
                guard let seconds = Double(value), seconds.isFinite, seconds > 0,
                    command != "voice-bench" || (raw.contains("--live-only") && seconds >= 1)
                else { return nil }
                limitSeconds = seconds
            case "--suite": benchOptions.suite = value
            case "--case": benchOptions.meetings.append(value)
            case "--truth": benchOptions.truthFiles.append(URL(fileURLWithPath: value))
            case "--diarizer": benchOptions.diarizer = value
            case "--benchmarks": benchOptions.benchmarks = URL(fileURLWithPath: value)
            case "--audio-dir": benchOptions.audioDirectory = URL(fileURLWithPath: value)
            case "--out": benchOptions.out = URL(fileURLWithPath: value)
            case "--baseline": benchOptions.baseline = URL(fileURLWithPath: value)
            case "--repeats":
                benchOptions.repeats = max(1, Int(value) ?? 1)
                summaries.repeats = benchOptions.repeats
            default:
                guard summaries.read(flag, value) else { return nil }
            }
        }
        applicationSupport = support
        fullIdentifier = switchedOn.contains("--full-id")
        recognize = switchedOn.contains("--recognize")
        showText = switchedOn.contains("--show-text")
        cleanedMic = switchedOn.contains("--cleaned-mic")
        liveVoicesOnly = switchedOn.contains("--live-only")
        embedVectors = switchedOn.contains("--embed")
        Self.refuseMisplacedEmbed(embedVectors, command: command, diarizer: benchOptions.diarizer)
        // `bench` takes engines repeatably; the single-engine commands read the
        // last one, which is what `--engine` meant before.
        benchOptions.engines = engines
        benchOptions.applicationSupport = support
        bench = benchOptions
        summaries.meetings = benchOptions.meetings
        summaries.out = benchOptions.out
        summaries.benchmarks = benchOptions.benchmarks.appendingPathComponent("summaries", isDirectory: true)
        checkReplay = switchedOn.contains("--check-replay")
        guard validReplayOptions(explicitPace: raw.contains("--pace")),
            readEngine(command: command, named: engines.last)
        else { return nil }
    }

    private func validReplayOptions(explicitPace: Bool) -> Bool {
        if checkReplay && (command != "live-session" || explicitPace) {
            note("Use live-session --check-replay without --pace. The check sets both speeds.")
            return false
        }
        guard command == "live-session" else { return true }
        if recognize && (pace != 1 || !bench.truthFiles.isEmpty) {
            note("Use --pace 1 with --recognize on a recording without --truth.")
            return false
        }
        return bench.truthFiles.count <= 1
    }
}

func note(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

/// Peak resident set size, so a run reports the high-water mark rather than
/// whatever happens to be resident when it finishes.
func peakResidentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
        MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
    )
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.resident_size_max : 0
}

func megabytes(_ bytes: UInt64) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }

func usage() -> Never {
    note(
        """
        usage:
          pipit-eval asr      --audio FILE [--audio FILE ...] [--engine whisper|parakeet|cohere|cohere-2-nano|cohere-2]
                              # cohere-2-nano and cohere-2 take a -clean suffix for the cleaned-up transcript
                                 [--json OUT]   # every file, with word timings
          pipit-eval aec      --mic FILE --reference FILE --out FILE [--offset SECONDS]
                                 [--json OUT]
          pipit-eval align    --audio FILE --transcript FILE
          pipit-eval diarize  --audio FILE [--fa 0.07 --fa 0.20] [--speakers N]
          pipit-eval diarize  --audio FILE --diarizer nemotron3 [--embed] [--json OUT]
          pipit-eval identity --audio FILE [--audio FILE ...]
          pipit-eval voice-bench [--live-only [--seconds N]] [--out FILE] [--audio-dir DIR] [--support DIR]
          pipit-eval voices
          pipit-eval gate     --meeting MEETING_FOLDER
          pipit-eval echo     --meeting MEETING_FOLDER [--json OUT] [--offset SECONDS]
                                 [--full-id]
          pipit-eval reanalyze --meeting MEETING_FOLDER [--speakers N] [--support DIR]
                                 # reads that folder's settings and voice memory and
                                 # writes to them, so point it at a copy
          pipit-eval reprocess --meeting MEETING_FOLDER [--recognize] [--backups DIR]
                                 [--engine parakeet|cohere-2|whisper|...]
                                 [--attribution current|diarizer-names|sensor-first|strict-names]
                                 [--support DIR]   # a copy of the meeting keeps its
                                 # identifier, so point this away from the app's own
                                 # store before reprocessing one
          pipit-eval bench    [--suite NAME] [--case MEETING] [--truth FILE]
                                 [--engine parakeet|cohere|whisper|<cloud model>]...
                                 [--diarizer local|vbx|lseend|nemotron3|cloud] [--out FILE] [--baseline FILE]
                                 [--allow-missing-baseline] [--audio-dir DIR]
                                 [--repeats N] [--keep-scratch] [--resume]
                                 [--attribution current|diarizer-names|sensor-first|strict-names]
          pipit-eval summaries --model PROVIDER:MODEL [--model ...] [--case MEETING ...]
                                 [--repeats N] [--instructions FILE] [--context TOKENS]
                                 [--judge PROVIDER:MODEL | --no-judge] [--out DIR]
                                 [--embedder local:HF_MODEL | ollama:MODEL]
                                 # providers: openai, openrouter, ollama, custom:<url>|<model>
          pipit-eval rewrite-summary --meeting MEETING_FOLDER [--model PROVIDER:MODEL]
                                 [--backups DIR]   # writes summary.md and raw/summary.json
                                 # again, after copying both to the backups folder
                continue
            }
                                 [--live-phrases | --live-sliding | --live-unified | --live-engine]
          pipit-eval live     --meeting MEETING_FOLDER --engine ENGINE[-clean] [--pace 1] [--seconds N]
                                 [--cleaned-mic] [--max-phrase SECONDS] [--show-text] [--json OUT]
                                 # replays a meeting through the live transcript;
                                 # --show-text and --json carry meeting text
          pipit-eval live-session --meeting MEETING_FOLDER --engine ENGINE[-clean] [--pace 1 | --check-replay]
                                 [--seconds N] [--recognize] [--support DIR] [--show-text]
          pipit-eval live-session --meeting CALL_CASE_FOLDER --truth REFERENCE.json --engine ENGINE[-clean]
                                 [--seconds N] [--pace 1 | --check-replay] [--show-text]
                                 # ENGINE is apple, parakeet, cohere-2-nano or cohere-2;
                                 # -clean leaves out hesitations (Cohere only).
                                 # Speaker labels, --recognize and live delays require --pace 1.
                                 # --check-replay compares normal and fast playback of a call
                                 # with more than ten minutes of remote audio.
        """)
    exit(2)
}

guard let arguments = Arguments(Array(CommandLine.arguments.dropFirst())) else { usage() }

let manager = LocalModelManager(applicationSupport: arguments.applicationSupport)

switch arguments.command {
case "asr":
    guard let audio = arguments.audio.first else { usage() }
    let backend: any TranscriptionBackend
    switch arguments.engine {
    case "whisper":
        _ = try await manager.install(units: [.whisper])
        backend = WhisperTranscriptionBackend(models: manager)
    case "parakeet":
        _ = try await manager.install(units: [.parakeet])
        backend = ParakeetTranscriptionBackend(models: manager)
    case "cohere":
        _ = try await manager.install(units: [.cohere])
        backend = CohereTranscriptionBackend(models: manager)
    case "cohere-2-nano", "cohere-2-nano-clean", "cohere-2", "cohere-2-clean":
        let model: LocalTranscriptionModel = arguments.engine.hasPrefix("cohere-2-nano") ? .cohere2Nano : .cohere2
        _ = try await manager.install(units: [model == .cohere2 ? .cohere2 : .cohere2Nano])
        backend = CohereTranscribe2TranscriptionBackend(
            models: manager, model: model, wording: arguments.engine.hasSuffix("-clean") ? .clean : .verbatim)
    default:
        usage()
    }
    // A batch: every file through the one loaded model, written as JSON with
    // word timings, so a harness scoring hundreds of clips pays the model
    // load once.
    if let json = arguments.json {
        var results: [AsrBatchResult] = []
        for file in arguments.audio {
            let output = try await backend.transcribe(audio: file) { _ in }
            results.append(AsrBatchResult(file: file.path, output: output))
            note("asr: \(file.lastPathComponent) \(output.wordCount) words")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(results).write(to: json, options: .atomic)
        print("wrote           \(json.path) (\(results.count) files)")
        break
    }
    let seconds = MonoAudioDecoder.durationSeconds(audio)
    let started = Date()
    let output = try await backend.transcribe(audio: audio) { _ in }
    let elapsed = Date().timeIntervalSince(started)
    print("engine          \(backend.identifier)")
    print("file            \(audio.lastPathComponent)")
    print("audio           \(String(format: "%.1f", seconds))s")
    print("processing      \(String(format: "%.1f", elapsed))s")
    print("RTFx            \(String(format: "%.1f", seconds / max(elapsed, 0.001)))")
    print("segments        \(output.segments.count)")
    print("words           \(output.wordCount)")
    print("word timings    \(output.hasWordTimings)")
    print("peak resident   \(megabytes(peakResidentBytes()))")
    print("---")
    print(output.text)

case "align":
    guard let audio = arguments.audio.first, let transcriptURL = arguments.transcript else { usage() }
    let text = try String(contentsOf: transcriptURL, encoding: .utf8)
    _ = try await manager.install(units: [.ctcAligner])
    let seconds = MonoAudioDecoder.durationSeconds(audio)
    let started = Date()
    let segments = try await CtcTranscriptAligner(models: manager).align(audio: audio, text: text)
    let elapsed = Date().timeIntervalSince(started)
    let wordCount = segments.reduce(0) { $0 + ($1.words?.count ?? 0) }
    let inputWords = text.split(whereSeparator: \.isWhitespace).count
    print("file            \(audio.lastPathComponent)")
    print("audio           \(String(format: "%.1f", seconds))s")
    print("processing      \(String(format: "%.1f", elapsed))s")
    print("RTFx            \(String(format: "%.1f", seconds / max(elapsed, 0.001)))")
    print("input words     \(inputWords)")
    print("aligned words   \(wordCount)")
    print("segments        \(segments.count)")
    for segment in segments {
        print(String(format: "%8.2f –%8.2f  %@", segment.start, segment.end, segment.text))
        for word in segment.words ?? [] {
            print(String(format: "    %7.2f –%7.2f %@", word.start, word.end, word.text))
        }
    }

case "diarize":
    guard let audio = arguments.audio.first else { usage() }
    if arguments.bench.diarizer.hasPrefix("nemotron3") {
        // Nemotron takes no acoustic scaling and no speaker count, and a run
        // that ignored them would be written down as having used them.
        guard arguments.acousticScalings.isEmpty, arguments.speakerCount == nil else {
            note("--fa and --speakers apply to the clusterer, not --diarizer nemotron3")
            exit(2)
        }
        try await NemotronDiarizeCommand.run(
            audio: audio, manager: manager,
            preset: BenchCommand.nemotron3Preset(for: arguments.bench.diarizer),
            embed: arguments.embedVectors, json: arguments.json)
        break
    }
    _ = try await manager.install(units: [.diarizer])
    let scalings =
        arguments.acousticScalings.isEmpty
        ? [LocalDiarizationTuning.libraryDefaultWarmStartFa, LocalDiarizationTuning.warmStartFa]
        : arguments.acousticScalings
    let seconds = MonoAudioDecoder.durationSeconds(audio)
    print("file            \(audio.lastPathComponent)  \(String(format: "%.1f", seconds))s")
    print("")
    print("  Fa     speakers   segments   speech      RTFx   longest cluster")
    var byScaling: [Double: DiarizationOutput] = [:]
    for scaling in scalings {
        let started = Date()
        let output = try await manager.evaluateDiarization(
            audio: audio, warmStartFa: scaling, speakerCount: arguments.speakerCount
        )
        let elapsed = Date().timeIntervalSince(started)
        byScaling[scaling] = output
        let speech = output.intervals.reduce(0) { $0 + $1.duration }
        let longest = output.clusters.map(\.speechSeconds).max() ?? 0
        print(
            String(
                format: "  %-6.2f %8d   %8d   %6.1fs   %5.1f   %5.1fs",
                scaling, output.speakerCount, output.intervals.count, speech,
                seconds / max(elapsed, 0.001), longest
            ))
    }
    // How differently the two configurations attributed the same timeline. A
    // large disagreement is the point of the comparison, not a fault.
    if scalings.count == 2,
        let first = byScaling[scalings[0]], let second = byScaling[scalings[1]]
    {
        // Frames first, then the mapping that explains most of them. Choosing
        // each cluster's counterpart on first sight credited that frame whatever
        // it was, and never checked the mapping was one-to-one, so two clusters
        // collapsing into one at the higher value counted as complete agreement:
        // the metric was blind to a merge in exactly one direction.
        let step = 0.1
        var frames: [String: [String: Double]] = [:]
        var compared = 0.0
        var position = 0.0
        while position < seconds {
            let left = first.intervals.first { position >= $0.start && position < $0.end }?.clusterID
            let right = second.intervals.first { position >= $0.start && position < $0.end }?.clusterID
            if let left, let right {
                compared += step
                frames[left, default: [:]][right, default: 0] += step
            }
            position += step
        }
        // Each left cluster keeps its majority counterpart, and a right cluster
        // may be claimed only once: whatever is left over is disagreement, which
        // is what a split or a merge should read as.
        var agreed = 0.0
        var taken: Set<String> = []
        let ranked = frames.sorted { ($0.value.values.max() ?? 0) > ($1.value.values.max() ?? 0) }
        for (_, counterparts) in ranked {
            let best =
                counterparts
                .filter { !taken.contains($0.key) }
                .max { $0.value < $1.value }
            guard let best else { continue }
            taken.insert(best.key)
            agreed += best.value
        }
        print("")
        print(
            String(
                format: "  frames both labelled: %.0fs, consistent mapping on %.1f%%",
                compared, compared > 0 ? agreed / compared * 100 : 0
            ))
    }
    print("")
    print("  production default is Fa=\(LocalDiarizationTuning.warmStartFa)")

case "identity":
    guard !arguments.audio.isEmpty else { usage() }
    _ = try await manager.install(units: [.diarizer])
    // Each file is treated as one speaker, which is what an enrolment clip is.
    var vectors: [(String, [Float])] = []
    for file in arguments.audio {
        guard let sample = try await manager.embedSingleSpeaker(audio: file) else {
            note("no speech in \(file.lastPathComponent)")
            continue
        }
        vectors.append((file.deletingPathExtension().lastPathComponent, sample.vector))
        print(
            String(
                format: "%-28s %6.1fs speech", (file.lastPathComponent as NSString).utf8String!,
                sample.speechSeconds
            ))
    }
    guard vectors.count > 1 else { break }
    print("")
    print("pairwise cosine similarity")
    for outer in 0..<vectors.count {
        for inner in (outer + 1)..<vectors.count {
            let score = VoiceVector.cosine(vectors[outer].1, vectors[inner].1)
            let policy = SpeakerResolutionPolicy.shipping
            let verdict =
                score >= policy.namedHighScore
                ? "would name"
                : (score >= policy.mediumScore ? "would suggest" : "unknown")
            print(
                String(
                    format: "  %-20s %-20s %.3f  %@",
                    (vectors[outer].0 as NSString).utf8String!,
                    (vectors[inner].0 as NSString).utf8String!, score, verdict
                ))
        }
    }
    print("")
    print(
        "  thresholds: name at >= \(SpeakerResolutionPolicy.shipping.namedHighScore) with margin"
            + " >= \(SpeakerResolutionPolicy.shipping.namedHighMargin) and"
            + " >= \(Int(SpeakerResolutionPolicy.shipping.namedHighSpeechSeconds))s of speech")

case "voice-bench":
    do {
        try await VoiceBenchCommand.run(
            arguments.bench, manager: manager, liveOnly: arguments.liveVoicesOnly, limit: arguments.limitSeconds)
    } catch {
        note("voice-bench: \(error)")
        exit(1)
    }

case "voices":
    let store = try SpeakerStore(
        url: SpeakerStore.defaultURL(applicationSupport: arguments.applicationSupport)
    )
    let statistics = try await store.statistics()
    print("named people      \(statistics.namedPeople)")
    print("recurring voices  \(statistics.recurringVoices)")
    print("candidates        \(statistics.candidateVoices)")
    print("embeddings        \(statistics.embeddings)")
    print("database          \(megabytes(UInt64(max(0, statistics.storageBytes))))")
    print("")
    let profiles = try await store.searchableProfiles(model: .fluidAudioOffline)
    for profile in profiles.sorted(by: { $0.identity.resolvedName < $1.identity.resolvedName }) {
        print(
            String(
                format: "  %-24s %@", (profile.identity.resolvedName as NSString).utf8String!,
                profile.status.summary
            ))
    }
    // The measurement that matters at scale: how close the two nearest profiles
    // are, because that is the margin an automatic name has to clear.
    var worst = (score: 0.0, pair: ("", ""))
    for outer in 0..<profiles.count {
        for inner in (outer + 1)..<profiles.count {
            let score = VoiceVector.cosine(profiles[outer].centroid, profiles[inner].centroid)
            if score > worst.score {
                worst = (score, (profiles[outer].identity.resolvedName, profiles[inner].identity.resolvedName))
            }
        }
    }
    if worst.score > 0 {
        print("")
        print(
            String(
                format: "closest pair      %@ and %@ at %.3f",
                worst.pair.0, worst.pair.1, worst.score
            ))
    }

case "gate":
    guard let folder = arguments.meeting else { usage() }
    let code = await GateCommand.run(
        meeting: folder, applicationSupport: arguments.applicationSupport
    )
    if code != 0 { exit(code) }

case "aec":
    guard let microphone = arguments.microphone, let reference = arguments.reference,
        let output = arguments.bench.out
    else { usage() }
    let code = AecCommand.run(
        microphone: microphone, reference: reference, output: output,
        referenceOffset: arguments.referenceOffset, json: arguments.json
    )
    if code != 0 { exit(code) }

case "echo":
    guard let folder = arguments.meeting else { usage() }
    let code = await EchoCommand.run(
        meeting: folder, applicationSupport: arguments.applicationSupport, json: arguments.json,
        referenceOffset: arguments.referenceOffset, fullIdentifier: arguments.fullIdentifier
    )
    if code != 0 { exit(code) }

case "reprocess":
    guard let folder = arguments.meeting else { usage() }
    let code = await ReprocessCommand.run(
        meeting: folder, applicationSupport: arguments.applicationSupport,
        backups: arguments.backups
            ?? arguments.applicationSupport
            .appendingPathComponent("Backups", isDirectory: true),
        recognize: arguments.recognize, attribution: arguments.attribution,
        engine: arguments.reprocessEngine
    )
    if code != 0 { exit(code) }

case "reanalyze":
    guard let folder = arguments.meeting else { usage() }
    let code = await ReanalyzeCommand.run(
        meeting: folder, applicationSupport: arguments.applicationSupport,
        speakerCount: arguments.speakerCount
    )
    if code != 0 { exit(code) }

case "live":
    guard let folder = arguments.meeting else { usage() }
    let code = await LiveCommand.run(
        LiveCommand.Options(
            meeting: folder, applicationSupport: arguments.applicationSupport,
            pace: arguments.pace, limitSeconds: arguments.limitSeconds,
            showText: arguments.showText, json: arguments.json, cleanedMic: arguments.cleanedMic,
            engine: arguments.liveSessionEngine,
            maximumPhraseSeconds: arguments.maximumPhraseSeconds,
            wording: arguments.liveSessionWording
        ))
    if code != 0 { exit(code) }

case "live-session":
    guard let folder = arguments.meeting else { usage() }
    let code = await LiveSessionCommand.run(
        LiveSessionCommand.Options(
            meeting: folder, applicationSupport: arguments.applicationSupport,
            engine: arguments.liveSessionEngine,
            wording: arguments.liveSessionWording,
            pace: arguments.pace, limitSeconds: arguments.limitSeconds, recognize: arguments.recognize,
            truth: arguments.bench.truthFiles.first, showText: arguments.showText,
            checkReplay: arguments.checkReplay
        ))
    if code != 0 { exit(code) }

case "bench":
    let code = await BenchCommand.run(arguments.bench)
    if code != 0 { exit(code) }

case "rewrite-summary":
    guard let folder = arguments.meeting else { usage() }
    let code = await RewriteSummaryCommand.run(
        meeting: folder, model: arguments.summaries.models.first ?? "openai:gpt-6-luna",
        backups: arguments.backups
            ?? arguments.applicationSupport.appendingPathComponent("Backups", isDirectory: true)
    )
    if code != 0 { exit(code) }

case "summaries":
    let code = await SummaryEvalCommand.run(arguments.summaries)
    if code != 0 { exit(code) }

default:
    usage()
}
