import Foundation
import PipitCore
import PipitLocalAI

/// Which engine writes the live text: the one the person picked in Settings,
/// or, until they pick one, the recommended engine whenever its model is on
/// this Mac.
extension PipitRuntime {
    /// The person's pick from the live engine list. It stays until they pick
    /// again or its model goes.
    public func pickLiveEngine(_ engine: LocalTranscriptionModel) {
        var updated = settings
        updated.live.engine = engine
        updated.live.enginePickedInSettings = true
        update(settings: updated)
    }

    /// Writes the live text with `engine` from the next recording on, without
    /// counting as the person's pick.
    func applyLiveEngine(_ engine: LocalTranscriptionModel) {
        guard settings.live.engine != engine else { return }
        var updated = settings
        updated.live.engine = engine
        update(settings: updated)
    }

    /// Until the person picks a live engine, uses the recommended one while
    /// its model is on this Mac, and the preferred one otherwise.
    func followRecommendedLiveEngine() {
        guard !settings.live.enginePickedInSettings else { return }
        let installed = Set(LocalModelUnit.allCases.filter { localModelState.present.bytes(for: $0) != nil })
        let engine = LiveTranscriptSettings.automaticEngine(installed: installed)
        guard engine != settings.live.engine else { return }
        Log.app.notice("live engine set to \(engine.rawValue, privacy: .public)")
        applyLiveEngine(engine)
    }

    /// Switches live text away from an engine whose model is not on disk, as
    /// the saved transcript's fallback does, so a recording shows live text
    /// rather than a request to download. With nothing to switch to, the live
    /// window says which model to download.
    public func fallBackFromMissingLiveEngine(evenWhileBusy: Bool = false) {
        guard evenWhileBusy || (transcriptionDownload == nil && !localModelState.isBusy) else { return }
        let installed = Set(LocalModelUnit.allCases.filter { localModelState.present.bytes(for: $0) != nil })
        guard
            let fallback = LocalTranscriptionModel.fallback(
                for: settings.live.engine, installed: installed, offered: LiveTranscriptSettings.engines)
        else { return }
        Log.app.notice("live engine model missing, switched to \(fallback.rawValue, privacy: .public)")
        applyLiveEngine(fallback)
    }
}
