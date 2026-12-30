import Foundation
import PipitBench
import PipitCore
import Testing

@testable import PipitEval
@testable import PipitServices

@Suite("Live replay")
struct LiveReplayTests {
    @Test("pacing includes the late track's lead-in and continues after the first track ends")
    func staggeredTracks() {
        let mic = LiveReplayTrack(track: .mic, samples: [0, 0], leadFrames: 0, position: 2)
        var remote = LiveReplayTrack(track: .remote, samples: [0, 0, 0], leadFrames: 1, position: 2)
        #expect(remote.nextFrame == 3)
        #expect(LiveReplayTrack.fedFrames([mic, remote]) == 3)
        remote.position += 1
        #expect(LiveReplayTrack.fedFrames([mic, remote]) == 4)
    }

    @Test("A fast replay keeps every chunk when the engine falls behind")
    func replayBacklog() async {
        let feed = LiveTranscriptSession.EngineFeed(capacity: 1, waitForSpace: true)
        let producer = Task {
            for start in 0..<100 {
                let kept = await feed.send(.init(samples: [0], start: start))
                if !kept { break }
            }
            feed.finish()
        }
        var received: [Int] = []
        for await chunk in feed.chunks { received.append(chunk.start) }
        await producer.value
        #expect(received == Array(0..<100))
    }

    @Test("A live recording keeps the newest audio and reports the lost chunk")
    func liveBacklog() async {
        let feed = LiveTranscriptSession.EngineFeed(capacity: 1, waitForSpace: false)
        let first = await feed.send(.init(samples: [0], start: 0))
        let second = await feed.send(.init(samples: [1], start: 1))
        feed.finish()
        #expect(first)
        #expect(!second)
        var iterator = feed.chunks.makeAsyncIterator()
        let latest = await iterator.next()
        #expect(latest?.start == 1)
    }

    private var reference: LiveReference {
        let words: [BenchTruth.Word] = [
            .init(start: 1, end: 1.2, text: "Yes", speaker: "local", truncated: false),
            .init(start: 1.1, end: 1.5, text: "Yes", speaker: "guest", truncated: false),
            .init(start: 2, end: 2.2, text: "Yes", speaker: "local", truncated: false),
            .init(start: 3, end: 3.5, text: "Later", speaker: "guest", truncated: false),
        ]
        let truth = BenchTruth(
            meeting: "repeat", source: "test", windowStart: nil, windowSeconds: 4,
            speakers: ["local", "guest"], agentToSpeaker: ["A": "local", "B": "guest"],
            words: words, turns: words.map { .init(speaker: $0.speaker, start: $0.start, end: $0.end) })
        return LiveReference(truth: truth, localSpeaker: "local", seconds: 3.25)
    }

    @Test("words cut off by a late remote start are excluded only on the remote track")
    func lateRemote() {
        var sample = reference
        sample.remoteStart = 1.3
        #expect(sample.score([], track: .remote).words == 0)
        #expect(sample.score([], track: .remote).shortTurns == 0)
        #expect(sample.score([], track: .mic).words == 2)
        let update = LiveTextUpdate(text: "Yes", isFinal: true, start: 1.3, end: 1.8)
        #expect(sample.bounds(update, track: .remote) == nil)
    }

    @Test("lag is measured from speech on the right track, ignoring padding and clipped words")
    func referenceBounds() {
        let update = LiveTextUpdate(text: "Yes", isFinal: true, start: 0, end: 3.25)
        let local = reference.bounds(update, track: .mic)
        #expect(local?.start == 1)
        #expect(local?.end == 2.2)
        let remote = reference.bounds(update, track: .remote)
        #expect(remote?.start == 1.1)
        #expect(remote?.end == 1.5)
    }

    @Test("score the displayed text once and do not reuse a short reply across turns or tracks")
    func displayedWords() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "yes yes", isFinal: false, start: 0, end: 2.5), track: .mic)
        transcript.apply(.init(text: "Yes.", isFinal: true, start: 0, end: 2.5), track: .mic)
        transcript.apply(.init(text: "next stop", isFinal: true, start: 2.6, end: 3), track: .mic)
        transcript.apply(.init(text: "Yes", isFinal: false, start: 1, end: 2), track: .remote)
        transcript.apply(.init(text: "", isFinal: true, start: 1, end: 2), track: .remote)
        transcript.addNote("Yes", at: 2)
        let mic = reference.score(transcript.lines, track: .mic)
        #expect(mic.shortTurns == 2)
        #expect(mic.missedShortTurns == 1)
        #expect(mic.wordsOutsideSpeech == 2)
        #expect(mic.substitutions == 1)
        #expect(mic.insertions == 1)
        let remote = reference.score(transcript.lines, track: .remote)
        #expect(remote.words == 1)
        #expect(remote.deletions == 1)
        #expect(remote.missedShortTurns == 1)
    }

    @Test("a silent track reports extra words without assigning a word error rate")
    func silence() {
        var sample = reference
        sample.seconds = 0.8
        let line = LiveTranscriptLine(id: 0, kind: .speech(.mic), start: 0, end: 0.7, text: "Next stop", isFinal: true)
        let score = sample.score([line], track: .mic)
        #expect(score.words == 0)
        #expect(score.insertions == 2)
        #expect(score.wordsOutsideSpeech == 2)
        #expect(!score.report.contains("%"))
    }

    @Test("the live benchmark will not mix references or use a personal profile store")
    func liveArguments() {
        let replay = ["live-session", "--meeting", "case", "--engine", "parakeet", "--truth", "truth.json"]
        #expect(Arguments(replay)?.bench.truthFiles.first?.lastPathComponent == "truth.json")
        #expect(Arguments(replay + ["--truth", "other.json"]) == nil)
        #expect(Arguments(replay + ["--recognize"]) == nil)
    }
}
