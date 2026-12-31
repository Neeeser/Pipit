import AVFoundation
import Foundation
import PipitAudio
import PipitCore
import PipitLocalAI
import PipitServices
import PipitSpeakers

/// Replays a recorded meeting through the live transcript the app runs.
///
/// Both raw tracks are cut into buffers the size the sources deliver and
/// pushed into the session's queue, as capture does, at recorded speed or as
/// fast as the machine allows. Every pass reports dropped buffers. Only
/// recorded speed measures delay and speaker labels. The speaker store is
/// opened only with `--recognize`,
/// which scores named voices using only samples traceable to other meetings.
/// Replaying a meeting leaves the stored profiles intact.
enum LiveSessionCommand {
    struct Options {
        var meeting: URL
        var applicationSupport: URL
        var engine: LocalTranscriptionModel
        var wording: TranscriptWording = .verbatim
        /// 1 feeds at recorded speed; 0 feeds as fast as the session drains.
        var pace: Double
        var limitSeconds: Double?
        /// Looks remote voices up in the person's speaker store.
        var recognize = false
        var truth: URL?
        var showText = false
        var checkReplay = false
    }

    /// Frames per buffer at 16 kHz: the microphone tap delivers about 85 ms,
    /// the process tap about 10 ms.
    private static let micFrames = 1_365
    private static let remoteFrames = 160

    static func run(_ options: Options) async -> Int32 {
        let replay: LiveReplay
        do {
            replay = try LiveReplay(options)
        } catch {
            note("live-session: \(error)")
            return 1
        }
        if options.checkReplay && !LiveReplayCheck.canExerciseBacklog(replay.tracks) {
            note("live-session: --check-replay needs more than ten minutes of remote audio.")
            return 1
        }
        var first = options
        if options.checkReplay {
            first.pace = 1
            print("Checking playback at recorded speed.")
        }
        switch await play(replay, options: first) {
        case .failed(let code): return code
        case .completed(let recorded):
            guard options.checkReplay else { return 0 }
            print("Checking fast playback.")
            var fast = options
            fast.pace = 0
            switch await play(replay, options: fast) {
            case .failed(let code): return code
            case .completed(let accelerated):
                let lead = replay.tracks.first { $0.track == .remote }?.leadFrames ?? 0
                if let problem = LiveReplayCheck.mismatch(
                    recorded: recorded, fast: accelerated, remoteStart: Double(lead) / 16_000)
                {
                    note("live-session: \(problem)")
                    return 4
                }
                print("All \(recorded.count) lines matched by track, text and timestamps.")
                return 0
            }
        }
    }

    private enum Playback {
        case failed(Int32)
        case completed([LiveTranscriptLine])
    }

    private static func play(_ replay: LiveReplay, options: Options) async -> Playback {
        let seconds = replay.seconds
        let models = LocalModelManager(applicationSupport: options.applicationSupport)
        let model = await LiveTranscriptModel()
        let scratch = options.applicationSupport.appendingPathComponent("live-replay/\(UUID())", isDirectory: true)
        var speakers: SpeakerRecognitionService?
        var meetingID = "replay"
        if options.recognize {
            do {
                struct Recording: Decodable {
                    let id: String
                    let absorbedMeetingIDs: [String]?
                }
                let metadata = MeetingLayout(root: options.meeting).metadata
                let recording = try JSONDecoder().decode(Recording.self, from: Data(contentsOf: metadata))
                guard !recording.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    note("live-session: --recognize needs a meeting ID to exclude the recording under test")
                    return .failed(1)
                }
                meetingID = recording.id
                let store = try SpeakerStore(
                    url: SpeakerStore.defaultURL(applicationSupport: options.applicationSupport))
                speakers = SpeakerRecognitionService(
                    store: store, replayMeetings: Set([meetingID] + (recording.absorbedMeetingIDs ?? [])))
            } catch {
                note("live-session: cannot prepare voice recognition: \(error)")
                return .failed(1)
            }
        }
        let session = LiveTranscriptSession(
            meetingID: meetingID, engine: options.engine, wording: options.wording, models: models,
            speakers: speakers,
            speakerSettings: SpeakerRecognitionSettings(), scratch: scratch, model: model
        )
        // How long after the words were spoken each update arrived, by
        // whether it was the first grey reading of a line or its final text.
        let delays = LockedBox<(first: [Double], final: [Double], open: Set<CaptureTrack>)>(([], [], []))
        let clock = LockedBox<Date?>(nil)
        await MainActor.run {
            model.onUpdate = { update, track in
                guard let start = clock.withLock({ $0 }), options.pace == 1 else { return }
                let now = Date().timeIntervalSince(start)
                delays.withLock { state in
                    defer {
                        if update.isFinal || update.text.isEmpty { state.open.remove(track) }
                    }
                    guard !update.text.isEmpty else { return }
                    let bounds: (start: Double, end: Double)
                    if let reference = replay.reference {
                        guard let measured = reference.bounds(update, track: track) else { return }
                        bounds = measured
                    } else {
                        bounds = (update.start, update.end)
                    }
                    if state.open.insert(track).inserted { state.first.append(now - bounds.start) }
                    if update.isFinal { state.final.append(now - bounds.end) }
                }
            }
        }
        let began = Date()
        await session.start(waitForEngines: options.pace == 0)
        note(String(format: "live-session: engine ready in %.1fs", Date().timeIntervalSince(began)))
        if case .unavailable(let reason) = await model.state {
            note("live-session: \(reason)")
            return .failed(2)
        }

        let fedBox = LockedBox<Double>(0)
        let monitor = Task {
            var worst: Double = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let fed = fedBox.withLock { $0 }
                let processed = await session.processedSeconds
                worst = max(worst, fed - processed)
            }
            return worst
        }

        // PIPIT_STALL_MAIN_SECONDS holds the main thread that long, 20 s in,
        // the way an open menu or a window appearing does in the app. The
        // session must not fall behind while it is held.
        if let stall = Double(ProcessInfo.processInfo.environment["PIPIT_STALL_MAIN_SECONDS"] ?? "") {
            Task.detached {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                await MainActor.run { Thread.sleep(forTimeInterval: stall) }
            }
        }
        let feedStart = Date()
        clock.withLock { $0 = feedStart }
        let origin = 1_000.0
        var tracks = replay.tracks
        while let index = tracks.indices.filter({ tracks[$0].position < tracks[$0].samples.count })
            .min(by: { tracks[$0].nextFrame < tracks[$1].nextFrame })
        {
            let next = tracks[index]
            let start = next.position
            let count = min(next.track == .mic ? micFrames : remoteFrames, next.samples.count - start)
            let hostTime = origin + Double(next.nextFrame) / 16_000
            guard let packet = packet(next.samples[start..<start + count], hostTime: hostTime) else {
                await session.stop()
                monitor.cancel()
                note("live-session: cannot create an audio buffer")
                return .failed(1)
            }
            session.queue.push(packet, track: next.track)
            tracks[index].position += count
            let fed = Double(LiveReplayTrack.fedFrames(tracks)) / 16_000
            fedBox.withLock { $0 = fed }
            if options.pace == 0 {
                // As fast as the session drains, never faster, so the number
                // measured is its speed rather than the queue's size.
                while session.queue.count > session.queue.capacity / 2 {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
            } else {
                let due = fed / options.pace - Date().timeIntervalSince(feedStart)
                if due > 0.005 { try? await Task.sleep(nanoseconds: UInt64(due * 1_000_000_000)) }
            }
        }
        let fedFor = Date().timeIntervalSince(feedStart)
        await session.stop()
        let total = Date().timeIntervalSince(feedStart)
        monitor.cancel()
        let worstLag = await monitor.value
        let transcript = await model.transcript
        let dropped = await session.droppedBuffers
        let speech = transcript.lines.filter { $0.kind != .note }
        print(
            String(
                format: """
                    audio            %.0f s
                    fed in           %.0f s, settled after %.0f s (%.1fx real time)
                    dropped buffers  %d
                    lines            %d (%d you, %d others)
                    """,
                seconds, fedFor, total, seconds / max(total, 0.001), dropped,
                speech.count, speech.filter { $0.kind == .speech(.mic) }.count,
                speech.filter { $0.kind == .speech(.remote) }.count
            ))
        if options.showText {
            for line in speech {
                guard case .speech(let track) = line.kind else { continue }
                print(String(format: "%7.2f-%7.2f  ", line.start, line.end) + track.rawValue + "  " + line.text)
            }
        }
        guard reportWordErrors(speech, reference: replay.reference, dropped: dropped, emit: { print($0) }) else {
            note("live-session: dropped audio. Replay the recording before comparing scores.")
            return .failed(3)
        }
        guard options.pace == 1 else {
            if !options.checkReplay { print("Use --pace 1 to measure speaker labels and live delays.") }
            return .completed(speech)
        }
        print(String(format: "worst lag        %.1f s behind the audio fed", worstLag))
        let labelled = Set(transcript.turns.map(\.speaker))
        let passes = await session.speakerPasses
        print("speakers         \(labelled.count) labelled on the call audio, \(passes) speaker passes")
        let measured = delays.withLock { $0 }
        let timing = replay.reference == nil ? "engine boundaries" : "reference speech"
        print("line timing      from \(timing)")
        print("first words      " + summary(measured.first) + " after start")
        print("line settles     " + summary(measured.final) + " after end")
        // How the call audio's lines were labelled when the call ended: a
        // recognised name, a numbered speaker, or nothing yet.
        let remote = speech.filter { $0.kind == .speech(.remote) }
        let labels = remote.map { transcript.speaker(of: $0) }
        let named = labels.filter { $0.map { transcript.names[$0] != nil } ?? false }.count
        let unlabelled = labels.filter { $0 == nil }.count
        print(
            String(
                format: "remote labels    %d named, %d numbered, %d unlabelled; %d of %d speakers named",
                named, remote.count - named - unlabelled, unlabelled, transcript.names.count, labelled.count))
        return .completed(speech)
    }

    static func reportWordErrors(
        _ speech: [LiveTranscriptLine], reference: LiveReference?, dropped: Int, emit: (String) -> Void
    ) -> Bool {
        guard dropped == 0 else { return false }
        if let reference {
            for track in CaptureTrack.allCases {
                let label = track == .mic ? "microphone       " : "remote           "
                emit(label + reference.score(speech, track: track).report)
            }
        }
        return true
    }

    private static func summary(_ values: [Double]) -> String {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return "no timed lines" }
        func percentile(_ fraction: Double) -> Double {
            sorted[Int(ceil(Double(sorted.count) * fraction)) - 1]
        }
        return String(
            format: "%d lines, %.2f s median, %.2f s at the 90th percentile",
            sorted.count, percentile(0.5), percentile(0.9))
    }

    private static func packet(_ samples: ArraySlice<Float>, hostTime: Double) -> AudioBufferPacket? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { channel.update(from: base, count: samples.count) }
        }
        return AudioBufferPacket(buffer: buffer, hostTime: hostTime)
    }
}
