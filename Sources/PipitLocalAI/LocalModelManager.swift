import CoreML
import FluidAudio
import Foundation
import PipitAudio
import PipitCore
import WhisperKit

/// Owns the on-disk speech models: what is installed, how to install it, and
/// the loaded handles the backends run against.
///
/// Models install as independent units — one per engine plus the diarizer and
/// the aligner — each with its own directory, receipt and size. Which units a
/// configuration needs is decided in PipitCore; this actor fetches, loads
/// and reports them.
///
/// Recording never waits on this. A meeting that finishes while the models are
/// still downloading queues, and processing starts when they arrive.
public actor LocalModelManager {
    /// Immutable and Sendable, so the settings panel can show the path
    /// without hopping to this actor.
    public nonisolated let locations: LocalModelLocations
    private let receiptStore: LocalModelReceiptStore
    private(set) var receipts: [LocalModelUnit: LocalUnitReceipt]
    /// The units the current configuration needs; what the aggregate state
    /// and `ensureInstalled` are judged against.
    private var required: Set<LocalModelUnit>
    private var state: LocalModelState
    private var whisper: LoadedWhisper?
    private var diarizerModels: OfflineDiarizerModels?
    private var parakeetManager: AsrManager?
    private var parakeetUltraManager: AsrManager?
    private var cohereModels: CoherePipeline.LoadedModels?
    private var cohere2Engines: [LocalModelUnit: CohereTranscribe2Runner] = [:]
    private var canaryModels: CanaryModels?
    private var alignerModels: (models: CtcModels, tokenizer: CtcTokenizer)?
    private var voiceActivity: VadManager?
    private var installTask: Task<LocalModelSnapshot, Error>?
    /// Identifies which call owns `installTask`; see `install`.
    private(set) var installGeneration: UInt64 = 0
    /// What the running install is fetching, so deleting an unrelated unit
    /// does not cancel it.
    private(set) var installing: Set<LocalModelUnit> = []
    /// Segmentation and embeddings for the meeting most recently diarized, so
    /// "re-analyze speakers" re-clusters instead of starting again.
    ///
    /// One entry, and in memory only, since `PreparedDiarization` holds decoded
    /// audio; after a relaunch a re-analysis pays the full pass, which is about
    /// 15 seconds for a 60-minute meeting.
    private var prepared: (key: String, value: PreparedDiarization, source: DiskBackedAudioSampleSource)?
    private let onStateChange: @Sendable (LocalModelState) -> Void
    let nemotron: any Nemotron3ModelSource
    /// The background Core ML compile of Nemotron 3 that follows its install.
    var nemotronPreparation: Task<Void, Never>?
    /// A compile marker can outlive the system cache. Only a successful
    /// load in this process lets the live speaker pass skip the wait.
    var nemotronReadyForLive = false
    /// Identifies which compile owns the preparation flag, so a cancelled one
    /// that is still returning from Core ML does not clear a newer one's.
    var nemotronPreparationGeneration: UInt64 = 0
    /// The highest overall fraction published for the running install. Progress
    /// arrives on unordered tasks, so a late tick must not move the bar back.
    private var highestProgress = 0.0
    private let diagnostics: DiagnosticLog
    /// Fetches a unit's files in place of the real download, so tests can
    /// install, fail and cancel without the network. Nil in the application.
    var unitFetchOverride:
        (@Sendable (LocalModelUnit, URL, @escaping @Sendable (Double, String) -> Void) async throws -> Void)?

    func setUnitFetchOverride(
        _ fetch: (@Sendable (LocalModelUnit, URL, @escaping @Sendable (Double, String) -> Void) async throws -> Void)?
    ) {
        unitFetchOverride = fetch
    }

    /// Counts the work using the loaded models and releases them after they
    /// have sat unused; see `ModelUseTracker`.
    nonisolated let useTracker: ModelUseTracker

    public init(
        applicationSupport: URL,
        required: Set<LocalModelUnit> = [.whisper, .diarizer],
        diagnostics: DiagnosticLog = .disabled,
        nemotron: any Nemotron3ModelSource = FluidAudioNemotron3Source(),
        onStateChange: @escaping @Sendable (LocalModelState) -> Void = { _ in }
    ) {
        self.init(
            applicationSupport: applicationSupport, required: required, diagnostics: diagnostics,
            useTracker: ModelUseTracker(), nemotron: nemotron, onStateChange: onStateChange
        )
    }

    init(
        applicationSupport: URL,
        required: Set<LocalModelUnit> = [.whisper, .diarizer],
        diagnostics: DiagnosticLog = .disabled,
        useTracker: ModelUseTracker,
        nemotron: any Nemotron3ModelSource = FluidAudioNemotron3Source(),
        onStateChange: @escaping @Sendable (LocalModelState) -> Void = { _ in }
    ) {
        _ = Self.useModelMirrors
        self.useTracker = useTracker
        self.nemotron = nemotron
        let locations = LocalModelLocations(applicationSupport: applicationSupport)
        self.locations = locations
        self.diagnostics = diagnostics
        self.receiptStore = LocalModelReceiptStore(locations: locations)
        self.onStateChange = onStateChange
        self.required = required
        self.receipts = receiptStore.read()
        self.state = Self.computeState(
            receipts: receipts, required: required, locations: locations
        )
        useTracker.setRelease { [weak self] in await self?.releaseLoadedModels() }
    }

    /// Points FluidAudio at Pipit's copies of its default models. A static
    /// `let` runs once, before any manager can start a download, and every
    /// download goes through a manager.
    private static let useModelMirrors: Void = {
        ModelRegistry.repoOverrides.merge(LocalSpeechStack.modelMirrors) { _, copy in copy }
    }()

    /// Takes a claim on the loaded models for as long as the caller holds it.
    /// Every job that uses them holds one, so they are never released under
    /// it, including across the suspension points where this actor runs
    /// another call.
    public nonisolated func lease() -> ModelLease { ModelLease(tracker: useTracker) }

    /// The units whose models are in memory.
    var loadedUnits: Set<LocalModelUnit> {
        var units: Set<LocalModelUnit> = []
        if whisper != nil { units.insert(.whisper) }
        if parakeetManager != nil { units.insert(.parakeet) }
        if parakeetUltraManager != nil { units.insert(.parakeetUltra) }
        if cohereModels != nil { units.insert(.cohere) }
        units.formUnion(cohere2Engines.keys)
        if canaryModels != nil { units.insert(.canary) }
        if alignerModels != nil { units.insert(.ctcAligner) }
        if diarizerModels != nil { units.insert(.diarizer) }
        if voiceActivity != nil { units.insert(.voiceActivity) }
        return units
    }

    /// Drops every loaded model and the prepared diarization, so their CoreML
    /// and Metal memory returns to the system. The next job loads again through
    /// the `loaded*` functions. Does nothing while any job holds a lease; the
    /// idle timer calls it again when that job ends.
    ///
    /// - Returns: False when a job holding a lease refused the release.
    @discardableResult
    func releaseLoadedModels() -> Bool {
        guard !useTracker.isBusy else { return false }
        let count = loadedUnits.count + (prepared == nil ? 0 : 1)
        guard count > 0 else { return true }
        for unit in LocalModelUnit.allCases { unload(unit) }
        clearPreparedDiarization()
        Log.processing.notice("released \(count, privacy: .public) idle model caches")
        return true
    }

    public var currentState: LocalModelState { state }

    public var isInstalled: Bool { state.isUsable }

    /// The configuration changed which units it needs; re-judge the state.
    public func setRequired(_ units: Set<LocalModelUnit>) {
        required = units
        if installTask == nil { refreshState() }
    }

    private func refreshState() {
        publish(Self.computeState(receipts: receipts, required: required, locations: locations))
    }

    /// The aggregate over the required set: everything present and current is
    /// installed, anything pinned by another build is outdated, anything
    /// missing means the set as a whole is not installed. Checked on disk
    /// rather than trusted from the receipts, so a user who deleted a folder
    /// sees "not installed" instead of a failure halfway through a meeting.
    private static func computeState(
        receipts: [LocalModelUnit: LocalUnitReceipt],
        required: Set<LocalModelUnit>,
        locations: LocalModelLocations
    ) -> LocalModelState {
        let present = receipts.filter { unit, receipt in
            filesPresent(unit, locations: locations, receipt: receipt)
        }
        let snapshot = LocalModelSnapshot(receipts: present)
        guard required.allSatisfy({ present[$0] != nil }) else { return .notInstalled(snapshot) }
        let outdated = required.contains { present[$0]?.matchesCurrentBuild(for: $0) == false }
        return outdated ? .outdated(snapshot) : .installed(snapshot)
    }

    private static func filesPresent(
        _ unit: LocalModelUnit, locations: LocalModelLocations, receipt: LocalUnitReceipt?
    ) -> Bool {
        let manager = FileManager.default
        let directory = locations.directory(for: unit)
        switch unit {
        case .whisper:
            let folder = URL(fileURLWithPath: receipt?.detail ?? locations.whisperModelFolder.path)
            for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
                let compiled = folder.appendingPathComponent("\(name).mlmodelc")
                let package = folder.appendingPathComponent("\(name).mlpackage")
                guard manager.fileExists(atPath: compiled.path) || manager.fileExists(atPath: package.path)
                else { return false }
            }
            // The tokenizer lives beside the weights and is fetched
            // separately. Without it, `download: false` still reaches the
            // network on the first transcription, which is the one thing an
            // installed machine must not do.
            let tokenizers = locations.whisperBase
                .appendingPathComponent("models", isDirectory: true)
                .appendingPathComponent("openai", isDirectory: true)
            guard let contents = try? manager.contentsOfDirectory(atPath: tokenizers.path),
                !contents.isEmpty
            else { return false }
            return true
        case .diarizer:
            return manager.fileExists(atPath: directory.path)
        case .nemotronDiarizer:
            return nemotron3FilesPresent(.offline, directory: directory)
        case .parakeet:
            return AsrModels.modelsExist(at: directory, version: .v3, encoderPrecision: .int8)
        case .parakeetUltra:
            return AsrModels.modelsExist(at: directory, version: .ultra)
        case .cohere:
            return ModelNames.CohereTranscribe.requiredModels.allSatisfy {
                manager.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
        case .cohere2Nano, .cohere2:
            return CohereTranscribe2Engine.filesPresent(in: directory)
        case .canary:
            return CanaryModels.modelsExist(at: directory, precision: .int4)
        case .ctcAligner:
            // The tokenizer that downloads with the model is never read; see
            // `AlignerTokenizer`.
            return CtcModels.modelsExist(at: directory)
        case .voiceActivity:
            return ModelNames.VAD.requiredModels.allSatisfy {
                manager.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
        }
    }

    /// A progress tick, carrying whatever is already on disk so the rows for
    /// installed units keep reporting their sizes while another downloads.
    func publishProgress(fraction: Double, detail: String, generation: UInt64) {
        // A tick from an install that was replaced or deleted says nothing about
        // this one.
        guard generation == installGeneration else { return }
        highestProgress = max(highestProgress, fraction)
        publish(
            .downloading(
                fraction: highestProgress, detail: detail,
                present: Self.computeState(
                    receipts: receipts, required: required, locations: locations
                ).present
            ))
    }

    private func publish(_ newState: LocalModelState) {
        // Progress arrives on its own tasks with no ordering against the
        // install's own transitions. A progress tick that lands after the
        // install settled must not put the manager back into `downloading`:
        // landing after a failure or a delete replaced the Try Again button,
        // or the Download button, with a progress bar that never moves again.
        if newState.isBusy, !state.isBusy, installTask == nil { return }
        state = newState
        onStateChange(newState)
    }

    // MARK: - install

    /// Downloads and loads the given units, or the required set. Safe to call
    /// again while an install runs: the second caller waits, then fetches
    /// whatever its own set still misses.
    @discardableResult
    ///
    /// - Parameter outdated: units to fetch again although they are present,
    ///   because an older build pinned other files; see `updateOutdated`.
    public func install(
        units requestedUnits: Set<LocalModelUnit>? = nil, outdated: Set<LocalModelUnit> = []
    ) async throws -> LocalModelSnapshot {
        let wanted = requestedUnits ?? required
        // Until the slot is free, not just once: two callers waiting on the
        // same install both resume when it ends, and the first to run takes
        // the slot again. A finished task stays in the slot until its owner
        // clears it, so one already waited on is not waited on again.
        var waitedOn: Task<LocalModelSnapshot, Error>?
        while let running = installTask, running != waitedOn {
            waitedOn = running
            _ = try? await running.value
        }

        // A unit counts as installed only with its receipt, because the state
        // reads receipts. Files without one (an install interrupted before
        // units.json was written) go through the install, whose downloads
        // skip what is already on disk and then record the receipt.
        let missing = wanted.filter { unit in
            outdated.contains(unit) || receipts[unit] == nil
                || !Self.filesPresent(unit, locations: locations, receipt: receipts[unit])
        }
        if missing.isEmpty {
            refreshState()
            return LocalModelSnapshot(receipts: receipts)
        }

        // What is on disk right now, so a re-download that fails can fall back
        // to it instead of discarding a working install.
        let fallback = receipts

        let generation = installGeneration &+ 1

        // `self` is captured strongly on purpose: the install must finish and
        // write its receipts even if nothing else is holding the manager.
        let task = Task<LocalModelSnapshot, Error> { [self] in
            let ordered = LocalModelUnit.allCases.filter { missing.contains($0) }
            let totalBytes = max(1, ordered.reduce(Int64(0)) { $0 + $1.approximateBytes })
            var completedBytes: Int64 = 0
            for unit in ordered {
                let base = Double(completedBytes) / Double(totalBytes)
                let share = Double(unit.approximateBytes) / Double(totalBytes)
                try Task.checkCancellation()
                diagnostics.record(.modelInstallStarted(unit: unit))
                let started = Date()
                do {
                    try await installUnit(unit) { fraction, detail in
                        Task {
                            await self.publishProgress(
                                fraction: base + share * min(max(fraction, 0), 1), detail: detail,
                                generation: generation
                            )
                        }
                    }
                } catch {
                    // A cancel is someone's choice, not a failure to report.
                    if !LocalModelError.isCancellation(error) {
                        diagnostics.record(.modelInstallFailed(unit: unit, code: .modelInstall(error)))
                    }
                    throw error
                }
                diagnostics.record(
                    .modelInstallFinished(
                        unit: unit, bytes: receipts[unit]?.bytes ?? 0, seconds: Date().timeIntervalSince(started)
                    ))
                completedBytes += unit.approximateBytes
            }
            try Task.checkCancellation()
            try receiptStore.write(receipts)
            let snapshot = LocalModelSnapshot(receipts: receipts)
            Log.processing.info(
                "local models installed: \(missing.map(\.rawValue).sorted().joined(separator: ","), privacy: .public), total \(snapshot.totalBytes / 1_048_576, privacy: .public)MB"
            )
            return snapshot
        }
        // A generation, because `Task` is a value type and two callers can
        // each register one: whoever finishes clears the slot only if it is
        // still holding their own task. Clearing it unconditionally released
        // a slot another install was still running in, which dropped its
        // progress, let a third caller start a duplicate, and made Delete
        // Models cancel nothing.
        installGeneration = generation
        installTask = task
        installing = missing
        highestProgress = 0
        publishProgress(fraction: 0, detail: "Preparing", generation: generation)
        defer {
            if installGeneration == generation {
                installTask = nil
                installing = []
            }
        }
        do {
            let snapshot = try await task.value
            if installGeneration == generation { refreshState() }
            if missing.contains(.nemotronDiarizer) { startNemotronPreparation() }
            return snapshot
        } catch {
            // Keep whatever survived: a failure on the third unit must not
            // discard the two that installed. A cancellation is a delete,
            // though, and restoring the receipts it just cleared would leave
            // units.json claiming deleted models are installed.
            // `remove` moves the generation on when it cancels, so an error
            // that comes after it, such as a compile whose files were deleted
            // under it, is the cancel too.
            let cancelled = LocalModelError.isCancellation(error) || installGeneration != generation
            if !cancelled {
                receipts = fallback.merging(receipts) { _, new in new }
                try? receiptStore.write(receipts)
            }
            let message = Self.message(for: error)
            let usable = Self.computeState(receipts: receipts, required: required, locations: locations)
            let present = usable.present
            // Published last, and after the slot is released, so nothing
            // recomputes a plain state over the reason the user needs to see.
            if installGeneration == generation { installTask = nil }
            publish(usable.isUsable || cancelled ? usable : .failed(message, present: present))
            // One kind of cancel for every caller, whichever layer stopped.
            throw cancelled ? CancellationError() : error
        }
    }

    /// One unit: fetch, load once so the first meeting pays neither the
    /// download nor the CoreML compile, and record the receipt.
    private func installUnit(
        _ unit: LocalModelUnit,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        // Installing a unit leaves it loaded; hold a lease so the idle release
        // cannot run in the middle of the install and the delay starts after it.
        let modelLease = lease()
        defer { modelLease.release() }
        let directory = locations.directory(for: unit)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var detail: String?

        if let fetch = unitFetchOverride {
            try await fetch(unit, directory, progress)
            receipts[unit] = LocalUnitReceipt(
                revision: LocalSpeechStack.revision(for: unit),
                bytes: DirectorySize.bytes(of: locations.containerDirectory(for: unit)), installedAt: Date())
            return
        }

        switch unit {
        case .whisper:
            let folder = try await WhisperKit.download(
                variant: LocalSpeechStack.whisperModel,
                downloadBase: locations.whisperBase,
                progressCallback: { update in
                    progress(update.fractionCompleted * 0.9, "Downloading Whisper")
                }
            )
            progress(0.9, "Preparing Whisper")
            whisper = try await LoadedWhisper.load(
                model: LocalSpeechStack.whisperModel,
                downloadBase: locations.whisperBase,
                modelFolder: folder.path
            )
            detail = folder.path

        case .parakeet:
            _ = try await AsrModels.download(
                to: directory, version: .v3, encoderPrecision: .int8,
                progressHandler: { update in
                    progress(update.fractionCompleted * 0.9, "Downloading Parakeet")
                }
            )
            progress(0.9, "Preparing Parakeet")
            let models = try await AsrModels.load(from: directory, version: .v3, encoderPrecision: .int8)
            parakeetManager = AsrManager(models: models)

        case .parakeetUltra:
            _ = try await AsrModels.download(
                to: directory, version: .ultra,
                progressHandler: { update in
                    progress(update.fractionCompleted * 0.9, "Downloading Parakeet Ultra")
                }
            )
            progress(0.9, "Preparing Parakeet Ultra")
            let models = try await AsrModels.load(from: directory, version: .ultra)
            parakeetUltraManager = AsrManager(models: models)

        case .cohere:
            // ModelHub appends the repository folder itself, so it gets the
            // base directory, unlike the per-model helpers below.
            try await ModelHub.download(
                .cohereTranscribeCoreml, to: locations.root,
                progressHandler: { update in
                    progress(update.fractionCompleted * 0.8, "Downloading Cohere Transcribe")
                }
            )
            // The first load compiles for the Neural Engine and takes minutes
            // on some machines; saying so is what stops it reading as a hang.
            progress(0.8, "Preparing Cohere Transcribe — the first time takes a few minutes")
            cohereModels = try await CoherePipeline.loadModels(
                encoderDir: directory, decoderDir: directory, vocabDir: directory
            )

        case .cohere2Nano, .cohere2:
            let name = Self.cohere2Name(unit)
            // No delete first: every file is checked against its digest and
            // only a wrong or missing one is fetched again, so a failed
            // download leaves the working files in place.
            try await Self.cohere2Snapshot(unit).download(to: directory) { fraction in
                progress(fraction * 0.9, "Downloading \(name)")
            }
            // The first load compiles the models for this Mac's chips.
            progress(0.9, "Preparing \(name)")
            let runner = CohereTranscribe2Runner(directory: directory)
            try await runner.load()
            cohere2Engines[unit] = runner

        case .canary:
            // ModelHub appends the repository folder itself, and the variant
            // narrows the download to the INT4 build.
            try await ModelHub.download(
                .canary1bV2, to: locations.root, variant: CanaryPrecision.int4.rawValue,
                progressHandler: { update in
                    progress(update.fractionCompleted * 0.9, "Downloading Canary")
                }
            )
            progress(0.9, "Preparing Canary")
            canaryModels = try CanaryModels.load(from: directory, precision: .int4)

        case .ctcAligner:
            _ = try await CtcModels.download(to: directory, variant: .ctc06b)
            progress(0.9, "Preparing the aligner")
            let models = try await CtcModels.load(from: directory, variant: .ctc06b)
            let tokenizer = try await AlignerTokenizer.load()
            alignerModels = (models, tokenizer)

        case .diarizer:
            progress(0, "Downloading speaker models")
            diarizerModels = try await OfflineDiarizerModels.load(
                from: directory, configuration: Self.diarizerModelConfiguration()
            )

        case .nemotronDiarizer:
            // Download only: the compile that a first load costs runs in the
            // background after the install, see `startNemotronPreparation`.
            try await nemotron.download(root: locations.root, progress: progress)

        case .voiceActivity:
            // ModelHub appends the repository folder itself, as for Cohere.
            progress(0, "Downloading the voice detector")
            voiceActivity = try await Self.loadVoiceActivity(root: locations.root)
        }

        receipts[unit] = LocalUnitReceipt(
            revision: LocalSpeechStack.revision(for: unit),
            bytes: DirectorySize.bytes(of: locations.containerDirectory(for: unit)),
            installedAt: Date(),
            detail: detail
        )
    }

    /// Removes one unit's files and receipt.
    ///
    /// An install of *other* units keeps running: cancelling it would report a
    /// failure for something the user did not do. One that is fetching this
    /// unit is cancelled, because it would otherwise write back the files
    /// being deleted and rewrite the receipt.
    public func remove(unit: LocalModelUnit) {
        if installing.contains(unit) {
            installGeneration += 1
            installTask?.cancel()
            installTask = nil
            installing = []
        }
        // Only a delete stops the compile. Unloading for the idle release must
        // not, and the compile holds a lease so that release waits for it.
        if unit == .nemotronDiarizer { cancelNemotronPreparation() }
        unload(unit)
        try? FileManager.default.removeItem(at: locations.containerDirectory(for: unit))
        receipts[unit] = nil
        try? receiptStore.write(receipts)
        refreshState()
    }

    func unload(_ unit: LocalModelUnit) {
        switch unit {
        case .whisper: whisper = nil
        case .parakeet: parakeetManager = nil
        case .parakeetUltra: parakeetUltraManager = nil
        case .cohere: cohereModels = nil
        case .cohere2Nano, .cohere2: cohere2Engines[unit] = nil
        case .canary: canaryModels = nil
        case .ctcAligner: alignerModels = nil
        case .diarizer: diarizerModels = nil
        // Loaded and released inside each diarization call, and the background
        // compile is not stopped by an unload; see `remove`.
        case .nemotronDiarizer: break
        case .voiceActivity: voiceActivity = nil
        }
    }

    /// Waits for an install already running, and refuses rather than starting
    /// one.
    ///
    /// For the work that happens because voice memory is on rather than because
    /// the user chose a local backend. A cloud-only configuration must not
    /// discover, mid-meeting, that it is fetching gigabytes nobody asked for.
    ///
    /// - Parameter units: what the caller actually needs, defaulting to the
    ///   whole required set. Voice memory names the diarizer, because judging
    ///   it against everything meant that adding any new unit to the required
    ///   set turned voice memory off on every machine already installed: the
    ///   receipt for the new unit is missing, this throws, and the caller reads
    ///   that as "no models" for work the new unit has nothing to do with.
    public func ensureInstalled(units: Set<LocalModelUnit>? = nil) async throws {
        if let installTask {
            _ = try await installTask.value
        }
        let missing = (units ?? required).filter { unit in
            !Self.filesPresent(unit, locations: locations, receipt: receipts[unit])
        }
        guard missing.isEmpty else { throw LocalModelError.notInstalled }
    }

    /// Fetches again the required units an older build pinned to other
    /// files, so a Mac moves to the models this build was measured with
    /// without anyone asking. Returns the units it fetched.
    ///
    /// Only the Cohere 2 units, whose download checks every file against the
    /// pinned revision's digests and swaps the changed ones in together once
    /// all have arrived (`HuggingFaceSnapshot.download`). Nothing is deleted
    /// first, so an update that fails, offline say, leaves the copy that was
    /// there. FluidAudio's downloads, Parakeet's included, skip a model whose
    /// files are present, so fetching those again would record an update that
    /// did not happen; an outdated copy of one of them keeps working as it is.
    @discardableResult
    public func updateOutdated() async throws -> Set<LocalModelUnit> {
        let outdated = required.intersection(Self.updatesInPlace).filter { unit in
            guard let receipt = receipts[unit], Self.filesPresent(unit, locations: locations, receipt: receipt)
            else { return false }
            return !receipt.matchesCurrentBuild(for: unit)
        }
        guard !outdated.isEmpty else { return [] }
        _ = try await install(units: outdated, outdated: outdated)
        return outdated
    }

    static let updatesInPlace: Set<LocalModelUnit> = [.cohere2Nano, .cohere2]

    // MARK: - loading

    /// The loaded Whisper transcriber.
    ///
    /// The actor owns the loaded handles, so nothing else can load a second
    /// copy. It does not serialise the work itself: an actor yields at every
    /// await, so a caller that wants one decode at a time asks for one
    /// (`runChunks` does, for a local engine).
    internal func loadedWhisper() async throws -> LoadedWhisper {
        if let whisper { return whisper }
        guard let receipt = receipts[.whisper],
            Self.filesPresent(.whisper, locations: locations, receipt: receipt)
        else { throw LocalModelError.notInstalled }
        let pipeline = try await LoadedWhisper.load(
            model: LocalSpeechStack.whisperModel,
            downloadBase: locations.whisperBase,
            modelFolder: receipt.detail ?? locations.whisperModelFolder.path
        )
        whisper = pipeline
        return pipeline
    }

    /// Where the diarizer's segmentation, embedding and PLDA models compute.
    /// FluidAudio keeps its feature extractor on the CPU whatever this says.
    ///
    /// The CPU and Neural Engine, not FluidAudio's default of every unit. With
    /// the GPU allowed, a diarization held about 640 MB of GPU buffers while it
    /// ran, for no gain: on the 14 held-out bench cases this setting scored
    /// the same or better on DER, tcpWER, attribution and speaker count, and
    /// took no longer. The CPU alone scored about the same and took nearly
    /// three times as long on a one-hour meeting.
    public static func diarizerModelConfiguration() -> MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        return configuration
    }

    /// The loaded diarizer models, shared across every manager instance so a
    /// re-analysis does not reload 21 MB of CoreML.
    func loadedDiarizerModels() async throws -> OfflineDiarizerModels {
        if let diarizerModels { return diarizerModels }
        guard let receipt = receipts[.diarizer],
            Self.filesPresent(.diarizer, locations: locations, receipt: receipt)
        else { throw LocalModelError.notInstalled }
        if Self.diarizerNeedsAdoption(receipt: receipt) {
            let models = try await adoptOlderDiarizerInstall()
            diarizerModels = models
            return models
        }
        // Nothing is downloaded from here. Anything missing at this point is a
        // deleted or damaged install, and it should say so rather than quietly
        // pulling files in the middle of processing a meeting.
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = false }
        let models = try await OfflineDiarizerModels.load(
            from: locations.diarizerDirectory, configuration: Self.diarizerModelConfiguration()
        )
        diarizerModels = models
        return models
    }

    /// Whether the diarizer on disk came from a FluidAudio build older than
    /// this one. FluidAudio 0.18 pins the diarizer repository to one revision
    /// and loads offline only from a folder tagged with it. Installs written
    /// by 0.15 carry no tag, so an offline load reports every file missing
    /// although all of them are on disk.
    public static func diarizerNeedsAdoption(receipt: LocalUnitReceipt) -> Bool {
        !receipt.matchesCurrentBuild(for: .diarizer)
    }

    /// Lets FluidAudio check an older install against its pinned revision once,
    /// with the network allowed: it lists the revision, keeps every file whose
    /// content matches, tags the folder, and fetches only files that differ.
    /// The receipt is rewritten afterwards so later loads stay offline.
    private func adoptOlderDiarizerInstall() async throws -> OfflineDiarizerModels {
        let models = try await OfflineDiarizerModels.load(
            from: locations.diarizerDirectory, configuration: Self.diarizerModelConfiguration()
        )
        receipts[.diarizer] = LocalUnitReceipt(
            revision: LocalSpeechStack.revision(for: .diarizer),
            bytes: DirectorySize.bytes(of: locations.containerDirectory(for: .diarizer)),
            installedAt: Date(),
            detail: receipts[.diarizer]?.detail
        )
        try? receiptStore.write(receipts)
        refreshState()
        Log.processing.info("older diarizer install adopted for the current build")
        return models
    }

    func loadedParakeet() async throws -> AsrManager {
        if let parakeetManager { return parakeetManager }
        guard Self.filesPresent(.parakeet, locations: locations, receipt: receipts[.parakeet])
        else { throw LocalModelError.notInstalled }
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = false }
        let models = try await AsrModels.load(
            from: locations.parakeetDirectory, version: .v3, encoderPrecision: .int8
        )
        let manager = AsrManager(models: models)
        parakeetManager = manager
        return manager
    }

    func loadedParakeetUltra() async throws -> AsrManager {
        if let parakeetUltraManager { return parakeetUltraManager }
        guard Self.filesPresent(.parakeetUltra, locations: locations, receipt: receipts[.parakeetUltra])
        else { throw LocalModelError.notInstalled }
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = false }
        let models = try await AsrModels.load(from: locations.parakeetUltraDirectory, version: .ultra)
        let manager = AsrManager(models: models)
        parakeetUltraManager = manager
        return manager
    }

    private func loadedCohere() async throws -> CoherePipeline.LoadedModels {
        if let cohereModels { return cohereModels }
        guard Self.filesPresent(.cohere, locations: locations, receipt: receipts[.cohere])
        else { throw LocalModelError.notInstalled }
        let models = try await CoherePipeline.loadModels(
            encoderDir: locations.cohereDirectory,
            decoderDir: locations.cohereDirectory,
            vocabDir: locations.cohereDirectory
        )
        cohereModels = models
        return models
    }

    private func loadedCanary() throws -> CanaryModels {
        if let canaryModels { return canaryModels }
        guard Self.filesPresent(.canary, locations: locations, receipt: receipts[.canary])
        else { throw LocalModelError.notInstalled }
        let models = try CanaryModels.load(from: locations.canaryDirectory, precision: .int4)
        canaryModels = models
        return models
    }

    /// The loaded voice detector.
    func loadedVoiceActivity() async throws -> VadManager {
        if let voiceActivity { return voiceActivity }
        guard Self.filesPresent(.voiceActivity, locations: locations, receipt: receipts[.voiceActivity])
        else { throw LocalModelError.notInstalled }
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = false }
        let manager = try await Self.loadVoiceActivity(root: locations.root)
        voiceActivity = manager
        return manager
    }

    private static func loadVoiceActivity(root: URL) async throws -> VadManager {
        let models = try await ModelHub.loadModels(
            .vad, modelNames: Array(ModelNames.VAD.requiredModels), directory: root
        )
        guard let model = models[ModelNames.VAD.sileroVadFile] else {
            throw LocalModelError.notInstalled
        }
        return VadManager(config: .default, vadModel: model)
    }

    private func loadedAligner() async throws -> (models: CtcModels, tokenizer: CtcTokenizer) {
        if let alignerModels { return alignerModels }
        guard Self.filesPresent(.ctcAligner, locations: locations, receipt: receipts[.ctcAligner])
        else { throw LocalModelError.notInstalled }
        let models = try await CtcModels.loadDirect(from: locations.alignerDirectory, variant: .ctc06b)
        let tokenizer = try await AlignerTokenizer.load()
        alignerModels = (models, tokenizer)
        return alignerModels!
    }

    // MARK: - transcription and alignment

    /// Parakeet over a whole track, on the actor so it queues behind every
    /// other heavy job.
    func transcribeParakeet(audio: URL) async throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord], durationSeconds: Double
    ) {
        let modelLease = lease()
        defer { modelLease.release() }
        return try await transcribeTdt(audio: audio, with: try await loadedParakeet())
    }

    /// Parakeet Ultra over a whole track, the same pass as `transcribeParakeet`
    /// with the post-trained weights.
    func transcribeParakeetUltra(audio: URL) async throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord], durationSeconds: Double
    ) {
        let modelLease = lease()
        defer { modelLease.release() }
        return try await transcribeTdt(audio: audio, with: try await loadedParakeetUltra())
    }

    private func transcribeTdt(audio: URL, with manager: AsrManager) async throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord], durationSeconds: Double
    ) {
        var decoderState = TdtDecoderState.make()
        let result = try await manager.transcribe(audio, decoderState: &decoderState)
        let words = buildWordTimings(from: result.tokenTimings ?? []).map {
            CtcForcedAlignment.AlignedWord(
                text: $0.word, start: $0.startTime, end: $0.endTime
            )
        }
        return (result.text, words, result.duration)
    }

    /// Cohere over one chunk, on the actor for the same reason. Text only;
    /// the aligner supplies the timings afterwards.
    func transcribeCohere(audio: URL) async throws -> String {
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try await loadedCohere()
        let samples = try MonoAudioDecoder.loadMono16k(audio)
        guard !samples.isEmpty else { return "" }
        let pipeline = CoherePipeline()
        let result = try await pipeline.transcribeLong(audio: samples, models: models)
        return result.text
    }

    /// A whole track through Cohere Transcribe 2, with the model's own word
    /// timings.
    func transcribeCohere2(unit: LocalModelUnit, audio: URL, wording: TranscriptWording) async throws -> (
        text: String, words: [CtcForcedAlignment.AlignedWord], durationSeconds: Double
    ) {
        let modelLease = lease()
        defer { modelLease.release() }
        // The work runs on the runner's actor; this one is free meanwhile.
        return try await loadedCohere2(unit).transcribe(audio: audio, mode: wording)
    }

    func loadedCohere2(_ unit: LocalModelUnit) throws -> CohereTranscribe2Runner {
        if let runner = cohere2Engines[unit] { return runner }
        guard Self.filesPresent(unit, locations: locations, receipt: receipts[unit]) else {
            throw LocalModelError.notInstalled
        }
        let runner = CohereTranscribe2Runner(directory: locations.directory(for: unit))
        cohere2Engines[unit] = runner
        return runner
    }

    static func cohere2Snapshot(_ unit: LocalModelUnit) -> HuggingFaceSnapshot {
        unit == .cohere2
            ? HuggingFaceSnapshot(
                repository: LocalSpeechStack.cohere2Repository, revision: LocalSpeechStack.cohere2Revision)
            : HuggingFaceSnapshot(
                repository: LocalSpeechStack.cohere2NanoRepository, revision: LocalSpeechStack.cohere2NanoRevision)
    }

    static func cohere2Name(_ unit: LocalModelUnit) -> String {
        unit == .cohere2 ? "Cohere Transcribe 2" : "Cohere Transcribe 2 Nano"
    }

    /// One chunk through Canary. The chunk is one model window long, so the
    /// manager's own overlap stitching never runs.
    func transcribeCanary(audio: URL) async throws -> String {
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try loadedCanary()
        let samples = try MonoAudioDecoder.loadMono16k(audio)
        guard !samples.isEmpty else { return "" }
        let manager = CanaryManager(models: models)
        return try await manager.transcribe(audio: samples)
    }

    /// Silero over one whole track, reporting a probability every 256 ms.
    ///
    /// Deliberately not on this actor's heavy-job path in the sense that
    /// matters: it takes seconds where a transcription pass takes minutes. It
    /// is here because the actor owns the loaded model.
    ///
    /// The samples are pulled a block at a time and re-blocked to the model's
    /// window here, so the read never runs ahead of the model and the track is
    /// never held whole: two hours at 16 kHz float32 is over 400 MB.
    func detectVoiceActivity(
        reading next: @escaping @Sendable () async throws -> [Float]?
    ) async throws -> VoiceActivityProfile {
        let modelLease = lease()
        defer { modelLease.release() }
        let manager = try await loadedVoiceActivity()
        let window = VadManager.chunkSize
        var state = await manager.makeStreamState()
        var pending: [Float] = []
        pending.reserveCapacity(window * 2)
        var values: [Float] = []

        while let block = try await next() {
            // A quit or a cancelled job stops the pass here. Without it the
            // whole track is still decoded and judged after the caller has
            // gone, which is what the push version's `onTermination` covered.
            try Task.checkCancellation()
            pending.append(contentsOf: block)
            while pending.count >= window {
                let result = try await manager.processStreamingChunk(
                    Array(pending.prefix(window)), state: state
                )
                state = result.state
                values.append(result.probability)
                pending.removeFirst(window)
            }
        }
        // The tail is padded by the model rather than dropped, so a segment in
        // the last quarter-second of a track still has a reading to be judged
        // against.
        if !pending.isEmpty {
            let result = try await manager.processStreamingChunk(pending, state: state)
            values.append(result.probability)
        }

        return VoiceActivityProfile(
            windowSeconds: Double(window) / Double(VadManager.sampleRate), values: values
        )
    }

    /// Forces the given text against the audio and returns timed segments.
    ///
    /// Words the tokenizer cannot represent keep their place by inheriting the
    /// gap between their timed neighbours, so the output always carries every
    /// word of the input text in order.
    func alignTranscript(audio: URL, text: String) async throws -> [RawTranscriptSegment] {
        let rawWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawWords.isEmpty else { return [] }
        let modelLease = lease()
        defer { modelLease.release() }
        let loaded = try await loadedAligner()
        let samples = try MonoAudioDecoder.loadMono16k(audio)
        guard !samples.isEmpty else { throw LocalModelError.audioUnreadable(audio.lastPathComponent) }

        let spotter = CtcKeywordSpotter(models: loaded.models)
        let result = try await spotter.spotKeywordsWithLogProbs(
            audioSamples: samples,
            customVocabulary: CustomVocabularyContext(terms: [])
        )
        guard !result.logProbs.isEmpty, result.frameDuration > 0 else {
            throw TranscriptAlignmentRefused(reason: "the aligner produced no frames")
        }

        // The CTC vocabulary has no punctuation or case, so tokenization works
        // on a normalised copy while the output keeps the words as written.
        var tokenized: [CtcForcedAlignment.TokenizedWord] = []
        var alignableIndex: [Int] = []
        for (index, word) in rawWords.enumerated() {
            let bare = word.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
            let tokens = bare.isEmpty ? [] : loaded.tokenizer.encode(bare)
            if !tokens.isEmpty {
                tokenized.append(CtcForcedAlignment.TokenizedWord(text: word, tokens: tokens))
                alignableIndex.append(index)
            }
        }
        guard !tokenized.isEmpty,
            var alignedSubset = CtcForcedAlignment.align(
                logProbs: result.logProbs,
                frameDuration: result.frameDuration,
                blankId: spotter.blankId,
                words: tokenized
            )
        else {
            throw TranscriptAlignmentRefused(reason: "no monotonic path through \(rawWords.count) words")
        }
        alignedSubset = CtcForcedAlignment.spreadCrammedRuns(
            alignedSubset, frameDuration: result.frameDuration
        )

        // Put untokenizable words back, spanning the gap they sit in.
        var timed = [CtcForcedAlignment.AlignedWord?](repeating: nil, count: rawWords.count)
        for (position, word) in alignedSubset.enumerated() {
            timed[alignableIndex[position]] = word
        }
        var full: [CtcForcedAlignment.AlignedWord] = []
        for (index, word) in rawWords.enumerated() {
            if let placed = timed[index] {
                full.append(placed)
            } else {
                let start = full.last?.end ?? 0
                let end = timed[(index + 1)...].compactMap { $0 }.first?.start ?? start
                full.append(
                    CtcForcedAlignment.AlignedWord(
                        text: word, start: start, end: max(start, end)
                    ))
            }
        }

        return CtcForcedAlignment.segments(
            from: full,
            pauseSeconds: LocalAlignmentTuning.segmentPauseSeconds,
            maximumSeconds: LocalAlignmentTuning.segmentMaximumSeconds
        )
    }

    // MARK: - prepared diarization cache

    func preparedDiarization(for key: String) -> PreparedDiarization? {
        prepared?.key == key ? prepared?.value : nil
    }

    func cachePreparedDiarization(
        _ value: PreparedDiarization, source: DiskBackedAudioSampleSource, for key: String
    ) {
        if let existing = prepared, existing.key != key { existing.source.cleanup() }
        prepared = (key, value, source)
    }

    public func clearPreparedDiarization() {
        prepared?.source.cleanup()
        prepared = nil
    }

    private static func message(for error: Error) -> String {
        if LocalModelError.isCancellation(error) { return "Download cancelled." }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return "Could not reach the model server. Check the network and try again."
        }
        return "The speech models could not be installed."
    }
}

public enum LocalModelError: LocalProcessingFailure, DiagnosticCodeProviding, CustomStringConvertible, Sendable {
    case notInstalled
    case audioUnreadable(String)
    case installFailed(String)

    /// Whether an install stopped because someone cancelled it. A download
    /// through `URLSession` reports that as a URL error rather than as
    /// `CancellationError`.
    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    public var description: String {
        switch self {
        case .notInstalled: "the local speech models are not installed"
        case .audioUnreadable(let reason): "audio could not be read: \(reason)"
        case .installFailed(let reason): "the models could not be installed: \(reason)"
        }
    }

    public var userMessage: String {
        switch self {
        case .notInstalled:
            "Pipit needs to download its speech models before it can process this meeting."
        case .audioUnreadable:
            "The recording could not be read for processing."
        case .installFailed:
            "The speech models could not be installed."
        }
    }

    /// Not retried within a run: a download that failed needs the connection
    /// back, a readable recording or a different transcript is what changes the
    /// outcome, and retrying straight away would only repeat the failure. A
    /// later launch can still succeed where the install failed (see `cause`).
    public var isRetryable: Bool { false }

    /// Installing the models is the fix, and so is a connection that was down
    /// while they downloaded. A recording that cannot be read stays unreadable.
    public var cause: FailureCause {
        switch self {
        case .notInstalled: .fixedInSettings
        case .installFailed: .clearsByWaiting
        case .audioUnreadable: .sameResultEachTime
        }
    }

    /// The reasons are left out: they are the underlying error's own words.
    public var diagnosticCode: DiagnosticCode {
        switch self {
        case .notInstalled: DiagnosticCode("model", "not_installed")
        case .audioUnreadable: DiagnosticCode("model", "audio_unreadable")
        case .installFailed: DiagnosticCode("model", "install", detail: "failed")
        }
    }
}
