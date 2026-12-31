import CryptoKit
import FluidAudio
import Foundation
import PipitAudio
import PipitBench
import PipitCore
import PipitIntegrations
import PipitLocalAI
import PipitServices

/// The benchmark harness.
///
/// Each case imports a window of a published recording through the real
/// `AudioImporter`, runs the real `ProcessingPipeline` over it with the
/// configured backends, and scores the meeting folder that comes out. Nothing
/// here reimplements a pipeline stage, which is the point: a number from the
/// harness is a number from the application.
///
/// The `calls` suite imports a simulated call instead: a microphone track and a
/// remote track, as a `.genericCall` meeting, so the echo canceller and the
/// local-person rules run as they do in a recording.
enum BenchCommand {
    struct Options {
        var suite = "ami-core"
        var meetings: [String] = []
        var truthFiles: [URL] = []
        var engines: [String] = []
        var diarizer = "local"
        var benchmarks = URL(fileURLWithPath: "Benchmarks", isDirectory: true)
        var audioDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/pipit-bench", isDirectory: true)
        var out: URL?
        var baseline: URL?
        var applicationSupport: URL
        /// How many times each case runs. A local decode varies run to run, by
        /// 6.6 points on one observed case, because an alignment refusal
        /// happens or does not; one sample cannot tell that apart from a
        /// change in the code.
        var repeats = 1
        /// Keep each run's meeting folder instead of deleting it. A failed case
        /// is unreadable without the transcript, the manifest and the raw
        /// output it produced.
        var keepScratch = false
        /// Re-read `--out` and run only what it does not already hold. This is
        /// what lets a multi-hour engine survive a killed session: relaunch
        /// with the same command and the recorded rows are kept, not re-paid.
        var resume = false
        /// Let a case without a baseline entry pass with only the repeat
        /// ratchet. Off, a gated run fails on the missing entry itself, so a
        /// suite cannot silently regress on a case nobody recorded.
        var allowMissingBaseline = false
        /// Run Parakeet phrase by phrase, cut at pauses the way the live
        /// transcript cuts them, instead of over the whole track.
        var livePhrases = false
        /// Run Parakeet through FluidAudio's sliding-window streamer.
        var liveSliding = false
        /// Run Parakeet Unified through FluidAudio's streaming manager in
        /// place of Parakeet TDT.
        var liveUnified = false
        /// Run the live engine the app uses during a call, for `--engine
        /// apple` or `--engine parakeet`, in place of the after-call pass.
        var liveEngine = false
        /// How the meeting client's speaker record and the diarizer share the
        /// call audio, for a simulated call that carries a sensor record.
        var attribution = SensorAttributionMode.current
    }

    /// Where a kept scratch directory goes: beside `--out` when there is one,
    /// otherwise `bench-scratch` in the working directory, which is the
    /// repository root under `scripts/eval.sh` and is gitignored under that
    /// name.
    static func keepDirectory(_ options: Options) -> URL {
        if let out = options.out { return out.deletingLastPathComponent() }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("bench-scratch", isDirectory: true)
    }

    /// One case, one configuration.
    struct Case {
        var truth: BenchTruth
        var truthPath: URL
        var audio: URL
        /// Set on a simulated two-track call: the folder `generate.py` wrote
        /// its `mic.wav`, `remote.wav` and `case.json` into. `audio` is then
        /// the description file, which is what has to exist.
        var callDirectory: URL?
    }

    /// The row shape lives in `PipitBench` so tests can decode a results
    /// file and pin the resume rule.
    typealias Row = BenchRow

    /// Which backend an --engine value names.
    ///
    /// A value is a local engine, one of the cloud transcription models, or a
    /// custom cloud identifier written with the `cloud:` prefix. Anything else
    /// is a typo and stops the run: silently routing "parkeet" to the cloud
    /// produced a row labelled with a model nothing ran.
    enum Engine: Equatable {
        case local(LocalTranscriptionModel)
        case cloud(String)
        /// A model run by `Benchmarks/engines/transcribe_file.py`, written
        /// `external:<name>`. See `ExternalTranscriptionBackend`.
        case external(String)

        /// What the row, the baseline key and the table call it.
        var name: String {
            switch self {
            case .local(let model): model.rawValue
            case .cloud(let model): model
            case .external(let name): name
            }
        }

        var isCloud: Bool {
            if case .cloud = self { return true }
            return false
        }

        static func parse(_ value: String) -> Engine? {
            if let model = LocalTranscriptionModel(rawValue: value) { return .local(model) }
            if value.hasPrefix("cloud:") {
                let model = String(value.dropFirst("cloud:".count))
                return model.isEmpty ? nil : .cloud(model)
            }
            if AIModelSettings.transcriptionChoices.contains(value) { return .cloud(value) }
            if value.hasPrefix("external:") {
                let name = String(value.dropFirst("external:".count))
                return name.isEmpty ? nil : .external(name)
            }
            return nil
        }

        static var valid: String {
            (LocalTranscriptionModel.allCases.map(\.rawValue)
                + AIModelSettings.transcriptionChoices
                + ["cloud:<model>", "external:<engine>"]).joined(separator: ", ")
        }
    }

    static func settings(engine: Engine, diarizer: String) -> AppSettings {
        var settings = AppSettings()
        // The transcript is the measurement. Everything else costs money and
        // changes nothing the scorer reads.
        settings.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false,
            generateSummary: false, suggestSpeakers: false
        )
        // A benchmark must not write into the person's voice memory, and a
        // profile learned from AMI audio would follow them into real meetings.
        settings.processing.speakers = SpeakerRecognitionSettings(
            recognizeKnownVoices: false, rememberRecurringVoices: false,
            learnMyVoice: false, learnFromCorrections: false
        )
        switch engine {
        case .cloud(let model):
            settings.processing.transcription = .openAI
            settings.models.transcription = model
        case .local(let model):
            settings.processing.transcription = .local
            settings.processing.localTranscriptionModel = model
        case .external:
            // The pipeline takes the local path, and `makeBackends` puts the
            // external backend where Parakeet would be.
            settings.processing.transcription = .local
            settings.processing.localTranscriptionModel = .parakeet
        }
        settings.processing.diarization = diarizer == "cloud" ? .openAI : .local
        return settings
    }

    /// One digest per file per invocation. The same recording backs several
    /// cases and several engines, and hashing a 300 MB WAV once per row is
    /// minutes of the run spent re-reading a file that cannot have changed.
    static func sha256(of url: URL, cache: inout [String: String]) throws -> String {
        if let known = cache[url.path] { return known }
        let digest = try sha256(of: url)
        cache[url.path] = digest
        return digest
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func loadCases(_ options: Options, manifest: BenchManifest?) throws -> [Case] {
        let layout = BenchLayout(root: options.benchmarks)
        var cases: [Case] = []
        for path in options.truthFiles {
            let truth = try BenchTruth.read(from: path)
            let beside = path.deletingLastPathComponent().appendingPathComponent(truth.source)
            let cached = options.audioDirectory.appendingPathComponent(truth.source)
            let audio = FileManager.default.fileExists(atPath: beside.path) ? beside : cached
            cases.append(Case(truth: truth, truthPath: path, audio: audio))
        }
        guard cases.isEmpty else { return cases }

        var names = options.meetings
        if names.isEmpty {
            if options.suite == BenchManifest.Calls.suite, let calls = manifest?.calls {
                names = calls.caseNames
            } else {
                guard let manifest, let roster = manifest.suites[options.suite] else {
                    throw BenchFailure("no suite named \(options.suite) in the manifest")
                }
                names = roster
            }
        }
        for meeting in names {
            if let calls = manifest?.calls, let parsed = calls.parse(case: meeting) {
                // A call case is a meeting's truth under a name of its own, so
                // each variant is a separate row for resume and baselines.
                let path = layout.truth(meeting: parsed.meeting)
                var truth = try BenchTruth.read(from: path)
                truth.meeting = meeting
                let directory = options.audioDirectory
                    .appendingPathComponent("calls", isDirectory: true)
                    .appendingPathComponent(meeting, isDirectory: true)
                cases.append(
                    Case(
                        truth: truth, truthPath: path,
                        audio: directory.appendingPathComponent("case.json"),
                        callDirectory: directory
                    ))
                continue
            }
            let path = layout.truth(meeting: meeting)
            let truth = try BenchTruth.read(from: path)
            cases.append(
                Case(
                    truth: truth, truthPath: path,
                    audio: options.audioDirectory.appendingPathComponent(truth.source)
                ))
        }
        return cases
    }

    struct BenchFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The local diarizers the bench can put under measurement. "local" is what
    /// the application ships: Nemotron 3 with the offline clusterer behind it.
    /// "vbx" is the clusterer alone, the application's previous diarizer, and
    /// "nemotron3" is the model alone with no fallback. The lseend rows are the
    /// overlap-aware candidate's checkpoints, which behave like different
    /// models: the AMI one won AMI windows and collapsed on NOTSOFAR's
    /// far-field audio.
    static let localDiarizers: Set<String> = [
        "local", "vbx", "lseend", "lseend-dihard3", "lseend-callhome", "nemotron3",
        "nemotron3-fast128",
    ]

    static func nemotron3Preset(for diarizer: String) -> Nemotron3DiarizationBackend.Preset {
        diarizer == "nemotron3-fast128" ? .fast128 : .offline
    }

    static func lseendVariant(for diarizer: String) -> LSEENDVariant {
        switch diarizer {
        case "lseend-dihard3": .dihard3
        case "lseend-callhome": .callhome
        default: .ami
        }
    }

    /// Segmenter tuning for `--live-phrases`, overridable for a sweep with
    /// PIPIT_PHRASE_TUNING="threshold,pause,maximum,padding,minimum".
    static func phraseTuning() -> LiveSpeechSegmenter.Tuning {
        let parts = (ProcessInfo.processInfo.environment["PIPIT_PHRASE_TUNING"] ?? "")
            .split(separator: ",").compactMap { Double($0) }
        guard parts.count == 5 else { return .default }
        return LiveSpeechSegmenter.Tuning(
            speechThreshold: Float(parts[0]), pauseWindows: Int(parts[1]), maximumWindows: Int(parts[2]),
            paddingWindows: Int(parts[3]), minimumSpeechWindows: Int(parts[4])
        )
    }

    static func makeBackends(
        models: LocalModelManager, cloud: OpenAIClient, configuration: AppSettings,
        diarizer: String, livePhrases: Bool = false, liveSliding: Bool = false,
        liveUnified: Bool = false, liveEngine: Bool = false,
        external: ExternalTranscriptionBackend? = nil
    ) -> ProcessingBackends {
        // The same wiring PipitRuntime builds, minus the speaker store: the
        // harness must not touch the voice memory of whoever runs it.
        ProcessingBackends(
            transcription: { settings, model in
                ProcessingBackends.transcriptionBackend(
                    settings: settings, model: model,
                    local: { choice in
                        if let external { return external }
                        return switch choice {
                        case .cohere: CohereTranscriptionBackend(models: models)
                        case .cohere2Nano where liveEngine, .cohere2 where liveEngine:
                            LiveEngineTranscriptionBackend(
                                models: models, engine: choice, wording: settings.processing.localTranscriptWording)
                        case .cohere2Nano, .cohere2:
                            CohereTranscribe2TranscriptionBackend(
                                models: models, model: choice, wording: settings.processing.localTranscriptWording)
                        case .canary: CanaryTranscriptionBackend(models: models)
                        case .apple where liveEngine:
                            LiveEngineTranscriptionBackend(models: models, engine: .apple)
                        case .apple: AppleSpeechTranscriptionBackend()
                        case .parakeet where liveEngine:
                            LiveEngineTranscriptionBackend(models: models, engine: .parakeet)
                        case .parakeet:
                            parakeetBackend(
                                models: models, livePhrases: livePhrases, liveSliding: liveSliding,
                                liveUnified: liveUnified
                            )
                        case .parakeetUltra: ParakeetUltraTranscriptionBackend(models: models)
                        case .whisper: WhisperTranscriptionBackend(models: models)
                        }
                    },
                    cloud: { OpenAITranscriptionBackend(backend: cloud, model: $0) }
                )
            },
            diarization: { settings, model in
                ProcessingBackends.diarizationBackend(
                    settings: settings, model: model,
                    local: { () -> any DiarizationBackend in
                        if diarizer.hasPrefix("nemotron3") {
                            return Nemotron3DiarizationBackend(
                                models: models, preset: nemotron3Preset(for: diarizer))
                        }
                        if diarizer.hasPrefix("lseend") {
                            return LSEendDiarizationBackend(
                                models: models, variant: lseendVariant(for: diarizer))
                        }
                        // `local` is what the application ships; `vbx` is the
                        // offline clusterer alone, the application's previous
                        // diarizer, kept so the two stay comparable.
                        return diarizer == "vbx"
                            ? FluidAudioDiarizationBackend(models: models)
                            : LocalDiarizationBackend(models: models)
                    },
                    cloud: { OpenAIDiarizationBackend(backend: cloud, model: $0) }
                )
            },
            embeddings: FluidAudioEmbeddingExtractor(models: models),
            // The units the requested configuration needs, not the default's:
            // preparing for default AppSettings left a clean machine without
            // the Cohere or Whisper models the run had actually selected.
            prepareLocalModels: { [models] in
                _ = try await models.install(units: LocalModelUnit.recommended(for: configuration))
            },
            // A two-track call reads the microphone's speech before it trusts a
            // sentence the transcriber wrote there, as the app does.
            voiceActivity: FluidAudioVoiceActivityBackend(models: models),
            prepareVoiceActivity: { [models] in _ = try await models.install(units: [.voiceActivity]) },
            aligner: CtcTranscriptAligner(models: models),
            prepareAligner: { [models] in _ = try await models.install(units: [.ctcAligner]) },
            prepareDiarizer: { [models] in _ = try await models.install(units: [.diarizer]) }
        )
    }

    /// Parakeet Ultra has only the after-call pass. A live flag would be
    /// ignored and the row written down as a plain Ultra run, so a run that
    /// asks for one stops instead.
    static func liveFlagConflict(engines: [Engine], options: Options) -> String? {
        guard engines.contains(.local(.parakeetUltra)) else { return nil }
        let asked = [
            ("--live-phrases", options.livePhrases), ("--live-sliding", options.liveSliding),
            ("--live-unified", options.liveUnified), ("--live-engine", options.liveEngine),
        ].filter(\.1).map(\.0)
        guard !asked.isEmpty else { return nil }
        return "--engine parakeet-ultra has no live mode, so \(asked.joined(separator: ", ")) would be ignored"
    }

    static func run(_ options: Options) async -> Int32 {
        let layout = BenchLayout(root: options.benchmarks)
        let manifest = try? BenchManifest.read(from: layout.manifest)
        let cases: [Case]
        do {
            cases = try loadCases(options, manifest: manifest)
        } catch {
            note("bench: \(error)")
            return 2
        }
        var engines: [Engine] = []
        for value in options.engines {
            guard let engine = Engine.parse(value) else {
                note("bench: unknown --engine \(value). Valid: \(Engine.valid)")
                return 2
            }
            engines.append(engine)
        }
        if engines.isEmpty { engines = [.local(.parakeet)] }
        if let conflict = liveFlagConflict(engines: engines, options: options) {
            note("bench: \(conflict)")
            return 2
        }

        let hasKey = !(ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? "").isEmpty
        let cloudEngines = engines.filter(\.isCloud)
        if !cloudEngines.isEmpty && !hasKey {
            note("skipping \(cloudEngines.map(\.name).joined(separator: ", ")): OPENAI_API_KEY is not set")
            engines = engines.filter { !$0.isCloud }
        }
        if options.diarizer == "cloud" && !hasKey {
            note("cloud diarization needs OPENAI_API_KEY")
            return 2
        }
        guard options.diarizer == "cloud" || Self.localDiarizers.contains(options.diarizer) else {
            note(
                "bench: unknown --diarizer \(options.diarizer). Valid: \(Self.localDiarizers.sorted().joined(separator: ", ")), cloud"
            )
            return 2
        }
        guard !engines.isEmpty else {
            note("nothing to run")
            return 0
        }

        let models = LocalModelManager(applicationSupport: options.applicationSupport)
        let cloud = OpenAIClient(keyProvider: EnvironmentAPIKeyStore())
        let baselines = options.baseline.flatMap { try? BenchBaselines.read(from: $0) }
        if options.baseline != nil && baselines == nil {
            note("bench: no readable baseline at \(options.baseline?.path ?? "")")
            return 2
        }
        if baselines?.savedPipeline != nil,
            options.liveEngine || options.livePhrases || options.liveUnified || options.liveSliding
                || options.attribution != .current
        {
            note("These baselines cover saved transcripts with default attribution. Remove --baseline for this run.")
            return 2
        }
        if let pipeline = baselines?.savedPipeline {
            for item in cases where item.callDirectory != nil {
                guard let expected = pipeline.calls[item.truth.meeting] else { continue }
                guard (try? BenchCallCase.read(from: item.audio))?.files == expected else {
                    note(
                        "Regenerate the calls. The inputs for \(item.truth.meeting) are missing or differ from the baseline."
                    )
                    return 2
                }
            }
        }
        if options.resume && options.out == nil {
            note("bench: --resume needs --out, it is the file being resumed")
            return 2
        }

        var existing: [Row] = []
        if options.resume, let out = options.out,
            FileManager.default.fileExists(atPath: out.path)
        {
            // A file that exists but does not decode is refused, never
            // treated as empty: starting over would overwrite the hours of
            // results resuming exists to protect.
            guard let data = try? Data(contentsOf: out),
                let decoded = try? JSONDecoder().decode([Row].self, from: data)
            else {
                note("bench: \(out.path) exists but did not decode; fix or delete it before resuming")
                return 2
            }
            existing = decoded
            note("resuming: \(decoded.count) recorded row(s) in \(out.lastPathComponent)")
        }

        var rows: [Row] = existing
        func saveProgress() -> Bool {
            guard let out = options.out else { return true }
            do {
                try writeOut(rows, to: out)
                return true
            } catch {
                note("Cannot save results to \(out.path). Check the output folder and available space. \(error)")
                return false
            }
        }
        var failures: [String] = []
        var digests: [String: String] = [:]
        for engine in engines {
            let backends = makeBackends(
                models: models, cloud: cloud,
                configuration: settings(engine: engine, diarizer: options.diarizer),
                diarizer: options.diarizer, livePhrases: options.livePhrases,
                liveSliding: options.liveSliding, liveUnified: options.liveUnified,
                liveEngine: options.liveEngine,
                external: {
                    guard case .external(let name) = engine else { return nil }
                    return ExternalTranscriptionBackend(engine: name, benchmarks: options.benchmarks)
                }()
            )
            for benchCase in cases {
                let plan = BenchResume.pending(
                    existing: existing, meeting: benchCase.truth.meeting,
                    engine: engine.name, diarizer: options.diarizer,
                    repeats: max(1, options.repeats)
                )
                var runs: [Row] = plan.done
                if plan.runs.isEmpty {
                    note("\(benchCase.truth.meeting) on \(engine.name): recorded, skipping")
                } else {
                    guard FileManager.default.fileExists(atPath: benchCase.audio.path) else {
                        note(
                            benchCase.callDirectory == nil
                                ? "missing audio for \(benchCase.truth.meeting): run scripts/fetch-bench-audio.sh"
                                : "missing call audio for \(benchCase.truth.meeting): run scripts/fetch-bench-audio.sh calls, then Benchmarks/calls/generate.py"
                        )
                        failures.append("\(benchCase.truth.meeting): no audio")
                        continue
                    }
                    if let expected = manifest?.audio[benchCase.truth.meeting] {
                        let actual = (try? sha256(of: benchCase.audio, cache: &digests)) ?? ""
                        guard actual == expected else {
                            note("\(benchCase.truth.meeting): audio hashes \(actual), manifest says \(expected)")
                            failures.append("\(benchCase.truth.meeting): checksum")
                            continue
                        }
                    }
                    for run in plan.runs {
                        do {
                            var row = try await runOne(
                                benchCase, engine: engine, options: options,
                                backends: backends, run: run
                            )
                            row.run = run
                            runs.append(row)
                            rows.append(row)
                            // Written after every case, so an interrupted run
                            // leaves everything it finished for --resume.
                            guard saveProgress() else { return 1 }
                            report(row, of: max(1, options.repeats))
                        } catch {
                            note("\(benchCase.truth.meeting) on \(engine.name) failed: \(error)")
                            failures.append("\(benchCase.truth.meeting) on \(engine.name)")
                        }
                    }
                }
                if runs.count > 1 { reportSpread(runs) }
                if let baselines {
                    let key = BenchBaselines.key(
                        engine: engine.name, diarizer: options.diarizer,
                        meeting: benchCase.truth.meeting
                    )
                    // The mean decides, so one unlucky alignment refusal in
                    // three runs neither fails the gate on its own nor hides
                    // behind a lucky one.
                    let broken = baselines.regressions(
                        key: key, runs: runs, expectedRuns: max(1, options.repeats),
                        requireEntry: !options.allowMissingBaseline
                    )
                    for entry in broken { note("regression \(key): \(entry)") }
                    failures.append(contentsOf: broken.map { "\(key): \($0)" })
                }
            }
        }

        if let out = options.out {
            guard saveProgress() else { return 1 }
            note("wrote \(rows.count) results to \(out.path)")
        }
        summarise(rows, repeats: max(1, options.repeats))
        if !failures.isEmpty {
            note("")
            note("\(failures.count) case(s) failed: \(failures.joined(separator: "; "))")
            return 1
        }
        return 0
    }

    static func writeOut(_ rows: [Row], to out: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Atomic, because this file is rewritten after every case and a kill
        // mid-write must leave the previous complete version, not a
        // truncated one nothing can resume from.
        try encoder.encode(rows).write(to: out, options: .atomic)
    }

    static func runOne(
        _ benchCase: Case, engine: Engine, options: Options, backends: ProcessingBackends,
        run: Int = 1
    ) async throws -> Row {
        // Kept scratch is written where it is wanted from the start rather than
        // copied at the end: a case that throws is exactly the one worth
        // reading, and it never reaches the end.
        var kept: URL?
        let scratchRoot: URL
        if options.keepScratch {
            var name = "\(benchCase.truth.meeting)-\(engine.name)-\(options.diarizer)"
            if options.repeats > 1 { name += "-run\(run)" }
            let destination = keepDirectory(options).appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.removeItem(at: destination)
            scratchRoot = destination
            kept = destination
        } else {
            scratchRoot = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("pipit-bench-\(UUID().uuidString)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        defer {
            if kept == nil { try? FileManager.default.removeItem(at: scratchRoot) }
        }

        // The truth names a window on the recording, so the harness cuts it.
        // A case with no window scores the whole file, which is what puts the
        // chunk seams under measurement.
        //
        // A simulated call is already cut to its window by the generator, and
        // arrives as two tracks.
        let call = try benchCase.callDirectory.map { try CallInputs(directory: $0) }
        let source: URL
        if let call {
            source = call.microphone
        } else if let start = benchCase.truth.windowStart {
            let excerpt = scratchRoot.appendingPathComponent("\(benchCase.truth.meeting)-excerpt.wav")
            let seconds = try AudioExcerptCutter().cut(
                source: benchCase.audio, startSeconds: start,
                seconds: benchCase.truth.windowSeconds, to: excerpt
            )
            guard seconds > benchCase.truth.windowSeconds - 1 else {
                throw BenchFailure("the window runs past the end of \(benchCase.audio.lastPathComponent)")
            }
            source = excerpt
        } else {
            source = benchCase.audio
        }

        let archive = scratchRoot.appendingPathComponent("archive", isDirectory: true)
        let repository = MeetingRepository(root: archive)
        let started = Date(timeIntervalSince1970: 1_787_070_000)
        // The generic-call source is how a Zoom or unknown call runs: two
        // tracks, no sensors, the microphone the local person by construction.
        // A call with a simulated sensor record runs as Google Meet, which is
        // the meeting client that record imitates.
        var meetingSource: MeetingSource = call == nil ? .imported : .genericCall
        if call?.sensors != nil { meetingSource = .googleMeet }
        let created = try repository.createMeeting(
            source: meetingSource, provider: meetingSource.provider, startedAt: started,
            titles: TitleCandidates(human: benchCase.truth.meeting, timestampFallback: benchCase.truth.meeting),
            now: started
        )
        let importer = AudioImporter(segmentSeconds: 30)
        let imported: AudioImporter.Result
        if let call {
            imported = try importer.importCall(
                microphone: call.microphone, remote: call.remote, source: meetingSource,
                into: created.store, meetingID: created.metadata.id,
                remoteStartSeconds: call.description.remoteTiming?.startSeconds ?? 0
            ).microphone
        } else {
            imported = try importer.import(
                source: source, into: created.store, meetingID: created.metadata.id
            )
        }
        if let sensors = call?.sensors {
            try created.store.writeRawSensors(
                ArchiveCoding.decode(RawSensors.self, from: Data(contentsOf: sensors), path: sensors.path)
            )
        }
        var metadata = created.metadata
        metadata.durationSeconds = imported.durationSeconds
        metadata.endedAt = started.addingTimeInterval(imported.durationSeconds)
        if call == nil { metadata.importedOriginalFilename = imported.originalFilename }
        metadata.processing.advance(to: .finalizing, at: started)
        metadata.processing.advance(to: .audioSafe, at: started)
        try created.store.writeMetadata(metadata)

        let configuration = settings(engine: engine, diarizer: options.diarizer)
        let pipeline = ProcessingPipeline(
            repository: repository,
            backend: OpenAIClient(keyProvider: EnvironmentAPIKeyStore()),
            backends: backends,
            scratch: ProcessingScratch(root: scratchRoot.appendingPathComponent("scratch")),
            settingsProvider: { configuration },
            sensorMode: options.attribution
        )
        let clock = Date()
        await pipeline.process(meetingID: created.metadata.id)
        let elapsed = Date().timeIntervalSince(clock)

        let final = try created.store.readMetadata()
        guard let transcript = try created.store.readCanonicalTranscript() else {
            throw BenchFailure(
                "no transcript: stopped at \(final.processing.state)"
                    + " \(final.processing.lastFailure?.message ?? "")"
            )
        }
        // The person a reader sees, not the key the words were filed under. A
        // meeting client's name can reach one voice through a sensor key and a
        // diarizer cluster at once, and the app shows that as one speaker, so
        // scoring each key as a speaker counted the same person twice.
        let names = ((try? created.store.readSpeakerMap()) ?? SpeakerMap()).entries
        let utterances = transcript.utterances.map { utterance -> BenchUtterance in
            let key = utterance.speakerKey
            let person = key == SpeakerLabel.localUser ? nil : names[key]?.displayName
            return BenchUtterance(
                start: utterance.start, end: utterance.end, text: utterance.text,
                speakerKey: person.flatMap { $0.isEmpty ? nil : "person:" + $0 } ?? key
            )
        }
        let raw = try? created.store.readRawTranscript()
        let runs = (try? created.store.readRawDiarization())?.runs ?? []
        // Remote words left under a speaker with no name: what a reader sees
        // as "Speaker 2" where the client or a voice profile could have said
        // who it is.
        var remoteWords = 0
        var unnamedRemoteWords = 0
        for utterance in transcript.utterances where utterance.track == .remote {
            let count = utterance.text.split(separator: " ").count
            remoteWords += count
            if (names[utterance.speakerKey]?.displayName ?? "").isEmpty { unnamedRemoteWords += count }
        }
        var row = Row(
            engine: engine.name,
            diarizer: options.diarizer,
            score: BenchScorer.score(
                truth: benchCase.truth, utterances: utterances,
                localPerson: call.map { ($0.description.localSpeaker, SpeakerLabel.localUser) }
            ),
            processingSeconds: elapsed,
            audioSeconds: imported.durationSeconds,
            state: final.processing.state.rawValue,
            transcriptionModels: Array(Set((raw?.chunks ?? []).map(\.model))).sorted(),
            diarizationBackends: Array(Set(runs.map(\.backend))).sorted(),
            overlapRatio: benchCase.truth.overlapRatio,
            run: run,
            scratch: kept?.path,
            call: call.map {
                BenchCallRow(
                    variant: $0.description.variant,
                    localSpeaker: $0.description.localSpeaker,
                    targetEchoCorrelation: $0.description.echo.targetCorrelation,
                    generatedEchoCorrelation: $0.description.echo.correlation,
                    echoToLocalVoiceDB: $0.description.echo.echoToLocalVoiceDB,
                    simulatedSensors: $0.description.files.sensors != nil,
                    echoCorrelationBefore: final.cleanedMic?.echoCorrelationBefore,
                    echoRemovedMedianDB: final.cleanedMic?.echoRemovedMedianDB,
                    cleaningOutcome: final.cleaningOutcome?.rawValue
                )
            }
        )
        row.callFiles = call?.description.files
        row.sensorAttribution = options.attribution.rawValue
        row.remoteWords = remoteWords
        row.unnamedRemoteWords = unnamedRemoteWords
        row.speakerGrouping = "display-name"
        if let call {
            row.remoteNames = BenchScorer.remoteNames(
                truth: benchCase.truth,
                utterances: transcript.utterances.filter { $0.track == .remote }.map {
                    NamedUtterance(
                        start: $0.start, end: $0.end, text: $0.text,
                        name: names[$0.speakerKey]?.displayName
                    )
                },
                localSpeaker: call.description.localSpeaker
            )
        }
        return row
    }

    /// The two tracks of a generated call and what the generator said about
    /// them, with both files checked against the checksums it recorded.
    struct CallInputs {
        var description: BenchCallCase
        var microphone: URL
        var remote: URL
        var sensors: URL?

        init(directory: URL) throws {
            description = try BenchCallCase.read(from: directory.appendingPathComponent("case.json"))
            microphone = directory.appendingPathComponent(description.files.mic.name)
            remote = directory.appendingPathComponent(description.files.remote.name)
            sensors = description.files.sensors.map { directory.appendingPathComponent($0.name) }
            var checked = [
                (microphone, description.files.mic.sha256), (remote, description.files.remote.sha256),
            ]
            if let file = description.files.sensors, let sensors { checked.append((sensors, file.sha256)) }
            for (url, expected) in checked {
                let actual = try BenchCommand.sha256(of: url)
                guard actual == expected else {
                    throw BenchFailure(
                        "\(url.lastPathComponent) in \(directory.lastPathComponent) hashes \(actual); regenerate it with Benchmarks/calls/generate.py"
                    )
                }
            }
        }
    }

    static func report(_ row: Row, of repeats: Int = 1) {
        let score = row.score
        let overlap = row.overlapRatio.map { String(format: "  overlap %.0f%%", $0 * 100) } ?? ""
        print("")
        let label = repeats > 1 ? "  run \(row.run)/\(repeats)" : ""
        print("\(score.meeting)  \(row.engine) + \(row.diarizer) diarization  [\(row.state)]\(overlap)\(label)")
        print(
            String(
                format: "  WER                 %5.1f%%   (no filler %.1f%%, conversational %.1f%%)",
                score.wer * 100, score.werNoFiller * 100, score.werConversational * 100))
        print(
            String(
                format: "  ordering floor      %5.1f%%   (at least %.1f%% of WER is not ordering)",
                score.orderingFloorWer * 100, score.netOfFloorWer * 100))
        if let cp = score.cpWer, let tcp = score.tcpWer {
            print(
                String(
                    format:
                        "  per-speaker WER     %5.1f%%   (time-constrained %.1f%%, every word scored, overlap included)",
                    cp * 100, tcp * 100))
        }
        print(
            String(
                format: "  words               %5d ref / %d hyp   (%.0f/min, %.0f%% of the window is speech)",
                score.referenceWords, score.hypothesisWords,
                score.wordsPerMinute, score.speechCoverage * 100))
        print(
            String(
                format: "  attribution         %5.1f%%   (of labelled %.1f%%, merged %.1f%%)",
                score.attribution * 100, score.attributionOfLabelled * 100,
                score.attributionMerged * 100))
        print(
            String(
                format: "  coverage            %5.1f%%   (%d of %d words asked about)",
                score.attributionCoverage * 100, score.attributionScored,
                score.attributionScored + score.overlapExcluded))
        print("  speakers            \(score.hypothesisSpeakers) found / \(score.referenceSpeakers) true")
        if let local = score.localTrack {
            print(
                String(
                    format:
                        "  others under me     %5.1f/min  (%d remote-track words labelled as the local person)",
                    local.remoteWordsUnderLocalPerMinute, local.remoteWordsUnderLocal))
            print(
                String(
                    format: "  my words lost       %5.1f/min  (%d of %d)",
                    local.localWordsLostPerMinute, local.localWordsLost, local.localWords))
        }
        if let names = row.remoteNames {
            print(
                "  others' names       \(names.right) right / \(names.wrong) wrong / "
                    + "\(names.unnamed) unnamed   (content words matched to a remote reference word)")
        }
        if let call = row.call {
            let target = call.targetEchoCorrelation.map { String(format: "built for %.2f", $0) } ?? "no echo"
            let seen = call.echoCorrelationBefore.map { String(format: "%.2f", $0) } ?? "not recorded"
            print(
                "  echo                correlation \(seen) in the pass (\(target), generator read "
                    + String(format: "%.2f", call.generatedEchoCorrelation)
                    + (call.echoToLocalVoiceDB.map { String(format: ", echo %+.1f dB against the local voice", $0) }
                        ?? "")
                    + "), cleaning: \(call.cleaningOutcome ?? "unknown")")
        }
        if let der = score.der {
            print(
                String(
                    format: "  DER                 %5.1f%%   (miss %.1f  FA %.1f  conf %.1f)",
                    der * 100, (score.derMissed ?? 0) * 100,
                    (score.derFalseAlarm ?? 0) * 100, (score.derConfusion ?? 0) * 100))
            if let strict = score.derStrict {
                print(
                    String(
                        format: "  DER strict          %5.1f%%   (injective mapping, no cluster merging)",
                        strict * 100))
            }
        }
        print(
            String(
                format: "  repeated 8-grams    %5d     (%.2f%% of the stream)",
                score.repeatedNgrams, score.repeatedShare * 100))
        print(
            String(
                format: "  overlapping lines   %5d     worst %.1fs",
                score.overlappingPairs, score.worstOverlapSeconds))
        print(
            String(
                format: "  RTFx                %5.1f     (%.0fs audio in %.0fs)",
                row.audioSeconds / max(row.processingSeconds, 0.001),
                row.audioSeconds, row.processingSeconds))
        if let scratch = row.scratch { print("  scratch             \(scratch)") }
        // Redirected output is block-buffered, so a run of fourteen cases shows
        // nothing for half an hour and reads as hung.
        fflush(stdout)
    }

    /// What repeated runs of one case did and did not agree on.
    static func reportSpread(_ runs: [Row]) {
        print(
            String(
                format: "  over %d runs        WER %.1f%% (%.1f to %.1f)  attribution %.1f%% (%.1f to %.1f)",
                runs.count,
                mean(runs.map(\.score.wer)) * 100,
                (runs.map(\.score.wer).min() ?? 0) * 100,
                (runs.map(\.score.wer).max() ?? 0) * 100,
                mean(runs.map(\.score.attribution)) * 100,
                (runs.map(\.score.attribution).min() ?? 0) * 100,
                (runs.map(\.score.attribution).max() ?? 0) * 100))
        let ders = runs.compactMap(\.score.der)
        if !ders.isEmpty {
            print(
                String(
                    format: "                      DER %.1f%% (%.1f to %.1f)",
                    mean(ders) * 100, (ders.min() ?? 0) * 100, (ders.max() ?? 0) * 100))
        }
        fflush(stdout)
    }

    /// The call suite's table: one line per engine and variant, with the two
    /// local-track numbers beside the usual scores.
    static func summariseCalls(_ rows: [Row]) {
        let calls = rows.filter { $0.call != nil }
        guard !calls.isEmpty else { return }
        print("")
        print("  Simulated calls. Echo is the correlation the cleaner measured before cleaning, where")
        print("  it kept a cleaned microphone. Others under me is the remote track's words labelled as the local")
        print("  person per minute; lost is the local person's words that no transcript word of the")
        print("  same text within 3 s accounts for, each transcript word counted once. Built is the")
        print("  correlation the generator wrote and dB is the echo against the local voice.")
        print("  Names count the remote track's content words under the right display name, a wrong one,")
        print("  or none, summed over the cases of the line.")
        print("  * marks a variant whose speaker evidence is a simulated sensor record.")
        print("")
        // Wide enough for the longest variant name and its sensor mark, so two
        // variants that share a prefix never print as one.
        let kindWidth = max(13, (calls.compactMap { $0.call?.variant.count }.max() ?? 0) + 1)
        print(
            "  engine       " + "variant".padding(toLength: kindWidth + 2, withPad: " ", startingAt: 0)
                + "cases     tcp    cpWER   WER  attribution"
                + "     DER   others/min    lost/min   names right/wrong/unnamed   echo   built   dB"
        )
        for engine in Array(Set(calls.map(\.engine))).sorted() {
            let ofEngine = calls.filter { $0.engine == engine }
            let variants = Array(Set(ofEngine.compactMap { $0.call?.variant })).sorted()
            for variant in variants {
                let group = ofEngine.filter { $0.call?.variant == variant }
                let tcp = group.compactMap(\.score.tcpWer)
                let cp = group.compactMap(\.score.cpWer)
                let ders = group.compactMap(\.score.der)
                let leaked = group.compactMap(\.score.localTrack?.remoteWordsUnderLocalPerMinute)
                let lost = group.compactMap(\.score.localTrack?.localWordsLostPerMinute)
                let named = group.compactMap(\.remoteNames)
                let nameCounts =
                    named.isEmpty
                    ? "-"
                    : "\(named.reduce(0) { $0 + $1.right })/\(named.reduce(0) { $0 + $1.wrong })"
                        + "/\(named.reduce(0) { $0 + $1.unnamed })"
                let echoes = group.compactMap(\.call?.echoCorrelationBefore)
                let echo = echoes.isEmpty ? "     -" : String(format: "%6.2f", median(echoes))
                let built = String(format: "%7.2f", median(group.compactMap { $0.call?.generatedEchoCorrelation }))
                let levels = group.compactMap { $0.call?.echoToLocalVoiceDB }
                let level = levels.isEmpty ? "     -" : String(format: "%+6.1f", median(levels))
                let simulated = group.contains { $0.call?.simulatedSensors == true }
                let name = engine.padding(toLength: 10, withPad: " ", startingAt: 0)
                let kind = (variant + (simulated ? "*" : "")).padding(
                    toLength: kindWidth, withPad: " ", startingAt: 0)
                print(
                    "  \(name)   \(kind)  "
                        + String(
                            format: "%5d  %5.1f%%  %5.1f%%  %5.1f%%    %5.1f%%  %5.1f%%        %6.1f     %6.1f  ",
                            group.count,
                            tcp.isEmpty ? 0 : median(tcp) * 100,
                            cp.isEmpty ? 0 : median(cp) * 100,
                            median(group.map(\.score.wer)) * 100,
                            median(group.map(\.score.attribution)) * 100,
                            ders.isEmpty ? 0 : median(ders) * 100,
                            median(leaked), median(lost))
                        + "   " + nameCounts.padding(toLength: 24, withPad: " ", startingAt: 0)
                        + echo + built + "  " + level)
            }
        }
        fflush(stdout)
    }

    static func summarise(_ rows: [Row], repeats: Int = 1) {
        defer { summariseCalls(rows) }
        guard rows.count > 1 else { return }
        print("")
        print("  Net is WER with the case's ordering floor taken off, which is a lower bound on")
        print("  the share of WER that is not ordering, not a split of one from the other: the")
        print("  floor is what an oracle transcript pays for reading turns in one stream, and")
        print("  an engine's own errors fall on the same words. Coverage is the share")
        print("  of reference words attribution asked about; the rest overlap another speaker.")
        print("  DER is on the merged mapping, strict on the injective one, and above 100% is")
        print("  arithmetic rather than a defect: false alarm has no upper bound.")
        print("  tcpWER concatenates each speaker's words and scores all of them, overlapped")
        print("  speech included, with a five-second time constraint; it is the headline number")
        print("  on an overlap suite. Size is what the configuration installs.")
        print("")
        // The count is rows, which is cases times repeats, so it is named for
        // what it counts rather than left saying "cases" over a number three
        // times the roster.
        var header =
            "  engine       \(repeats > 1 ? "runs" : "case")     tcp    cpWER   WER   floor     net   no filler   conv"
        header += "   attribution   coverage   merged     DER   strict   repeats   RTFx     size"
        if repeats > 1 { header += "   WER spread" }
        print(header)
        for engine in Array(Set(rows.map(\.engine))).sorted() {
            let group = rows.filter { $0.engine == engine }
            let ders = group.compactMap(\.score.der)
            let strict = group.compactMap(\.score.derStrict)
            let tcp = group.compactMap(\.score.tcpWer)
            let cp = group.compactMap(\.score.cpWer)
            let speeds = group.map { $0.audioSeconds / max($0.processingSeconds, 0.001) }
            let padded = engine.padding(
                toLength: max(engine.count, 10), withPad: " ", startingAt: 0
            )
            var line =
                padded.prefix(10)
                + String(
                    format:
                        " %5d  %5.1f%%  %5.1f%%  %5.1f%%  %5.1f%%  %5.1f%%     %5.1f%%  %5.1f%%        %5.1f%%     %5.1f%%   %5.1f%%  %5.1f%%   %5.1f%%   %d",
                    group.count,
                    tcp.isEmpty ? 0 : median(tcp) * 100,
                    cp.isEmpty ? 0 : median(cp) * 100,
                    median(group.map(\.score.wer)) * 100,
                    median(group.map(\.score.orderingFloorWer)) * 100,
                    median(group.map(\.score.netOfFloorWer)) * 100,
                    median(group.map(\.score.werNoFiller)) * 100,
                    median(group.map(\.score.werConversational)) * 100,
                    median(group.map(\.score.attribution)) * 100,
                    median(group.map(\.score.attributionCoverage)) * 100,
                    median(group.map(\.score.attributionMerged)) * 100,
                    ders.isEmpty ? 0 : median(ders) * 100,
                    strict.isEmpty ? 0 : median(strict) * 100,
                    group.reduce(0) { $0 + $1.score.repeatedNgrams }
                )
            line += String(format: "   %5.1f", median(speeds))
            line += "  " + installSize(engineName: engine, diarizer: group.first?.diarizer ?? "local")
            if repeats > 1 {
                // The widest a single case moved between its own runs, which
                // is the number a tolerance has to clear.
                var widest = 0.0
                for meeting in Set(group.map(\.score.meeting)) {
                    let wers = group.filter { $0.score.meeting == meeting }.map(\.score.wer)
                    widest = max(widest, (wers.max() ?? 0) - (wers.min() ?? 0))
                }
                line += String(format: "   %5.1f points worst case", widest * 100)
            }
            print(line)
        }
        fflush(stdout)
    }

    /// What the configuration downloads onto a fresh machine, from the same
    /// constants the installer shows. Cloud engines install the diarizer unit
    /// alone.
    static func installSize(engineName: String, diarizer: String) -> String {
        guard let bytes = installBytes(engineName: engineName, diarizer: diarizer) else { return "      ?" }
        return String(format: "%5.1fGB", Double(bytes) / (1024 * 1024 * 1024))
    }

    static func installBytes(engineName: String, diarizer: String) -> Int64? {
        guard let engine = Engine.parse(engineName) else { return nil }
        var units = LocalModelUnit.recommended(for: settings(engine: engine, diarizer: diarizer))
        // Only the shipped diarizer and the Nemotron rows install its model.
        if diarizer != "local", !diarizer.hasPrefix("nemotron3") { units.remove(.nemotronDiarizer) }
        return units.reduce(Int64(0)) { $0 + $1.approximateBytes }
    }

    static func mean(_ values: [Double]) -> Double { BenchAggregate.mean(values) }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }
}

extension BenchCommand {
    /// The Parakeet pass the live options ask for, the whole-track pass when
    /// none is set.
    static func parakeetBackend(
        models: LocalModelManager, livePhrases: Bool, liveSliding: Bool, liveUnified: Bool
    ) -> any TranscriptionBackend {
        if liveUnified { return ParakeetUnifiedTranscriptionBackend(models: models) }
        if liveSliding { return ParakeetSlidingTranscriptionBackend(models: models) }
        if livePhrases { return ParakeetPhraseTranscriptionBackend(models: models, tuning: phraseTuning()) }
        return ParakeetTranscriptionBackend(models: models)
    }
}
