import Foundation
import PipitCore
import Testing

// What the meeting client's own account of the call is allowed to decide.
//
// The rule behind every test here: the sensor names speakers, it never moves
// boundaries. Slack releases its speaking flag about 1.5 s after the voice
// stops and marks one person at a time, so a turn is a claim about who held the
// floor, not about where an utterance began. Anything that treated a turn as an
// utterance boundary would smear one person's words onto the next.

private func participant(
    _ id: String, _ name: String? = nil, isSelf: Bool = false
) -> SensorParticipant {
    SensorParticipant(id: id, displayName: name, isSelf: isSelf)
}

private func interval(
    _ cluster: String, _ start: Double, _ end: Double
) -> DiarizationInterval {
    DiarizationInterval(start: start, end: end, clusterID: cluster)
}

/// Evidence in which the local user is audibly speaking over `talking` and
/// nowhere else.
///
/// Outside those spans the microphone is quiet and below the call audio, which
/// is what the call audio playing while the user listens looks like. Over
/// `echoDuring` the call audio plays and the cleaned microphone holds what the
/// canceller left of it, which the detector does not call speech.
private func speech(
    seconds: Double, talking: [(Double, Double)],
    echoDuring: [(Double, Double)] = [], window: Double = 0.25
) -> SpeechEvidence {
    let count = Int(seconds / window)
    var mic = [Int8](repeating: -80, count: count)
    var remote = [Int8](repeating: -30, count: count)
    var probability = [Int8](repeating: 0, count: count)
    func windows(_ spans: [(Double, Double)]) -> [Int] {
        spans.flatMap { Array(Int($0.0 / window)..<min(count, Int($0.1 / window))) }
    }
    for index in windows(talking) {
        mic[index] = -20
        remote[index] = -40
        probability[index] = 90
    }
    for index in windows(echoDuring) {
        mic[index] = -58
        remote[index] = -22
        probability[index] = 8
    }
    return SpeechEvidence(
        levelWindowSeconds: window, speechWindowSeconds: window,
        micLevels: mic, remoteLevels: remote, micSpeech: probability
    )
}

private func sensors(
    participants: [SensorParticipant], turns: [(String, Double, Double)],
    unmuted: [String]? = nil
) -> RawSensors {
    RawSensors(
        source: "test",
        participants: participants,
        turns: turns.map { SensorTurn(start: $0.1, end: $0.2, participantID: $0.0) },
        unmutedIDs: unmuted ?? participants.map(\.id)
    )
}

@Suite("SensorTimeline")
struct SensorTimelineTests {
    @Test("consecutive reads of one speaker are one turn")
    func consecutiveReadsOfOneSpeakerAreOneTurn() async throws {
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada"), participant("U2", "Grace")]
        for tick in stride(from: 0.0, through: 2.0, by: 0.25) {
            builder.record(
                SensorObservation(
                    at: tick, participants: roster, speakingID: "U1",
                    unmutedIDs: ["U1", "U2"]
                ))
        }
        let raw = builder.finish()
        #expect(raw.turns.count == 1)
        let turn = try #require(raw.turns.first)
        #expect(turn.participantID == "U1")
        #expect(abs(turn.start - 0) <= 0.001, "expected \(0) ± \(0.001), got \(turn.start)")
        // The last reading that saw the floor, not the end of the call.
        #expect(abs(turn.end - 2) <= 0.001, "expected \(2) ± \(0.001), got \(turn.end)")
    }

    @Test("the floor moving to someone else closes the turn")
    func theFloorMovingToSomeoneElseClosesTheTurn() async throws {
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1"), participant("U2")]
        for tick in stride(from: 0.0, to: 2.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        for tick in stride(from: 2.0, through: 3.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U2"))
        }
        let raw = builder.finish()
        #expect(raw.turns.count == 2)
        #expect(raw.turns.first?.participantID == "U1")
        #expect(raw.turns.last?.participantID == "U2")
        // The handover is a single instant, so no second of the call
        // belongs to two people.
        let firstEnd = try #require(raw.turns.first).end
        let lastStart = try #require(raw.turns.last).start
        #expect(
            abs(firstEnd - lastStart) <= 0.001,
            "expected \(lastStart) ± \(0.001), got \(firstEnd)"
        )
    }

    @Test("nobody speaking closes the turn and leaves a gap")
    func nobodySpeakingClosesTheTurnAndLeavesAGap() async throws {
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1")]
        for tick in stride(from: 0.0, to: 1.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        for tick in stride(from: 1.0, to: 3.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: nil))
        }
        for tick in stride(from: 3.0, through: 4.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        let raw = builder.finish()
        #expect(raw.turns.count == 2)
        let firstEnd = try #require(raw.turns.first).end
        #expect(abs(firstEnd - 1) <= 0.001, "expected \(1) ± \(0.001), got \(firstEnd)")
        let lastStart = try #require(raw.turns.last).start
        #expect(abs(lastStart - 3) <= 0.001, "expected \(3) ± \(0.001), got \(lastStart)")
    }

    @Test("the roster is the union across the call, not the last read")
    func theRosterIsTheUnionAcrossTheCallNotTheLastRead() async throws {
        var builder = SensorTimelineBuilder(source: "slack")
        builder.record(
            SensorObservation(
                at: 0, participants: [participant("U1", "Ada")], speakingID: nil
            ))
        builder.record(
            SensorObservation(
                at: 1, participants: [participant("U1", "Ada"), participant("U2", "Grace")],
                speakingID: nil
            ))
        // Grace leaves before the end. She was still in the meeting.
        builder.record(
            SensorObservation(
                at: 2, participants: [participant("U1", "Ada")], speakingID: nil
            ))
        let raw = builder.finish()
        #expect(raw.participants.count == 2)
        #expect(raw.participants.contains { $0.id == "U2" })
    }

    @Test("a name that arrives late replaces a placeholder")
    func aNameThatArrivesLateReplacesAPlaceholder() async throws {
        var builder = SensorTimelineBuilder(source: "meet")
        builder.record(
            SensorObservation(
                at: 0, participants: [participant("d406", nil)], speakingID: nil
            ))
        builder.record(
            SensorObservation(
                at: 1, participants: [participant("d406", "Nadia")], speakingID: nil
            ))
        let raw = builder.finish()
        #expect(raw.participants.first?.displayName == "Nadia")
    }

    @Test("a speaker nobody listed cannot hold the floor")
    func aSpeakerNobodyListedCannotHoldTheFloor() async throws {
        // A page reporting an identifier it did not put in its own
        // roster would create a participant nothing can name, which
        // still counts towards the speaker count and still re-clusters
        // the audio.
        var builder = SensorTimelineBuilder(source: "meet")
        let roster = [participant("d406", "Ada")]
        builder.record(
            SensorObservation(
                at: 0, participants: roster, speakingID: "d999"
            ))
        builder.record(
            SensorObservation(
                at: 5, participants: roster, speakingID: "d999"
            ))
        let raw = builder.finish()
        #expect(raw.turns.count == 0)
        #expect(raw.participants.count == 1)
    }

    @Test("a reading that arrives late does not swallow the open turn")
    func aReadingThatArrivesLateDoesNotSwallowTheOpenTurn() async throws {
        // Detection delivers snapshots as independent tasks, so ordering
        // is not guaranteed. Closing a turn at a moment before it began
        // dropped it outright.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        for tick in stride(from: 0.0, through: 3.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        // Out of order: an older reading arriving after a newer one.
        builder.record(SensorObservation(at: 1.5, participants: roster, speakingID: nil))
        let raw = builder.finish()
        #expect(raw.turns.count == 1)
        let firstEnd = try #require(raw.turns.first).end
        #expect(abs(firstEnd - 3) <= 0.001, "expected \(3) ± \(0.001), got \(firstEnd)")
    }

    @Test("a floor nobody confirmed does not run to the end of the call")
    func aFloorNobodyConfirmedDoesNotRunToTheEndOfTheCall() async throws {
        // The failure this prevents: the sensor goes quiet mid-call with
        // somebody holding the floor, the turn never closes, and that
        // one name lands on every cluster after it at full coverage with
        // no runner-up to trip the margin rule.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        for tick in stride(from: 0.0, through: 10.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        // Slack goes blind. Nothing arrives for the rest of the hour.
        let raw = builder.finish()
        let turn = try #require(raw.turns.first)
        #expect(abs(turn.end - 10) <= 0.001, "expected \(10) ± \(0.001), got \(turn.end)")
    }

    @Test("a gap in the readings ends the turn at the last one that saw it")
    func aGapInTheReadingsEndsTheTurnAtTheLastOneThatSawIt() async throws {
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada"), participant("U2", "Grace")]
        for tick in stride(from: 0.0, through: 5.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        // Sixty seconds unwatched, then Grace has the floor.
        for tick in stride(from: 65.0, through: 70.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U2"))
        }
        let raw = builder.finish()
        #expect(raw.turns.count == 2)
        let firstEnd = try #require(raw.turns.first).end
        #expect(abs(firstEnd - 5) <= 0.001, "expected \(5) ± \(0.001), got \(firstEnd)")
        let lastStart = try #require(raw.turns.last).start
        #expect(abs(lastStart - 65) <= 0.001, "expected \(65) ± \(0.001), got \(lastStart)")
    }

    @Test("a slow reader still produces turns")
    func aSlowReaderStillProducesTurns() async throws {
        // The rule that broke this was a fixed three second gap. The
        // accessibility walk crosses a process boundary and slows when
        // Slack is busy, and at a four second cadence every reading
        // tripped it: each turn closed at its own start and the
        // recording ended with a full roster, no turns, and nothing to
        // distinguish that from nobody having spoken.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        for tick in stride(from: 0.0, through: 40.0, by: 4.0) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        let raw = builder.finish()
        #expect(raw.turns.count == 1)
        let firstEnd = try #require(raw.turns.first).end
        #expect(abs(firstEnd - 40) <= 0.001, "expected \(40) ± \(0.001), got \(firstEnd)")
    }

    @Test("a blackout on the second reading is still a blackout")
    func aBlackoutOnTheSecondReadingIsStillABlackout() async throws {
        // The threshold used to be derived from the very interval being
        // judged, which made the first one unjudgeable: a five minute
        // silence set a thirty minute threshold and passed, so one turn
        // covered the whole silence and named every cluster in it.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        builder.record(SensorObservation(at: 0, participants: roster, speakingID: "U1"))
        for tick in stride(from: 300.0, through: 305.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        let raw = builder.finish()
        // The first reading alone never established a span, so what
        // survives is the second stretch, not one turn across the gap.
        #expect(raw.turns.count == 1)
        let firstStart = try #require(raw.turns.first).start
        #expect(abs(firstStart - 300) <= 0.001, "expected \(300) ± \(0.001), got \(firstStart)")
    }

    @Test("a reader that slows mid-call keeps producing turns")
    func aReaderThatSlowsMidCallKeepsProducingTurns() async throws {
        // The estimate used to learn only from intervals that fit, so a
        // reader which abruptly slowed never caught up: it froze at the
        // old rate, every later reading tripped the rule, and every turn
        // was closed at its own start and discarded for the rest of the
        // call. A huddle growing from two people to ten steps the walk
        // cost up in exactly one jump.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        for tick in stride(from: 0.0, through: 10.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        for tick in stride(from: 15.0, through: 60.0, by: 5.0) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        let raw = builder.finish()
        let covered = raw.turns.reduce(0) { $0 + $1.duration }
        // The transition itself is a real gap and costs one boundary.
        // Everything after it has to be turns again.
        #expect(covered >= 50, "only \(covered)s of 60 survived the slowdown")
        let lastEnd = try #require(raw.turns.last).end
        #expect(abs(lastEnd - 60) <= 0.001, "expected \(60) ± \(0.001), got \(lastEnd)")
    }

    @Test("a degraded reader still recognises a real blackout")
    func aDegradedReaderStillRecognisesARealBlackout() async throws {
        // The ceiling. Without it a reader that slowed far enough would
        // set a threshold long enough to swallow any silence.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        for tick in stride(from: 0.0, through: 200.0, by: 10.0) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        builder.record(SensorObservation(at: 900, participants: roster, speakingID: "U1"))
        builder.record(SensorObservation(at: 910, participants: roster, speakingID: "U1"))
        let raw = builder.finish()
        #expect(raw.turns.count >= 2, "the blackout did not end a turn")
        let firstEnd = try #require(raw.turns.first).end
        #expect(abs(firstEnd - 200) <= 0.001, "expected \(200) ± \(0.001), got \(firstEnd)")
    }

    @Test("a blackout ends the turn however fast the reader was")
    func aBlackoutEndsTheTurnHoweverFastTheReaderWas() async throws {
        // The same rule the other way round. At a fast cadence a long
        // silence is unmistakable, and the turn has to end at the last
        // reading that saw the floor.
        var builder = SensorTimelineBuilder(source: "slack")
        let roster = [participant("U1", "Ada")]
        for tick in stride(from: 0.0, through: 5.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        // Five minutes later the reader comes back and Ada is talking
        // again. That is a second turn, not a continuation of the first.
        for tick in stride(from: 300.0, through: 305.0, by: 0.5) {
            builder.record(SensorObservation(at: tick, participants: roster, speakingID: "U1"))
        }
        let raw = builder.finish()
        #expect(raw.turns.count == 2)
        let firstEnd = try #require(raw.turns.first).end
        #expect(abs(firstEnd - 5) <= 0.001, "expected \(5) ± \(0.001), got \(firstEnd)")
        let lastStart = try #require(raw.turns.last).start
        #expect(abs(lastStart - 300) <= 0.001, "expected \(300) ± \(0.001), got \(lastStart)")
    }

    @Test("a record written before a field existed still reads")
    func aRecordWrittenBeforeAFieldExistedStillReads() async throws {
        // The artifact is read through `try?`, so a decoder that threw on
        // a missing key would silently turn naming off for every meeting
        // recorded before the field was added.
        let json = """
            {"version":1,"source":"slack-huddle-ax",
             "participants":[{"id":"U1","displayName":"Ada","isSelf":false}],
             "turns":[{"start":0,"end":10,"participantID":"U1"}],
             "unmutedIDs":["U1"]}
            """
        let decoded = try JSONDecoder().decode(
            RawSensors.self, from: Data(json.utf8)
        )
        #expect(decoded.participants.count == 1)
        #expect(decoded.turns.count == 1)
        // Absent means unknown, which reads as a guess rather than a fact.
        #expect(!decoded.selfIsAuthoritative)
    }

    @Test("a read with no roster does not erase the one we have")
    func aReadWithNoRosterDoesNotEraseTheOneWeHave() async throws {
        // Slack's accessibility subtree comes back empty intermittently
        // during a confirmed live huddle, so an empty read means no
        // information rather than an empty room.
        var builder = SensorTimelineBuilder(source: "slack")
        builder.record(
            SensorObservation(
                at: 0, participants: [participant("U1", "Ada")], speakingID: "U1"
            ))
        builder.record(SensorObservation(at: 1, participants: [], speakingID: nil))
        builder.record(
            SensorObservation(
                at: 2, participants: [participant("U1", "Ada")], speakingID: "U1"
            ))
        let raw = builder.finish()
        #expect(raw.participants.count == 1)
    }
}
@Suite("SensorShift")
struct SensorShiftTests {
    @Test("the pre-roll offset moves every turn by the same amount")
    func thePreRollOffsetMovesEveryTurnByTheSameAmount() async throws {
        // Capture is armed before the meeting is committed and keeps
        // what it already had, so the recording is older than the
        // sensor's own count of the call.
        let raw = RawSensors(
            source: "slack",
            participants: [participant("U1", "Ada")],
            turns: [SensorTurn(start: 10, end: 20, participantID: "U1")]
        )
        let moved = raw.shifted(by: 4.5)
        let firstStart = try #require(moved.turns.first).start
        #expect(abs(firstStart - 14.5) <= 0.001, "expected \(14.5) ± \(0.001), got \(firstStart)")
        let firstEnd = try #require(moved.turns.first).end
        #expect(abs(firstEnd - 24.5) <= 0.001, "expected \(24.5) ± \(0.001), got \(firstEnd)")
        #expect(moved.participants == raw.participants)
    }

    @Test("readings land on the audio timeline, not on the commit")
    func readingsLandOnTheAudioTimelineNotOnTheCommit() async throws {
        // Capture is armed before a meeting is committed and keeps the
        // pre-roll it already buffered, so the recording starts earlier
        // than the sensor began counting. Anchoring on the commit put
        // every turn that far early, and a uniform shift keeps overlap
        // high, so no coverage guard would have caught it.
        let preRoll = 15.0
        let origin = 1_000.0  // host time of the first frame
        let commit = origin + preRoll  // host time when the meeting committed

        var recorder = SensorRecorder(anchorMonotonic: commit)
        let roster = [participant("U1", "Ada")]
        // Ada talks from 20 s to 30 s after the commit, read twice a
        // second the way detection actually reads.
        for tick in stride(from: 20.0, through: 30.0, by: 0.5) {
            recorder.record(
                SensorReading(
                    source: "slack-huddle-ax", provider: .slack, at: commit + tick,
                    participants: roster, speakingID: "U1"
                ))
        }
        let finished = recorder.finish(timelineOriginHostTime: origin)
        let raw = try #require(finished)
        let turn = try #require(raw.turns.first)
        // On the audio timeline that is 35 s to 45 s, because the audio
        // began 15 s before the commit did.
        #expect(abs(turn.start - 35) <= 0.001, "expected \(35) ± \(0.001), got \(turn.start)")
        #expect(abs(turn.end - 45) <= 0.001, "expected \(45) ± \(0.001), got \(turn.end)")
    }

    @Test("no origin means no record rather than one at an unknown offset")
    func noOriginMeansNoRecordRatherThanOneAtAnUnknownOffset() async throws {
        // A timeline nobody can place still overlaps clusters, so it
        // would name people confidently and wrongly.
        var recorder = SensorRecorder(anchorMonotonic: 100)
        recorder.record(
            SensorReading(
                source: "slack-huddle-ax", provider: .slack, at: 101,
                participants: [participant("U1", "Ada")], speakingID: "U1"
            ))
        #expect(recorder.finish(timelineOriginHostTime: nil) == nil)
    }

    @Test("a restart in a quiet stretch keeps the turns after it")
    func aRestartInAQuietStretchKeepsTheTurnsAfterIt() async throws {
        // Teams and Slack on the web play exact silence while nobody talks,
        // and capture rebuilds the tap in it, often several times a minute.
        // The writer pads the few milliseconds each rebuild costs, so the
        // turns after it are still in place and have to be kept.
        let timeline = recordedAudio(remoteStarts: [1_000, 1_030], restarts: [1_035, 1_045])
        var recorder = SensorRecorder(anchorMonotonic: 1_000)
        recordSpeaking(&recorder, "A", from: 1_010, through: 1_020)
        recordSpeaking(&recorder, "B", from: 1_040, through: 1_058)

        let finished = recorder.finish(on: timeline)
        let raw = try #require(finished)
        #expect(raw.turns.map(\.participantID) == ["A", "B"])
        let last = try #require(raw.turns.last)
        #expect(abs(last.start - 40) <= 0.001 && abs(last.end - 58) <= 0.001, "got \(last.start)-\(last.end)")
    }

    @Test("a hole longer than the writer pads keeps the turns before its segment")
    func aHoleLongerThanTheWriterPadsKeepsTheTurnsBeforeItsSegment() async throws {
        // A fill at its cap may have covered only part of the hole, and the
        // manifest does not say where in the segment it began, so the
        // segment's first frame is the last moment known to be in place.
        // The microphone usually starts before the call audio, and detection
        // starts counting after the pre-roll, so the cut is measured from
        // the meeting's first frame (990): the segment at 1030 is 40 s in.
        let timeline = recordedAudio(remoteStarts: [1_000, 1_030], micStart: 990, cappedFills: [1_050])
        var recorder = SensorRecorder(anchorMonotonic: 1_005)
        recordSpeaking(&recorder, "A", from: 1_020, through: 1_040)
        recordSpeaking(&recorder, "B", from: 1_045, through: 1_055)

        let finished = recorder.finish(on: timeline)
        let raw = try #require(finished)
        #expect(raw.turns.map(\.participantID) == ["A"])
        let turn = try #require(raw.turns.first)
        #expect(abs(turn.start - 30) <= 0.001, "got \(turn.start)")
        #expect(abs(turn.end - 40) <= 0.001, "cut at the segment's first frame, got \(turn.end)")
        #expect(raw.participants.map(\.id) == ["A", "B"], "the roster does not depend on timing")
    }

    @Test("a gap between segments keeps only the turns before the segment it is in")
    func aGapBetweenSegmentsKeepsOnlyTheTurnsBeforeTheSegmentItIsIn() async throws {
        // The second segment's thirty seconds of audio took fifty seconds
        // to record. The writer rotates on frames and pads a hole only up
        // to a cap, so the missing stretch can be anywhere inside that
        // segment, and anything placed after its first frame may sit early.
        let timeline = recordedAudio(remoteStarts: [1_000, 1_030, 1_080])
        var recorder = SensorRecorder(anchorMonotonic: 1_000)
        recordSpeaking(&recorder, "A", from: 1_010, through: 1_020)
        recordSpeaking(&recorder, "B", from: 1_040, through: 1_050)

        let finished = recorder.finish(on: timeline)
        let raw = try #require(finished)
        #expect(raw.turns.map(\.participantID) == ["A"])
        #expect(raw.participants.map(\.id) == ["A", "B"], "the roster does not depend on timing")
    }

    /// Meet readings saying `speaker` holds the floor, twice a second.
    private func recordSpeaking(
        _ recorder: inout SensorRecorder, _ speaker: String, from start: Double, through end: Double
    ) {
        for tick in stride(from: start, through: end, by: 0.5) {
            recorder.record(
                SensorReading(
                    source: "google_meet-dom", provider: .googleMeet, at: tick,
                    participants: [participant("A"), participant("B")], speakingID: speaker
                ))
        }
    }

    /// Thirty-second call-audio segments starting at the given host times, an
    /// optional microphone segment, remote capture restarts whose hole the
    /// writer filled, and silence fills that reached the writer's cap.
    private func recordedAudio(
        remoteStarts: [Double], micStart: Double? = nil, restarts: [Double] = [], cappedFills: [Double] = []
    ) -> RecordingTimeline {
        let rate = 48_000.0
        let frames = Int64(rate * 30)
        var lines: [ManifestLine] = [
            ManifestLine(
                hostTime: 0, wallClock: Date(timeIntervalSince1970: 0),
                event: .sessionStart(
                    .init(
                        meetingID: "meeting", source: .googleMeet, segmentSeconds: 30,
                        appVersion: "1.0.0", processID: 1
                    ))
            )
        ]
        var segments = remoteStarts.enumerated().map { (track: CaptureTrack.remote, index: $0 + 1, host: $1) }
        if let micStart { segments.append((track: .mic, index: 1, host: micStart)) }
        for segment in segments {
            lines.append(
                ManifestLine(
                    hostTime: segment.host, wallClock: Date(timeIntervalSince1970: segment.host),
                    event: .segmentOpen(
                        .init(
                            track: segment.track, index: segment.index,
                            file: String(format: "%@.%04d.caf", segment.track.segmentPrefix, segment.index),
                            firstFrameHostTime: nil, startFrame: 0,
                            sampleRate: rate, channelCount: 1, reason: "rotate"
                        ))
                ))
            lines.append(
                ManifestLine(
                    hostTime: segment.host + 30, wallClock: Date(timeIntervalSince1970: segment.host + 30),
                    event: .segmentClose(
                        .init(
                            track: segment.track, index: segment.index, frameCount: frames,
                            byteCount: frames * 4, seconds: 30,
                            firstFrameHostTime: segment.host, reason: "rotate"
                        ))
                ))
        }
        for restart in restarts {
            lines.append(
                ManifestLine(
                    hostTime: restart, wallClock: Date(timeIntervalSince1970: restart),
                    event: .captureRestart(
                        .init(track: .remote, reason: "silent_while_producing", restartCount: 1))
                ))
            lines.append(
                ManifestLine(
                    hostTime: restart + 0.01, wallClock: Date(timeIntervalSince1970: restart + 0.01),
                    event: .sourceHealth(.init(track: .remote, state: .recovering, detail: "gap filled 75 ms"))
                ))
        }
        for fill in cappedFills {
            lines.append(
                ManifestLine(
                    hostTime: fill, wallClock: Date(timeIntervalSince1970: fill),
                    event: .sourceHealth(.init(track: .remote, state: .recovering, detail: "gap filled 5000 ms"))
                ))
        }
        lines.sort { $0.hostTime < $1.hostTime }
        return ManifestReader.timeline(
            from: ManifestReadResult(lines: lines, hasTruncatedTail: false, unrecognisedLines: 0)
        )
    }

    @Test("no offset leaves the record untouched")
    func noOffsetLeavesTheRecordUntouched() async throws {
        let raw = RawSensors(
            source: "slack", participants: [participant("U1")],
            turns: [SensorTurn(start: 1, end: 2, participantID: "U1")]
        )
        #expect(raw.shifted(by: 0) == raw)
    }
}
@Suite("SensorAttribution")
struct SensorAttributionTests {
    @Test("a cluster takes the name of whoever held the floor through it")
    func aClusterTakesTheNameOfWhoeverHeldTheFloorThroughIt() async throws {
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 10), ("U2", 10, 20)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 1, 9), interval("b", 11, 19)], sensors: raw
        )
        #expect(result.matches.count == 2)
        let byCluster = Dictionary(
            uniqueKeysWithValues: result.matches.map { ($0.clusterID, $0) }
        )
        #expect(byCluster["a"]?.displayName == "Ada")
        #expect(byCluster["b"]?.displayName == "Grace")
    }

    @Test("two clusters for one voice both take that name")
    func twoClustersForOneVoiceBothTakeThatName() async throws {
        // Over-splitting is the diarizer's common failure. The sensor
        // says both halves are the same person, which is the point.
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 20)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 1, 9), interval("b", 11, 19)], sensors: raw
        )
        #expect(result.matches.count == 2)
        #expect(result.matches.allSatisfy { $0.participantID == "U1" })
    }

    @Test("a cluster no turn covers stays unnamed")
    func aClusterNoTurnCoversStaysUnnamed() async throws {
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 5)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 1, 4), interval("b", 40, 50)], sensors: raw
        )
        #expect(result.matches.count == 1)
        #expect(result.matches.first?.clusterID == "a")
    }

    @Test("a tie between two people names neither")
    func aTieBetweenTwoPeopleNamesNeither() async throws {
        // Naming on a coin flip is worse than leaving it blank, because
        // a wrong name looks decided and a blank one asks to be filled.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 5), ("U2", 5, 10)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 0, 10)], sensors: raw
        )
        #expect(result.matches.count == 0)
    }

    @Test("a timeline that lines up with nothing names nothing")
    func aTimelineThatLinesUpWithNothingNamesNothing() async throws {
        // The clocks disagreeing is the failure that would mislabel a
        // whole call, so it has to read as no information.
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 600, 900)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 0, 30), interval("b", 30, 60)], sensors: raw
        )
        #expect(result.matches.count == 0)
        #expect(result.coverage < 0.1)
    }

    @Test("word intervals carry the person, not a cluster")
    func wordIntervalsCarryThePersonNotACluster() async throws {
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 10), ("U2", 10, 20)]
        )
        let intervals = SensorAttribution.wordIntervals(sensors: raw)
        #expect(intervals.count == 2)
        #expect(intervals.first?.clusterID == SpeakerLabel.sensor(participantID: "U1"))
        #expect(intervals.last?.clusterID == SpeakerLabel.sensor(participantID: "U2"))
    }

    @Test("the local user's turns produce no word intervals")
    func theLocalUserSTurnsProduceNoWordIntervals() async throws {
        // The remote track is a mixdown of everyone else, so a self
        // turn cannot explain a word heard there. The span falls to the
        // diarizer, which hears the audio.
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true), participant("U2", "Ada"),
            ],
            turns: [("me", 0, 10), ("U2", 10, 20)]
        )
        let intervals = SensorAttribution.wordIntervals(sensors: raw)
        #expect(intervals.count == 1)
        #expect(intervals.first?.clusterID == SpeakerLabel.sensor(participantID: "U2"))
    }

    @Test("enrollment takes only solo speech inside a turn")
    func enrollmentTakesOnlySoloSpeechInsideATurn() async throws {
        // The intersection is audio the client attributed to one person
        // and the diarizer heard as a single voice: no release tail, no
        // silence, no overlap bleeding somebody else into the profile.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 30), ("U2", 30, 60)]
        )
        let enrolled = SensorAttribution.enrollmentIntervals(
            sensors: raw,
            diarized: [
                // Ada's speech, with Grace overlapping the last stretch.
                interval("a", 2, 28), interval("b", 20, 28),
                interval("b", 32, 58),
            ]
        )
        let ada = enrolled.filter {
            $0.clusterID == SpeakerLabel.sensor(participantID: "U1")
        }
        // The overlapped 20-28 stretch is cut: only 2-20 remains.
        #expect(ada.count == 1)
        #expect(
            abs((ada.first?.start ?? -1) - 2) <= 0.001,
            "expected \(2) ± \(0.001), got \(ada.first?.start ?? -1)"
        )
        #expect(
            abs((ada.first?.end ?? -1) - 20) <= 0.001,
            "expected \(20) ± \(0.001), got \(ada.first?.end ?? -1)"
        )
    }

    @Test("the release tail cannot put the next voice in a profile")
    func theReleaseTailCannotPutTheNextVoiceInAProfile() async throws {
        // Ada's turn trails 1.5 s past her voice, and Grace's first
        // words sit inside that tail as their own solo cluster. Only
        // the cluster Ada's turns dominate is embeddable as Ada, so
        // the tail slice of Grace's cluster contributes nothing.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 31.5), ("U2", 31.5, 60)]
        )
        let enrolled = SensorAttribution.enrollmentIntervals(
            sensors: raw,
            diarized: [
                interval("a", 2, 30),
                interval("b", 30.5, 59),
            ]
        )
        let ada = enrolled.filter {
            $0.clusterID == SpeakerLabel.sensor(participantID: "U1")
        }
        #expect(
            ada.allSatisfy { $0.end <= 30 },
            "a slice of Grace's cluster reached Ada's profile: \(ada)"
        )
    }

    @Test("a voice split across two clusters enrolls from both")
    func aVoiceSplitAcrossTwoClustersEnrollsFromBoth() async throws {
        // The clusterer is tuned to split a speaker rather than merge
        // two people, so one voice in two clusters is expected. Keeping
        // one of them threw away most of that person's audio.
        let raw = sensors(
            participants: [participant("U1", "Ada")],
            turns: [("U1", 0, 30), ("U1", 40, 70)]
        )
        let enrolled = SensorAttribution.enrollmentIntervals(
            sensors: raw,
            diarized: [interval("a", 1, 29), interval("b", 41, 69)]
        )
        let total = enrolled.reduce(0) { $0 + $1.duration }
        #expect(total > 50, "only one cluster was kept: \(total)s")
    }

    @Test("a turn shorter than the concession claims nothing")
    func aTurnShorterThanTheConcessionClaimsNothing() async throws {
        // The inverse of what shipped. Keeping half of a short turn was
        // meant to protect the head of a quick exchange, but the
        // indicator releases later than the concession allowed for, so
        // the half that survived was the previous speaker still talking.
        // A one-second turn at 27.29 s kept 0.5 s and put "I'm glad we"
        // on the wrong person mid-sentence.
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 1.2)]
        )
        #expect(SensorAttribution.wordIntervals(sensors: raw) == [])
    }

    @Test("a turn keeps what the indicator's release does not reach")
    func aTurnKeepsWhatTheIndicatorSReleaseDoesNotReach() async throws {
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 10)]
        )
        let intervals = SensorAttribution.wordIntervals(sensors: raw)
        #expect(intervals.count == 1)
        #expect(
            abs((intervals.first?.end ?? 0) - 8) <= 0.001,
            "expected \(8) ± \(0.001), got \(intervals.first?.end ?? 0)"
        )
    }

    @Test("an indicator that never moved claims no words")
    func anIndicatorThatNeverMovedClaimsNoWords() async throws {
        // A Meet recording produced two turns for twenty-two minutes,
        // one of them 863 seconds, and every remote word went to it.
        // The client had stopped moving its indicator; the diarizer had
        // separated three voices cleanly underneath. The longest turn
        // anybody genuinely held across every recording on disk is 128
        // seconds.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 400), ("U2", 400, 600)]
        )
        let intervals = SensorAttribution.wordIntervals(sensors: raw)
        #expect(intervals.count == 1)
        #expect(intervals.first?.clusterID == SpeakerLabel.sensor(participantID: "U2"))
    }

    @Test("an indicator that never moved names no cluster")
    func anIndicatorThatNeverMovedNamesNoCluster() async throws {
        // Dropping the turn from word attribution alone made the
        // recording worse, not better. The words moved onto cluster
        // keys, and those clusters were still named from the very turn
        // that had just been refused, so a transcript that read one
        // wrong name went on reading it. On the recording this is
        // named after, the name in question is the local user's own,
        // on a track that by construction cannot hold them.
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 400)]
        )
        let result = SensorAttribution.attribute(
            intervals: [
                interval("a", 0, 130), interval("b", 140, 260),
                interval("c", 270, 390),
            ],
            sensors: raw
        )
        #expect(result.matches.count == 0)
    }

    @Test("a turn under the ceiling still names its cluster")
    func aTurnUnderTheCeilingStillNamesItsCluster() async throws {
        // The other half of the rule, so the ceiling cannot pass by
        // breaking naming outright.
        let raw = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 120)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 0, 120)], sensors: raw
        )
        #expect(result.matches.first?.displayName == "Ada")
    }

    @Test("a participant whose every turn is refused gets no entry")
    func aParticipantWhoseEveryTurnIsRefusedGetsNoEntry() async throws {
        // speakerEntries keyed on holding any turn at all, so a
        // participant the ceiling or the concession leaves with no
        // interval still got a named key that no utterance uses. It
        // reaches the folder's people list and the enrichment prompt,
        // and the confirm-a-voice control offers a name with no audio
        // behind it.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 400), ("U2", 400, 401), ("U2", 500, 560)]
        )
        let keys = Set(SensorAttribution.speakerEntries(sensors: raw).map(\.key))
        #expect(!(keys.contains(SpeakerLabel.sensor(participantID: "U1"))))
        #expect(keys.contains(SpeakerLabel.sensor(participantID: "U2")))
    }

    @Test("an indicator that never moved enrols no voice")
    func anIndicatorThatNeverMovedEnrolsNoVoice() async throws {
        // The half that lasts. A wrong word label lives in one
        // transcript; a centroid built from three people's speech is
        // permanent and reaches every later meeting through the profile
        // that recognises them. On the recording above this embedded
        // 573 seconds of the call audio under one person's name, and that
        // key already carried somebody's hand-typed confirmation.
        let overLong = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 400)]
        )
        #expect(
            SensorAttribution.enrollmentIntervals(
                sensors: overLong, diarized: [interval("a", 0, 400)]
            ) == []
        )
        // A turn under the ceiling still enrols, so this cannot be
        // passing because enrolment is broken.
        let ordinary = sensors(
            participants: [participant("U1", "Ada")], turns: [("U1", 0, 200)]
        )
        #expect(
            !(SensorAttribution.enrollmentIntervals(
                sensors: ordinary, diarized: [interval("a", 0, 200)]
            ).isEmpty)
        )
    }

    @Test("a participant whose turns dominate no cluster enrolls nothing")
    func aParticipantWhoseTurnsDominateNoClusterEnrollsNothing() async throws {
        // Two people splitting one cluster evenly means the diarizer
        // merged them, and embedding either half would put a two-voice
        // centroid in somebody's profile.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 30), ("U2", 30, 60)]
        )
        let enrolled = SensorAttribution.enrollmentIntervals(
            sensors: raw, diarized: [interval("a", 0, 60)]
        )
        #expect(enrolled == [])
    }

    @Test("a fragment is not enough to enrol a voice")
    func aFragmentIsNotEnoughToEnrolAVoice() async throws {
        // A profile seeded from a cough misidentifies its owner in the
        // next meeting, and nothing retracts an automatic vector.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Nods")],
            turns: [("U1", 0, 30), ("U2", 30, 32)]
        )
        let enrolled = SensorAttribution.enrollmentIntervals(
            sensors: raw,
            diarized: [interval("a", 1, 29), interval("b", 30.2, 31.8)]
        )
        #expect(enrolled.contains { $0.clusterID == SpeakerLabel.sensor(participantID: "U1") })
        #expect(!(enrolled.contains { $0.clusterID == SpeakerLabel.sensor(participantID: "U2") }))
    }

    @Test("the local user's voice is never enrolled from the call audio")
    func theLocalUserSVoiceIsNeverEnrolledFromTheRemoteTrack() async throws {
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true), participant("U2", "Ada"),
            ],
            turns: [("me", 0, 30), ("U2", 30, 60)]
        )
        let enrolled = SensorAttribution.enrollmentIntervals(
            sensors: raw,
            diarized: [interval("a", 1, 29), interval("b", 31, 59)]
        )
        #expect(!(enrolled.contains { $0.clusterID == SpeakerLabel.sensor(participantID: "me") }))
    }

    @Test("speaker entries cover who held the floor and got a name")
    func speakerEntriesCoverWhoHeldTheFloorAndGotAName() async throws {
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true),
                participant("U2", "Ada"),
                participant("U3", nil),
                participant("U4", "Silent"),
            ],
            turns: [("me", 0, 10), ("U2", 10, 20), ("U3", 20, 30)]
        )
        let entries = SensorAttribution.speakerEntries(sensors: raw)
        // Ada held the floor and has a name. The local user is excluded,
        // U3 has no name to write, and U4 never held the floor.
        #expect(entries.count == 1)
        #expect(entries.first?.key == SpeakerLabel.sensor(participantID: "U2"))
        #expect(entries.first?.assignment.displayName == "Ada")
        #expect(entries.first?.assignment.origin == .sensor)
    }

    @Test("a participant the client never named claims no words")
    func aParticipantTheClientNeverNamedClaimsNoWords() async throws {
        // `speakerEntries` already refuses to make a speaker out of a
        // participant with no name, so words keyed to one render as
        // `Participant` while the diarizer's own cluster for the same
        // audio, which a voice profile can name, is thrown away. One
        // rule for both: a turn claims words only where it can say
        // whose they are.
        //
        // Measured after the icon-ligature refusal landed. Four Meet
        // participants lost their scraped names, the diarizer had all
        // four voices under profiles, and the transcript came out as
        // named lines cut apart by nameless `Participant` fragments.
        let raw = sensors(
            participants: [
                participant("U1", "Ada"),
                participant("U2", nil),
                participant("U3", "keep_outline"),
            ],
            turns: [("U1", 0, 30), ("U2", 30, 60), ("U3", 60, 90)]
        )
        let claimed = Set(
            SensorAttribution.wordIntervals(sensors: raw).map(\.clusterID)
        )
        #expect(claimed == [SpeakerLabel.sensor(participantID: "U1")])
    }

    @Test("an icon ligature from the page is not a person's name")
    func anIconLigatureFromThePageIsNotAPersonSName() async throws {
        // Measured on a real Meet recording on 3 September 2026. The
        // extension read the pin control's icon ligature off the tile
        // and sent it as the display name, so four different people
        // arrived as `keep_outline` and a fifth as `frame_person`.
        // A speaker chip is keyed by name, so those four voices
        // collapsed into one chip carrying an icon's name.
        //
        // The extension no longer sends these. This is the second
        // layer: the recordings that already carry them are immutable
        // and get re-read on every rebuild, and the next icon rename
        // lands here before anyone has shipped a new extension.
        let raw = sensors(
            participants: [
                participant("d406", "keep_outline"),
                participant("d411", "frame_person"),
                participant("d407", "Fireflies.ai Notetaker Bryn"),
            ],
            turns: [("d406", 0, 30), ("d411", 30, 60), ("d407", 60, 90)]
        )
        let entries = SensorAttribution.speakerEntries(sensors: raw)
        #expect(entries.count == 1)
        #expect(entries.first?.assignment.displayName == "Fireflies.ai Notetaker Bryn")
    }

    @Test("a one-word icon name is refused too")
    func aOneWordIconNameIsRefusedToo() async throws {
        // Not every ligature has an underscore. `devices` is in the
        // extension's own list, so it is known to render inside these
        // tiles, and the snake_case test alone lets it through: a
        // recording made before the reader was fixed would keep a
        // speaker called `devices` on every rebuild.
        let raw = sensors(
            participants: [
                participant("U1", "devices"),
                participant("U2", "keep"),
                participant("U3", "Ada"),
            ],
            turns: [("U1", 0, 30), ("U2", 30, 60), ("U3", 60, 90)]
        )
        let entries = SensorAttribution.speakerEntries(sensors: raw)
        #expect(entries.count == 1)
        #expect(entries.first?.assignment.displayName == "Ada")
    }

    @Test("a name that merely contains an underscore still names its voice")
    func aNameThatMerelyContainsAnUnderscoreStillNamesItsVoice() async throws {
        // The test is the whole name, not a run inside it. Cutting on a
        // pattern anywhere in the string is what once took
        // `Bryn Callistermore_vert` back to `Bryn C`.
        let raw = sensors(
            participants: [
                participant("U1", "Ada Lovelace_"),
                participant("U2", "DJ Snake_Eyes"),
            ],
            turns: [("U1", 0, 30), ("U2", 30, 60)]
        )
        let names = Set(
            SensorAttribution.speakerEntries(sensors: raw)
                .map { $0.assignment.displayName }
        )
        #expect(names == ["Ada Lovelace_", "DJ Snake_Eyes"])
    }

    @Test("only Slack's identifier is durable enough for a handle")
    func onlySlackSIdentifierIsDurableEnoughForAHandle() async throws {
        // Slack's user id survives every meeting. Meet's device id is
        // per-conference, so a stored handle never matches again, and
        // Zoom's ids are already display names.
        #expect(SensorAttribution.handleProvider(source: "slack-huddle-ax") == "slack")
        #expect(SensorAttribution.handleProvider(source: "google_meet-dom") == nil)
        #expect(SensorAttribution.handleProvider(source: "zoom-dom") == nil)
    }

    @Test("the release trailing past the voice does not steal the next cluster")
    func theReleaseTrailingPastTheVoiceDoesNotStealTheNextCluster() async throws {
        // Slack holds the flag about 1.5 s after speech stops. Ada's
        // turn therefore runs into Grace's first word, and the overlap
        // has to be small enough that Grace still wins her own cluster.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 11.5), ("U2", 11.5, 25)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 0, 10), interval("b", 12, 24)], sensors: raw
        )
        let byCluster = Dictionary(
            uniqueKeysWithValues: result.matches.map { ($0.clusterID, $0) }
        )
        #expect(byCluster["a"]?.displayName == "Ada")
        #expect(byCluster["b"]?.displayName == "Grace")
    }
}
@Suite("SensorIdentityLink")
struct SensorIdentityLinkTests {
    @Test("a voice identity that agrees with the name is linked")
    func aVoiceIdentityThatAgreesWithTheNameIsLinked() async throws {
        var map = SpeakerMap()
        map.applySuggestion(
            SpeakerAssignment(displayName: "Ada", origin: .sensor),
            for: "remote-001_speaker_01"
        )
        let identity = IdentityID(101)
        map.linkIdentity(identity, to: "remote-001_speaker_01", named: "Ada")
        #expect(map.entries["remote-001_speaker_01"]?.identityID == identity)
        #expect(map.entries["remote-001_speaker_01"]?.displayName == "Ada")
    }

    @Test("a voice identity that disagrees is not linked")
    func aVoiceIdentityThatDisagreesIsNotLinked() async throws {
        // A link is not inert: refreshName rewrites the name of every
        // entry carrying an identity, whatever set it. Linking Grace's
        // voice to a cluster the roster called Ada would relabel Ada's
        // words the next time anyone touched Grace.
        var map = SpeakerMap()
        map.applySuggestion(
            SpeakerAssignment(displayName: "Ada", origin: .sensor),
            for: "remote-001_speaker_01"
        )
        map.linkIdentity(IdentityID(202), to: "remote-001_speaker_01", named: "Grace")
        #expect(map.entries["remote-001_speaker_01"]?.identityID == nil)
        #expect(map.entries["remote-001_speaker_01"]?.displayName == "Ada")
    }

    @Test("re-running a stage keeps the identity a later one attached")
    func reRunningAStageKeepsTheIdentityALaterOneAttached() async throws {
        // applySuggestion replaces on equal origin, and a sensor
        // assignment carries no identity. Re-applying over a cluster
        // that had already been linked dropped the link and left a name
        // with no person behind it.
        var map = SpeakerMap()
        let assignment = SpeakerAssignment(displayName: "Ada", origin: .sensor)
        map.applySuggestion(assignment, for: "remote-001_speaker_01")
        map.linkIdentity(IdentityID(101), to: "remote-001_speaker_01", named: "Ada")
        map.applySuggestion(assignment, for: "remote-001_speaker_01")
        #expect(map.entries["remote-001_speaker_01"]?.identityID == IdentityID(101))
    }

    @Test("an unnamed voice is always safe to link")
    func anUnnamedVoiceIsAlwaysSafeToLink() async throws {
        // It carries no name to impose, and the link is what lets a
        // recurring voice accumulate until somebody names it once.
        var map = SpeakerMap()
        map.applySuggestion(
            SpeakerAssignment(displayName: "Ada", origin: .sensor),
            for: "remote-001_speaker_01"
        )
        let identity = IdentityID(303)
        map.linkIdentity(identity, to: "remote-001_speaker_01", named: nil)
        #expect(map.entries["remote-001_speaker_01"]?.identityID == identity)
    }

    @Test("a tile control built around a name is not a name")
    func aTileControlBuiltAroundANameIsNotAName() async throws {
        // The extension cuts a name back to the first piece of control text it
        // recognises, and a label that wraps the name has nothing to cut at.
        // Measured on a Meet call of 10 September 2026, where a whole button
        // label arrived as a participant and was offered as a speaker's name.
        // The recording is immutable and read again on every rebuild, so the
        // refusal has to live here too.
        #expect(participant("d561", "Pin Bryn Callister to your main screen").personName == nil)
        #expect(participant("d561", "Unpin Bryn Callister from your main screen").personName == nil)
        // And a person whose name starts the same way keeps it.
        #expect(participant("d562", "Pinar Aksoy").personName == "Pinar Aksoy")
        #expect(participant("d563", "Pin Oak Holdings").personName == "Pin Oak Holdings")
        // And the other shape the add-on now cuts, on a recording made before
        // it did.
        #expect(participant("d564", "keepBryn CallisterPresentation").personName == nil)
        #expect(participant("d565", "Keeper Onyekwere").personName == "Keeper Onyekwere")
        #expect(participant("d566", "keeper onyekwere").personName == "keeper onyekwere")
    }

    @Test("the local user is the one the microphone heard")
    func theLocalUserIsTheOneTheMicrophoneHeard() async throws {
        // Meet marks its own tile with the English word "You", so a
        // client in any other language reports nobody as self. Matching
        // the configured name instead is what shipped, and it never
        // fired: Meet renders "Marlow Fenn" where the setting reads
        // "Marlow". Every Meet recording on disk has nobody marked.
        let raw = sensors(
            participants: [
                participant("d406", "Marlow Fenn"),
                participant("d409", "Grace"),
            ],
            turns: [("d406", 0, 60), ("d409", 60, 120)]
        )
        let scoped = raw.markingSelf(using: speech(seconds: 120, talking: [(0, 60)]))
        #expect(scoped.participants.filter(\.isSelf).count == 1)
        #expect(scoped.participants.first { $0.id == "d406" }?.isSelf == true)
        // Marked, not removed: the turns stay and simply stop being
        // nameable, which is what keeps the margin rule working.
        #expect(scoped.turns.count == 2)
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 0, 60), interval("b", 60, 120)], sensors: scoped
        )
        #expect(result.matches.count == 1)
        #expect(result.matches.first?.displayName == "Grace")
    }

    @Test("a tile reading the local user's name or alias is the local user")
    func aTileReadingTheLocalUserSNameOrAliasIsTheLocalUser() async throws {
        // A Meet call where the page marked nobody as the user, no microphone
        // evidence exists, and the tile rendering the user's full name held
        // the floor over a remote voice. The call audio is a mixdown of everyone
        // else, so that tile's turns cannot name a cluster.
        let raw = sensors(
            participants: [
                participant("d1", "Marlow Fenn"),
                participant("d2", "Zoë Marsh"),
            ],
            turns: [("d1", 0, 60), ("d2", 60, 120)]
        )
        let intervals = [interval("a", 0, 60), interval("b", 60, 120)]

        // The setting reads the short form and nothing stores the long one yet.
        let unmatched = raw.markingSelf(using: nil, localNames: ["Marlow"])
        #expect(unmatched.participants.allSatisfy { !$0.isSelf })

        // Once the long form is an alias, case and diacritics do not matter.
        let matched = raw.markingSelf(using: nil, localNames: ["Marlow", "marlow  fenn"])
        #expect(matched.participants.filter(\.isSelf).map(\.id) == ["d1"])
        let result = SensorAttribution.attribute(intervals: intervals, sensors: matched)
        #expect(result.matches.map(\.displayName) == ["Zoë Marsh"])
        #expect(
            SensorAttribution.wordIntervals(sensors: matched)
                .allSatisfy { $0.clusterID == SpeakerLabel.sensor(participantID: "d2") }
        )

        let diacritic = raw.markingSelf(using: nil, localNames: ["Zoe Marsh"])
        #expect(diacritic.participants.filter(\.isSelf).map(\.id) == ["d2"])
    }

    @Test("a tile the platform named as the user keeps its namesake out of it")
    func aTileThePlatformNamedAsTheUserKeepsItsNamesakeOutOfIt() async throws {
        var raw = sensors(
            participants: [
                participant("U1", "Marlow Fenn", isSelf: true),
                participant("U2", "Marlow Fenn"),
            ],
            turns: [("U2", 0, 60)]
        )
        raw.selfIsAuthoritative = true
        let marked = raw.markingSelf(using: nil, localNames: ["Marlow Fenn"])
        #expect(marked.participants.filter(\.isSelf).map(\.id) == ["U1"])
    }

    @Test("two tiles under one name are told apart")
    func twoTilesUnderOneNameAreToldApart() async throws {
        // A real recording: the local user appears on two Meet devices
        // rendering the identical display name, and only one of them is
        // them. Name matching marked both and threw away 264 seconds of
        // a real participant's speech. What the microphone heard
        // separates them.
        let raw = sensors(
            participants: [
                participant("d381", "Marlow Fenn"),
                participant("d382", "Marlow Fenn"),
            ],
            turns: [("d381", 0, 60), ("d382", 60, 120)]
        )
        let scoped = raw.markingSelf(using: speech(seconds: 120, talking: [(0, 60)]))
        #expect(scoped.participants.filter(\.isSelf).count == 1)
        #expect(scoped.participants.first { $0.id == "d381" }?.isSelf == true)
        #expect(!(scoped.participants.first { $0.id == "d382" }?.isSelf == true))
    }

    @Test("the call audio playing over a cleaned microphone is not the user")
    func callAudioPlayingOverACleanedMicrophoneIsNotTheUser() async throws {
        // Without headphones the call comes back through the speakers.
        // The cleaner subtracts it before anything here reads the
        // microphone, so what is left under a remote turn is not
        // speech, and the detector says so. Marking a remote
        // participant self deletes their turns outright, so this has
        // to fail closed.
        let raw = sensors(
            participants: [participant("d406", "Grace"), participant("d409", "Ada")],
            turns: [("d406", 0, 10), ("d409", 10, 20)]
        )
        let scoped = raw.markingSelf(
            using: speech(seconds: 20, talking: [], echoDuring: [(0, 10)])
        )
        #expect(scoped.participants.filter(\.isSelf).count == 0)
    }

    @Test("a microphone carrying the whole room still names one local user")
    func aMicrophoneCarryingTheWholeRoomStillNamesOneLocalUser() async throws {
        // A call taken on speakers whose echo the canceller could not remove.
        // The call audio is in the microphone at a level the detector fires on, so
        // every turn overlaps something that reads as speech and every reading
        // clears the bar. Marking all of them threw the meeting client's whole
        // account of a five-person standup away on 10 September 2026: the four
        // people it could have named went unnamed, and the transcript kept only
        // the notetaker bot that never spoke.
        //
        // The local user still reads highest, because their turns hold their
        // own voice and not a copy of it.
        let raw = sensors(
            participants: [
                participant("d560", "Marlow Fenn"),
                participant("d556", "Grace"),
                participant("d557", "Ada"),
                participant("d558", "Bryn"),
            ],
            turns: [("d560", 0, 60), ("d556", 60, 160), ("d557", 160, 260), ("d558", 260, 360)]
        )
        // The microphone reads as speech through the user's own turn and
        // through two thirds of everybody else's.
        let leaking = speech(
            seconds: 400,
            talking: [(0, 60), (60, 130), (160, 230), (260, 330)]
        )
        let scoped = raw.markingSelf(using: leaking)
        #expect(scoped.participants.filter(\.isSelf).count == 1)
        #expect(scoped.participants.first { $0.id == "d560" }?.isSelf == true)
        // And the other three are still there to be named.
        #expect(SensorAttribution.speakerEntries(sensors: scoped).count == 3)
    }

    @Test("a sliver of turn is not enough to call somebody the local user")
    func aSliverOfTurnIsNotEnoughToCallSomebodyTheLocalUser() async throws {
        // The dangerous direction. Being marked self removes a
        // participant from the roster entries, from word attribution
        // and from enrolment, so their name never lands anywhere. A
        // participant whose whole presence is one short turn that
        // happens to fall under the local user's speech would otherwise
        // score a clean 1.0: across the recordings on disk, 86 of 771
        // turns clear the threshold on their own, and 79 of those are
        // five seconds or shorter.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 2), ("U2", 10, 120)]
        )
        let scoped = raw.markingSelf(
            using: speech(seconds: 200, talking: [(0, 2), (10, 120)])
        )
        // Grace has the evidence to be judged and is the local user.
        // Ada has two seconds and is left alone.
        #expect(!(scoped.participants.first { $0.id == "U1" }?.isSelf == true))
        #expect(scoped.participants.first { $0.id == "U2" }?.isSelf == true)
    }

    @Test("a recording with no call audio judges nobody")
    func aRecordingWithNoRemoteTrackJudgesNobody() async throws {
        // A process tap that produced nothing leaves no remote series,
        // so the level and echo clauses cannot answer and the detector
        // alone would decide. On speakers that marks everybody self and
        // the meeting loses every sensor name.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 60), ("U2", 60, 120)]
        )
        var oneTrack = speech(seconds: 120, talking: [(0, 120)])
        oneTrack.remoteLevels = []
        #expect(raw.markingSelf(using: oneTrack).participants.filter(\.isSelf).count == 0)
    }

    @Test("call audio recorded as digital silence judges nobody")
    func aRemoteRecordedAsDigitalSilenceJudgesNobody() async throws {
        // The sibling of the case above, and the one that shipped. A
        // process tap bound to an application that emits nothing still
        // writes a full-length track, because the aggregate device is
        // clocked by its output sub-device rather than by the tap, so
        // the series is there and every window of it reads the floor.
        // Guarding on the series being non-empty let this through.
        //
        // With the call audio at -120 the level difference is +62 dB for
        // every window and a filtered copy of silence accounts for none
        // of the microphone's energy, so both clauses answer yes to
        // whatever they are asked and the share collapses to whether
        // the detector fired. In the room it fires for whoever is
        // talking: on the recording this is taken from, all six
        // participants scored above 0.87 and every one was marked self,
        // which emptied the roster and left thirty-one minutes under
        // one name.
        let raw = sensors(
            participants: [
                participant("U1", "Ada"), participant("U2", "Grace"),
                participant("U3", "Bryn"),
            ],
            turns: [("U1", 0, 60), ("U2", 60, 120), ("U3", 120, 180)]
        )
        var silent = speech(seconds: 180, talking: [(0, 180)])
        silent.remoteLevels = silent.remoteLevels.map { _ in Int8(-120) }
        #expect(silent.remoteLevels.isEmpty == false)
        #expect(silent.remoteCarriesSignal == false)
        #expect(raw.markingSelf(using: silent).participants.filter(\.isSelf).count == 0)
        // And the names survive to be used, which is the point of not
        // marking them.
        #expect(
            SensorAttribution.speakerEntries(sensors: raw.markingSelf(using: silent)).count == 3
        )
    }

    @Test("call audio that stopped is judged only where it was recorded")
    func aRemoteTrackThatStoppedIsJudgedOnlyWhereItWasRecorded() async throws {
        // A tap that captured the opening and then died leaves a track
        // that carries signal overall and nothing after the moment it
        // stopped. Both halves of that have to be respected.
        //
        // The recording still has call audio, so the track selection and
        // the enrolment guard leave it alone. But a window whose call audio
        // reads the floor was measured against nothing: the level clause
        // reads +100 dB and the echo clause reads zero, so counting
        // those windows marks whoever was talking as the local user, one
        // participant at a time, for the rest of the meeting.
        let raw = sensors(
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [("U1", 0, 60), ("U2", 120, 180)]
        )
        var stopped = speech(seconds: 200, talking: [(0, 60), (120, 180)])
        let died = Int(120 / 0.25)
        for index in stopped.remoteLevels.indices where index >= died {
            stopped.remoteLevels[index] = -120
        }
        #expect(stopped.remoteCarriesSignal == true, "call audio was recorded")

        let scoped = raw.markingSelf(using: stopped)
        #expect(
            scoped.participants.first { $0.id == "U1" }?.isSelf == true,
            "judged on the windows the tap did capture"
        )
        #expect(
            !(scoped.participants.first { $0.id == "U2" }?.isSelf == true),
            "not judged on windows measured against silence"
        )
    }

    @Test("a turn timed past the end of the world is not walked")
    func aTurnTimedPastTheEndOfTheWorldIsNotWalked() async throws {
        // The loop steps a quarter second at a time to the turn's end.
        // A reader that wrote milliseconds where seconds go would spend
        // billions of iterations inside an actor; SpeechEvidence already
        // refuses spans it cannot place, and this has to refuse the walk
        // before it starts.
        let raw = sensors(
            participants: [participant("U1", "Ada")],
            turns: [("U1", 0, 1_000_000_000)]
        )
        #expect(
            raw.markingSelf(using: speech(seconds: 60, talking: [(0, 60)]))
                .participants.filter(\.isSelf).count == 0
        )
    }

    @Test("evidence nobody measured marks nobody")
    func evidenceNobodyMeasuredMarksNobody() async throws {
        // A meeting recorded before the measurement existed, and any
        // path that reaches this before the audio has been read. Absent
        // evidence is not evidence that nobody is the local user, so the
        // record comes back untouched rather than guessed at.
        let raw = sensors(
            participants: [participant("d406", "Marlow"), participant("d409", "Grace")],
            turns: [("d406", 0, 10), ("d409", 10, 20)]
        )
        #expect(raw.markingSelf(using: nil).participants.filter(\.isSelf).count == 0)
        #expect(raw.markingSelf(using: nil).turns.count == 2)
    }

    @Test("a reader cannot change mid-recording")
    func aReaderCannotChangeMidRecording() async throws {
        // A Slack huddle opening beside a Meet call would otherwise fold
        // Slack user ids into a record labelled meet-dom, and nothing
        // downstream could tell the two apart.
        var recorder = SensorRecorder(anchorMonotonic: 0)
        recorder.record(
            SensorReading(
                source: "meet-dom", provider: .googleMeet, at: 1,
                participants: [participant("d406", "Ada")], speakingID: "d406"
            ))
        recorder.record(
            SensorReading(
                source: "slack-huddle-ax", provider: .slack, at: 2,
                participants: [participant("U1", "Someone else")], speakingID: "U1"
            ))
        let finished = recorder.finish(timelineOriginHostTime: 0)
        let raw = try #require(finished)
        #expect(raw.source == "meet-dom")
        #expect(raw.participants.count == 1)
        #expect(raw.participants.first?.id == "d406")
    }
}
@Suite("SensorSelfHandling")
struct SensorSelfHandlingTests {
    @Test("a cluster the local user best explains is left blank")
    func aClusterTheLocalUserBestExplainsIsLeftBlank() async throws {
        // Their voice is not in the remote mixdown, so nothing there is
        // theirs. Naming it after whoever came second would be worse
        // than leaving it for a person to fill in.
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true),
                participant("U2", "Grace"),
            ],
            turns: [("me", 0, 10), ("U2", 30, 40)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 1, 9)], sensors: raw
        )
        #expect(result.matches.count == 0)
    }

    @Test("the local user's turns still block a wrong name")
    func theLocalUserSTurnsStillBlockAWrongName() async throws {
        // This is why their turns stay in the overlap. Removing them
        // left the runner-up at zero, so the margin rule stopped
        // guarding and second place won the cluster outright.
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true),
                participant("U2", "Grace"),
            ],
            turns: [("me", 0, 8), ("U2", 8, 10)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 0, 10)], sensors: raw
        )
        #expect(result.matches.count == 0)
    }

    @Test("the local user is not one of the voices to be found")
    func theLocalUserIsNotOneOfTheVoicesToBeFound() async throws {
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true),
                participant("U2", "Grace"), participant("U3", "Ada"),
            ],
            turns: [("me", 0, 30), ("U2", 30, 60), ("U3", 60, 90)]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 31, 59)], sensors: raw
        )
        #expect(result.matches.count == 1)
        #expect(result.matches.first?.displayName == "Grace")
    }

    @Test("an authoritative self flag short-circuits the measurement")
    func anAuthoritativeSelfFlagShortCircuitsTheMeasurement() async throws {
        // The case that shipped broken twice under the old design.
        // Where the platform said who the local user is, nothing else
        // gets to add a second: a colleague on a noisy line whose share
        // crossed the threshold would otherwise be marked too, and a
        // participant marked self has their turns dropped from word
        // attribution entirely. Their turns still attribute, and their
        // name still lands.
        let raw = sensors(
            participants: [
                participant("me", "Marlow", isSelf: true),
                participant("U2", "Marlow"),
                participant("U3", "Ada"),
                participant("U4", "Grace"),
            ],
            turns: [("me", 0, 30), ("U2", 30, 60), ("U3", 60, 90), ("U4", 90, 120)]
        )
        var authoritative = raw
        authoritative.selfIsAuthoritative = true
        // Evidence that would otherwise mark U2 as well.
        let marked = authoritative.markingSelf(
            using: speech(seconds: 120, talking: [(0, 30), (30, 60)])
        )
        #expect(
            marked.participants.filter(\.isSelf).count == 1,
            "the platform already said who the local user is"
        )
        let result = SensorAttribution.attribute(
            intervals: [
                interval("a", 31, 59), interval("b", 61, 89), interval("c", 91, 119),
            ],
            sensors: marked
        )
        let named = Dictionary(
            uniqueKeysWithValues: result.matches.map { ($0.clusterID, $0.displayName) }
        )
        #expect(named["a"] == "Marlow")
        #expect(named["b"] == "Ada")
        #expect(named["c"] == "Grace")
    }

    @Test("a missing mute reading cannot unmake a speaker")
    func aMissingMuteReadingCannotUnmakeASpeaker() async throws {
        // A tile whose overlay never resolved reads as never-unmuted.
        // Holding the floor is the evidence; mute state is recorded and
        // not consulted, so both people still name their clusters.
        let raw = RawSensors(
            source: "slack-huddle-ax",
            participants: [participant("U1", "Ada"), participant("U2", "Grace")],
            turns: [
                SensorTurn(start: 0, end: 40, participantID: "U1"),
                SensorTurn(start: 40, end: 80, participantID: "U2"),
            ],
            unmutedIDs: ["U1"]
        )
        let result = SensorAttribution.attribute(
            intervals: [interval("a", 1, 39), interval("b", 41, 79)], sensors: raw
        )
        #expect(result.matches.count == 2)
    }
}
@Suite("SlackHuddleTile")
struct SlackHuddleTileTests {
    @Test("the user id is what follows the last underscore")
    func theUserIdIsWhatFollowsTheLastUnderscore() async throws {
        // Own tile and someone else's differ only in the prefix, and the
        // prefix is the session rather than the person. One person on
        // two devices is two tiles carrying one id.
        #expect(
            SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-self_U0BSR53NYHG") == "U0BSR53NYHG"
        )
        #expect(
            SlackHuddleTileParser.userID(
                from: "huddle-grid-gridcell-0a5e5133-729a-48f9-b964-00b1690d7b37_U0BSR50GN82"
            ) == "U0BSR50GN82"
        )
    }

    @Test("only the self_ prefix marks the local user")
    func onlyTheSelfPrefixMarksTheLocalUser() async throws {
        #expect(SlackHuddleTileParser.isSelf("huddle-grid-gridcell-self_U1"))
        #expect(
            !SlackHuddleTileParser.isSelf(
                "huddle-grid-gridcell-0a5e5133-729a-48f9-b964-00b1690d7b37_U2"
            )
        )
        // A display name containing the word does not make it the user.
        #expect(!SlackHuddleTileParser.isSelf("huddle-grid-gridcell-myself_U3"))
    }

    @Test("the accessibility description that is not a tile is rejected")
    func theAccessibilityDescriptionThatIsNotATileIsRejected() async throws {
        #expect(SlackHuddleTileParser.userID(from: "Pbrowse-huddles") == nil)
        #expect(
            SlackHuddleTileParser.userID(
                from: "huddle-grid-gridcell-self_U1-a11y_huddle_peer_tile_description"
            ) == nil
        )
        // The description node is rejected for being a description, not
        // for how its trailing token happens to look. Pinned with one
        // whose token would otherwise pass.
        #expect(
            SlackHuddleTileParser.userID(
                from: "huddle-grid-gridcell-a11y_huddle_peer_tile_description_U0BSR53NYHG"
            ) == nil
        )
    }

    @Test("a placeholder tile is not a person")
    func aPlaceholderTileIsNotAPerson() async throws {
        // Slack renders a tile before its session resolves and writes
        // `pending` where the user id goes. Two recordings on disk carry
        // it beside the same person's real id, so it duplicates the
        // roster. It has never held the floor, and the damage if it did
        // is not a stray label: naming it binds `slack/pending` as a
        // durable handle, and every later placeholder tile in every
        // later meeting is then that person before a second of audio is
        // scored.
        #expect(
            SlackHuddleTileParser.userID(
                from: "huddle-grid-gridcell-0a5e5133-729a-48f9-b964-00b1690d7b37_pending"
            ) == nil
        )
        #expect(SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-self_pending") == nil)
        // Shape, not a list of known ids. A workspace id this app has
        // never seen still has to read as a person.
        #expect(
            SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-self_W012ABCDEFG") == "W012ABCDEFG"
        )
        #expect(
            SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-abc_B0B17GB9VPA") == "B0B17GB9VPA"
        )
        // Slack's own bot, and a classic nine-character account. The
        // bound has to admit both: the shortest account in any recording
        // on disk is eleven, so a length fitted to what was measured
        // would silently drop every account shorter than the corpus.
        #expect(
            SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-abc_USLACKBOT") == "USLACKBOT"
        )
        #expect(
            SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-abc_U023BECGF") == "U023BECGF"
        )
        // Too short to be one, and lowercase never is.
        #expect(SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-abc_U01") == nil)
        #expect(SlackHuddleTileParser.userID(from: "huddle-grid-gridcell-abc_u0b17gb9vpa") == nil)
        // Upper-case and numeric span the whole of Unicode, so the
        // check is ASCII or a Cyrillic run reads as an account.
        #expect(
            SlackHuddleTileParser.userID(
                from: "huddle-grid-gridcell-abc_U\u{0414}\u{0414}\u{0414}\u{0414}\u{0414}\u{0414}\u{0414}\u{0414}"
            ) == nil
        )
        #expect(
            SlackHuddleTileParser.userID(
                from: "huddle-grid-gridcell-abc_U\u{0661}\u{0662}\u{0663}\u{0664}\u{0665}\u{0666}\u{0667}\u{0668}"
            ) == nil
        )
    }

    @Test("the display name comes out of the profile description")
    func theDisplayNameComesOutOfTheProfileDescription() async throws {
        #expect(
            SlackHuddleTileParser.displayName(from: "View Marlow Fenn\'s profile") == "Marlow Fenn"
        )
        #expect(
            SlackHuddleTileParser.displayName(from: "View marlow.fenn525\'s profile") == "marlow.fenn525"
        )
        #expect(SlackHuddleTileParser.displayName(from: "video is off, audio is on") == nil)
    }

    @Test("mute state reads from the description either way round")
    func muteStateReadsFromTheDescriptionEitherWayRound() async throws {
        #expect(SlackHuddleTileParser.isMuted(description: "video is off, audio is on") == false)
        #expect(SlackHuddleTileParser.isMuted(description: "video is off, audio is off") == true)
        #expect(SlackHuddleTileParser.isMuted(description: "View Ada\'s profile") == nil)
    }

    @Test("the speaking class is the one that only exists while set")
    func theSpeakingClassIsTheOneThatOnlyExistsWhileSet() async throws {
        #expect(
            SlackHuddleTileParser.isSpeaking(
                classList: "p-huddle_peer_tile__mic_overlay,p-huddle_peer_tile__overlay--active_speaker"
            )
        )
        // The unmuted modifier is not the speaking one. Reading it as
        // speaking would mark everyone who simply left their microphone on.
        #expect(
            !SlackHuddleTileParser.isSpeaking(
                classList: "p-huddle_peer_tile__name_overlay,p-huddle_peer_tile__name_overlay--unmuted"
            )
        )
    }
}
// The whole path a real meeting takes, minus the audio: a sensor record and
// a diarization run go into a meeting folder, and names come out of the
// speaker map under the right keys and the right origin.

private func remoteChunk(words: [RawTranscriptWord]) -> RawTranscriptChunk {
    RawTranscriptChunk(
        id: "remote_chunk_001", track: .remote, timelineOffset: 0, durationSeconds: 600,
        model: "test", responseFormat: "verbose_json",
        segments: [
            RawTranscriptSegment(
                start: words.first?.start ?? 0, end: words.last?.end ?? 0,
                text: words.map(\.text).joined(), speaker: nil, words: words
            )
        ]
    )
}

private func run(_ intervals: [DiarizationInterval]) -> RawDiarization {
    var diarization = RawDiarization()
    diarization.setActive(
        DiarizationRun(
            id: "remote-001", track: .remote, backend: "test",
            producedAt: Date(timeIntervalSince1970: 0), timelineOffset: 0,
            intervals: intervals
        ))
    return diarization
}

@Suite("SensorAssembly")
struct SensorAssemblyTests {
    @Test("a cluster decides the words it reaches and a turn fills the rest")
    func aClusterDecidesTheWordsItReachesAndATurnFillsTheRest() async throws {
        // The diarizer hears the voices, so it decides who spoke where. A turn
        // labels only what no cluster interval reaches, such as a stretch the
        // diarizer dropped.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there. "),
            RawTranscriptWord(start: 10, end: 11, text: "Missed "),
            RawTranscriptWord(start: 15, end: 16, text: "Later "),
            RawTranscriptWord(start: 16, end: 17, text: "words."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [SensorParticipant(id: "d1", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 14, participantID: "d1")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 14, end: 18, clusterID: "1"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        // The gap word is Ada's by the turn, and Ada is cluster 1, so it
        // takes the cluster's key: one person, one speaker.
        let keys = transcript.utterances.map(\.speakerKey)
        #expect(keys == ["remote-001_speaker_01"], "got \(keys)")
    }

    @Test("a word a turn fills takes the key of the cluster matched to that person")
    func aWordATurnFillsTakesTheKeyOfTheClusterMatchedToThatPerson() async throws {
        // Two people, each with a cluster the turns dominate and each with a
        // word the diarizer dropped. A word filled under a key of the turn's own
        // showed each person twice: once as the cluster and once as a sensor
        // speaker, and if the cluster stayed unnamed the sensor one was the
        // only named copy.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 10, end: 11, text: "dropped "),
            RawTranscriptWord(start: 22, end: 23, text: "Right "),
            RawTranscriptWord(start: 30, end: 31, text: "dropped."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
            ],
            turns: [
                SensorTurn(start: 0, end: 14, participantID: "d1"),
                SensorTurn(start: 20, end: 36, participantID: "d2"),
            ]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 21, end: 25, clusterID: "2"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        let keys = transcript.utterances.map(\.speakerKey)
        #expect(
            Set(keys) == ["remote-001_speaker_01", "remote-001_speaker_02"],
            "no sensor key where a cluster is matched, got \(keys)")
    }

    @Test("a person with two matched clusters has the gap word go to the larger one")
    func aPersonWithTwoMatchedClustersHasTheGapWordGoToTheLargerOne() async throws {
        let words = [RawTranscriptWord(start: 20, end: 21, text: "dropped.")]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [SensorParticipant(id: "d1", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 30, participantID: "d1")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 25, end: 28, clusterID: "2"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(transcript.utterances.map(\.speakerKey) == ["remote-001_speaker_01"])
    }

    @Test("a person whose words went to a cluster gets no sensor entry")
    func aPersonWhoseWordsWentToAClusterGetsNoSensorEntry() async throws {
        // An entry for a key no utterance uses reaches the people list and
        // offers a name with no audio behind it.
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "d1"),
                SensorTurn(start: 11, end: 20, participantID: "d2"),
            ]
        )
        let diarization = run([DiarizationInterval(start: 1, end: 9, clusterID: "1")])
        let keys = SensorAttribution.speakerEntries(sensors: sensors, diarization: diarization)
            .map(\.key)
        #expect(keys == [SpeakerLabel.sensor(participantID: "d2")], "got \(keys)")
    }

    @Test("a person no cluster passes the guard for has the gap words go to the cluster their turns overlap most")
    func anUnmatchedPersonHasTheGapWordsGoToTheClusterTheirTurnsOverlapMost() async throws {
        // Ada's turn covers 8 of cluster 1's 38 s, under the quarter the naming
        // bar asks for, so the cluster stays unnamed. Her gap word is still hers and
        // goes to that cluster rather than showing her a second time.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 12, end: 13, text: "dropped."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [SensorParticipant(id: "d1", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 20, participantID: "d1")]
        )
        let clusters = [
            DiarizationInterval(start: 1, end: 9, clusterID: "1"),
            DiarizationInterval(start: 25, end: 55, clusterID: "1"),
            DiarizationInterval(start: 60, end: 70, clusterID: "2"),
        ]
        #expect(
            SensorAttribution.attribute(intervals: clusters, sensors: sensors).matches.isEmpty)
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run(clusters), sensors: sensors,
            micTrackIsLocalUser: true, generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(transcript.utterances.map(\.speakerKey) == ["remote-001_speaker_01"])
    }

    @Test("a person with no matched cluster keeps the sensor key for the words a turn fills")
    func aPersonWithNoMatchedClusterKeepsTheSensorKey() async throws {
        let words = [RawTranscriptWord(start: 12, end: 13, text: "Hello.")]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "d1"),
                SensorTurn(start: 11, end: 20, participantID: "d2"),
            ]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 1, end: 9, clusterID: "1")]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(
            transcript.utterances.map(\.speakerKey) == [SpeakerLabel.sensor(participantID: "d2")])
    }

    @Test("a turn outranks the nearest-cluster fallback")
    func aTurnOutranksTheNearestClusterFallback() async throws {
        // Ada's cluster ends 0.2 s before the word, so the half-second nearest
        // fallback would hand the word to Ada. Grace's turn covers it, and no
        // cluster overlaps it, so the turn decides before the fallback runs.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 12.2, end: 12.6, text: "Grace's."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "d1"),
                SensorTurn(start: 12, end: 20, participantID: "d2"),
            ]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 1, end: 12, clusterID: "1")]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(
            transcript.utterances.map(\.speakerKey)
                == ["remote-001_speaker_01", SpeakerLabel.sensor(participantID: "d2")])
    }

    @Test("a Meet call with one other person owns the remote track once the local user is marked")
    func aMeetCallWithOneOtherPersonOwnsTheRemoteTrack() async throws {
        // The diarizer splits the one remote voice in two. Meet records have no
        // authoritative self flag, so this used to take the cluster path and
        // leave the second cluster as an unnamed speaker.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 40, end: 41, text: "Mm-hmm. "),
            RawTranscriptWord(start: 60, end: 61, text: "Later."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "You", isSelf: true),
                SensorParticipant(id: "d2", displayName: "Ada"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "d2"),
                SensorTurn(start: 58, end: 63, participantID: "d2"),
            ],
            selfIsAuthoritative: false
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 59, end: 62, clusterID: "2"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(
            Set(transcript.utterances.map(\.speakerKey))
                == [SpeakerLabel.sensor(participantID: "d2")],
            "got \(transcript.utterances.map(\.speakerKey))")
    }

    @Test("a third person who joins briefly does not have their words filed under the other person")
    func aThirdPersonWhoJoinsBrieflyIsNotFiledUnderTheOtherPerson() async throws {
        // The roster is everyone the client ever listed, so a third person who
        // joined for a minute makes two remote participants and the call is no
        // longer one voice. Giving the track to Ada would put the visitor's
        // words under her name.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 30, end: 31, text: "Quick "),
            RawTranscriptWord(start: 31, end: 32, text: "question."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "You", isSelf: true),
                SensorParticipant(id: "d2", displayName: "Ada"),
                SensorParticipant(id: "d3", displayName: "Grace"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "d2"),
                SensorTurn(start: 29, end: 34, participantID: "d3"),
            ]
        )
        #expect(SensorAttribution.soleRemoteParticipant(sensors: sensors) == nil)
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 29, end: 33, clusterID: "2"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(
            transcript.utterances.map(\.speakerKey)
                == ["remote-001_speaker_01", "remote-001_speaker_02"])
    }

    @Test("a person the turns cover only in part stays one speaker")
    func aPersonTheTurnsCoverOnlyInPartStaysOneSpeaker() async throws {
        // A cluster is named from the turns only where one person covers most
        // of it. Words a turn covers used to leave under a key of the turn's
        // own, so where the turns reached a cluster in part the same voice
        // showed up twice: once named, and once as a speaker nobody had named.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there. "),
            RawTranscriptWord(start: 20, end: 21, text: "Later "),
            RawTranscriptWord(start: 21, end: 22, text: "words."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [SensorParticipant(id: "d1", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 10, participantID: "d1")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 19, end: 23, clusterID: "1"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(Set(transcript.utterances.map(\.speakerKey)) == ["remote-001_speaker_01"])
    }

    @Test("one other person in the call owns the whole remote track")
    func oneOtherPersonInTheCallOwnsTheWholeRemoteTrack() async throws {
        // The call audio is a mixdown of everyone but the local user, so a call
        // with one other person in it holds one voice throughout. On a huddle
        // of 10 September 2026 the diarizer split that voice into two clusters
        // and marked none of the backchannels as speech at all, so the meeting
        // showed three speakers for two people and left a sixth of what the
        // other person said with no name on it.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there. "),
            // A backchannel over the local user, which the diarizer drops for
            // being under a second and no turn covers.
            RawTranscriptWord(start: 30, end: 30.4, text: "Mm-hmm. "),
            RawTranscriptWord(start: 60, end: 61, text: "Later "),
            RawTranscriptWord(start: 61, end: 62, text: "words."),
        ]
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [
                SensorParticipant(id: "U_ME", displayName: "Marlow Fenn", isSelf: true),
                SensorParticipant(id: "U_ADA", displayName: "Ada"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "U_ADA"),
                SensorTurn(start: 20, end: 50, participantID: "U_ME"),
                SensorTurn(start: 58, end: 63, participantID: "U_ADA"),
            ],
            selfIsAuthoritative: true
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                DiarizationInterval(start: 59, end: 63, clusterID: "2"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        let ada = SpeakerLabel.sensor(participantID: "U_ADA")
        #expect(
            transcript.utterances.allSatisfy { $0.speakerKey == ada }, "got \(transcript.utterances.map(\.speakerKey))")
        #expect(
            transcript.utterances.map(\.text).joined(separator: " ")
                .contains("Mm-hmm"),
            "including the backchannel the diarizer never marked"
        )
    }

    @Test("nothing past the client's last reading is claimed for the one participant")
    func nothingPastTheClientSLastReadingIsClaimedForTheOneParticipant() async throws {
        // A roster of two is a claim about the call the client could still see.
        // A reader that stops answering leaves the last roster it gave
        // standing, and a third person joining after that would have their
        // speech rendered and offered for voice confirmation under somebody
        // else's name. The diarizer would at least have given them a cluster.
        //
        // Across the one-to-one huddles on disk the last turn ends at 99.3% to
        // 99.8% of the recording, so the bound costs the last few seconds and
        // nothing else.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there. "),
            // Long after the client went quiet.
            RawTranscriptWord(start: 600, end: 601, text: "Somebody "),
            RawTranscriptWord(start: 601, end: 602, text: "else."),
        ]
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [
                SensorParticipant(id: "U_ME", displayName: "Marlow Fenn", isSelf: true),
                SensorParticipant(id: "U_ADA", displayName: "Ada"),
            ],
            turns: [SensorTurn(start: 0, end: 10, participantID: "U_ADA")],
            selfIsAuthoritative: true
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 599, end: 603, clusterID: "4")]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        let ada = SpeakerLabel.sensor(participantID: "U_ADA")
        #expect(transcript.utterances.first?.speakerKey == ada)
        #expect(
            transcript.utterances.last?.speakerKey == "remote-001_speaker_04",
            "the words past the last reading go back to the diarizer, got \(transcript.utterances.map(\.speakerKey))"
        )
    }

    @Test("a participant the client never heard owns nothing")
    func aParticipantTheClientNeverHeardOwnsNothing() async throws {
        // A speaker keyed to somebody with no line under it is a name offered
        // for a voice with no audio behind it, which is what `speakerEntries`
        // refuses everywhere else.
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [
                SensorParticipant(id: "U_ME", displayName: "Marlow Fenn", isSelf: true),
                SensorParticipant(id: "U_ADA", displayName: "Ada"),
            ],
            turns: [SensorTurn(start: 0, end: 30, participantID: "U_ME")],
            selfIsAuthoritative: true
        )
        #expect(SensorAttribution.soleRemoteParticipant(sensors: sensors) == nil)
        #expect(SensorAttribution.wordIntervals(sensors: sensors).isEmpty)
    }

    @Test("a turn too long to be a claim still says the client was answering")
    func aTurnTooLongToBeAClaimStillSaysTheClientWasAnswering() async throws {
        // The bound asks when the client last said anything, not who held the
        // floor. An indicator stuck for a quarter of an hour is refused as a
        // claim about the speaker and is still evidence the client was there,
        // and reading only the turns short enough to be claims handed a
        // one-to-one walkthrough back to the diarizer from its twentieth
        // second.
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [
                SensorParticipant(id: "U_ME", displayName: "Marlow Fenn", isSelf: true),
                SensorParticipant(id: "U_ADA", displayName: "Ada"),
            ],
            turns: [
                SensorTurn(start: 0, end: 20, participantID: "U_ADA"),
                SensorTurn(start: 20, end: 920, participantID: "U_ADA"),
            ],
            selfIsAuthoritative: true
        )
        let intervals = SensorAttribution.wordIntervals(sensors: sensors)
        #expect(intervals.count == 1)
        #expect(
            abs((intervals.first?.end ?? 0) - 920) <= 0.001,
            "expected the bound at 920, got \(intervals.first?.end ?? 0)"
        )
    }

    @Test("a roster that marks nobody as the local user never owns the whole remote track")
    func aRosterThatMarksNobodyAsTheLocalUserNeverOwnsTheWholeRemoteTrack() async throws {
        // Without a known local user, one of the two tiles could be anybody,
        // and giving words to the wrong one is the mistake this must not make.
        // The marking comes from the client's own flag or the microphone.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 60, end: 61, text: "Later."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Marlow Fenn"),
                SensorParticipant(id: "d2", displayName: "Ada"),
            ],
            turns: [SensorTurn(start: 0, end: 10, participantID: "d2")],
            selfIsAuthoritative: false
        )
        #expect(SensorAttribution.soleRemoteParticipant(sensors: sensors) == nil)
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 59, end: 63, clusterID: "2")]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(transcript.utterances.map(\.speakerKey).contains("remote-001_speaker_02"))
    }

    @Test("a cluster outranks a turn where both cover a word")
    func aClusterOutranksATurnWhereBothCoverAWord() async throws {
        // The turn names one floor holder at a time, so it is wrong wherever
        // two people talk at once. The cluster is the diarizer's reading of the
        // same seconds and keeps its own boundaries.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there."),
        ]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [SensorParticipant(id: "U_ADA", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 10, participantID: "U_ADA")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 1, end: 9, clusterID: "1")]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(transcript.utterances.map(\.speakerKey) == ["remote-001_speaker_01"])
    }

    @Test("words in a turn's tail go to the diarizer, not the last holder")
    func wordsInATurnSTailGoToTheDiarizerNotTheLastHolder() async throws {
        // A turn's end is where the indicator moved: sampled at 0.5 s
        // and released late, so the next speaker's first words can sit
        // inside it. The tail is conceded to the diarizer, which hears
        // the voice change.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            // Inside Ada's turn on paper, and inside Grace's cluster
            // in the audio.
            RawTranscriptWord(start: 10.1, end: 10.4, text: "actually."),
        ]
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [SensorParticipant(id: "U_ADA", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 10.6, participantID: "U_ADA")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([
                DiarizationInterval(start: 1, end: 9.5, clusterID: "1"),
                DiarizationInterval(start: 10, end: 14, clusterID: "2"),
            ]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        let keys = transcript.utterances.map(\.speakerKey)
        #expect(keys.count == 2, "got \(keys)")
        #expect(keys.first == "remote-001_speaker_01")
        #expect(keys.last == "remote-001_speaker_02", "the audio decides the tail")
    }

    @Test("a self turn does not capture remote words")
    func aSelfTurnDoesNotCaptureRemoteWords() async throws {
        // The remote track cannot contain the local user, so a span
        // their turn covers goes to the diarizer, which heard the audio.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there."),
        ]
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [
                SensorParticipant(id: "U_ME", displayName: "Marlow", isSelf: true)
            ],
            turns: [SensorTurn(start: 0, end: 10, participantID: "U_ME")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 1, end: 9, clusterID: "1")]),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(transcript.utterances.map(\.speakerKey) == ["remote-001_speaker_01"])
    }

    @Test("no sensors attributes exactly as before")
    func noSensorsAttributesExactlyAsBefore() async throws {
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there."),
        ]
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run([DiarizationInterval(start: 1, end: 9, clusterID: "1")]),
            sensors: nil,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(transcript.utterances.map(\.speakerKey) == ["remote-001_speaker_01"])
    }

    @Test("turns alone attribute a track the diarizer has not run on")
    func turnsAloneAttributeATrackTheDiarizerHasNotRunOn() async throws {
        // A sensor is evidence in its own right. A meeting whose
        // diarization produced nothing still gets its words attributed
        // where the client saw the floor held.
        let words = [
            RawTranscriptWord(start: 2, end: 3, text: "Hello "),
            RawTranscriptWord(start: 3, end: 4, text: "there."),
        ]
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [SensorParticipant(id: "U_ADA", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 10, participantID: "U_ADA")]
        )
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: RawDiarization(),
            sensors: sensors,
            micTrackIsLocalUser: true,
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        #expect(
            transcript.utterances.map(\.speakerKey) == [SpeakerLabel.sensor(participantID: "U_ADA")]
        )
    }
}
@Suite("SensorRoundTrip")
struct SensorRoundTripTests {
    @Test("a sensor record on disk names the clusters it explains")
    func aSensorRecordOnDiskNamesTheClustersItExplains() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = MeetingRepository(root: root)
        let created = try repository.createMeeting(
            source: .slackHuddle, provider: .slack,
            startedAt: Date(timeIntervalSince1970: 1_787_070_000),
            now: Date(timeIntervalSince1970: 1_787_070_000)
        )
        let store = created.store

        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "test",
                producedAt: Date(timeIntervalSince1970: 1_787_070_000), timelineOffset: 0,
                clusters: [
                    DiarizationCluster(id: "1", speechSeconds: 8),
                    DiarizationCluster(id: "2", speechSeconds: 8),
                ],
                intervals: [
                    DiarizationInterval(start: 1, end: 9, clusterID: "1"),
                    DiarizationInterval(start: 11, end: 19, clusterID: "2"),
                ]
            ))
        try store.writeRawDiarization(diarization)

        try store.writeRawSensors(
            RawSensors(
                source: "slack-huddle-ax",
                participants: [
                    SensorParticipant(id: "U_ME", displayName: "Marlow", isSelf: true),
                    SensorParticipant(id: "U_ADA", displayName: "Ada"),
                    SensorParticipant(id: "U_GRACE", displayName: "Grace"),
                ],
                turns: [
                    SensorTurn(start: 0, end: 10, participantID: "U_ADA"),
                    SensorTurn(start: 10, end: 20, participantID: "U_GRACE"),
                ],
                unmutedIDs: ["U_ME", "U_ADA", "U_GRACE"]
            ))

        let sensors = try #require(store.readRawSensors())
        let entries = SensorAttribution.assignments(
            diarization: try store.readRawDiarization(), sensors: sensors
        )
        var speakers = try store.readSpeakerMap()
        for entry in entries { speakers.applySuggestion(entry.assignment, for: entry.key) }
        try store.writeSpeakerMap(speakers)

        let reread = try store.readSpeakerMap()
        #expect(reread.entries["remote-001_speaker_01"]?.displayName == "Ada")
        #expect(reread.entries["remote-001_speaker_02"]?.displayName == "Grace")
        #expect(reread.entries["remote-001_speaker_01"]?.origin == .sensor)
        #expect(
            reread.entries["remote-001_speaker_01"]?.participantID == "U_ADA",
            "the platform identity is kept, not just the name"
        )
    }

    @Test("a name a person cleared is not written back by the meeting")
    func aNameAPersonClearedIsNotWrittenBackByTheMeeting() async throws {
        // The client hands the same name over every meeting, so without
        // a record of the clearing, a person can never take a roster
        // name off a speaker: the next pass puts it straight back.
        var speakers = SpeakerMap()
        let key = SpeakerLabel.sensor(participantID: "U_ADA")
        speakers.assign("Ada", to: key)
        speakers.assign("", to: key)
        #expect(speakers.entries[key] == nil)

        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [SensorParticipant(id: "U_ADA", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 30, participantID: "U_ADA")]
        )
        for entry in SensorAttribution.speakerEntries(sensors: sensors) {
            speakers.applySuggestion(entry.assignment, for: entry.key)
        }
        #expect(speakers.entries[key] == nil, "the roster wrote the cleared name back")

        // And naming it again lifts the block.
        speakers.assign("Grace", to: key)
        #expect(speakers.entries[key]?.displayName == "Grace")
    }

    @Test("a name a person set is not overwritten by the meeting")
    func aNameAPersonSetIsNotOverwrittenByTheMeeting() async throws {
        // The correction precedence is the reason origins are ranked at
        // all, and this is the case that matters most: a user fixing a
        // wrong name must not have it undone on the next re-analysis.
        var speakers = SpeakerMap()
        speakers.assign("Nadia", to: "remote-001_speaker_01")

        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "test",
                producedAt: Date(timeIntervalSince1970: 0), timelineOffset: 0,
                intervals: [DiarizationInterval(start: 1, end: 9, clusterID: "1")]
            ))
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [SensorParticipant(id: "U_ADA", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 10, participantID: "U_ADA")]
        )
        for entry in SensorAttribution.assignments(
            diarization: diarization, sensors: sensors
        ) {
            speakers.applySuggestion(entry.assignment, for: entry.key)
        }
        #expect(speakers.entries["remote-001_speaker_01"]?.displayName == "Nadia")
        #expect(speakers.entries["remote-001_speaker_01"]?.origin == .human)
    }

    @Test("a participant the client never named leaves the cluster blank")
    func aParticipantTheClientNeverNamedLeavesTheClusterBlank() async throws {
        // Meet reports an identifier like spaces/x/devices/406 before it
        // renders a name. Showing that to a person would be worse than
        // showing nothing.
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "test",
                producedAt: Date(timeIntervalSince1970: 0), timelineOffset: 0,
                intervals: [DiarizationInterval(start: 1, end: 9, clusterID: "1")]
            ))
        let sensors = RawSensors(
            source: "meet-dom",
            participants: [SensorParticipant(id: "spaces/x/devices/406")],
            turns: [SensorTurn(start: 0, end: 10, participantID: "spaces/x/devices/406")]
        )
        #expect(
            SensorAttribution.assignments(diarization: diarization, sensors: sensors).count == 0
        )
    }
}

/// The attribution modes `pipit-eval` compares. The application runs `current`
/// whatever these do, so the first test pins what a default assembler does.
@Suite("SensorAttributionModes")
struct SensorAttributionModeTests {
    private let words = [
        RawTranscriptWord(start: 2, end: 3, text: "Hello "),
        RawTranscriptWord(start: 3, end: 4, text: "there. "),
        RawTranscriptWord(start: 10, end: 11, text: "Missed "),
        RawTranscriptWord(start: 15, end: 16, text: "Later "),
        RawTranscriptWord(start: 16, end: 17, text: "words."),
    ]
    private let clusters = [
        DiarizationInterval(start: 1, end: 9, clusterID: "1"),
        DiarizationInterval(start: 14, end: 18, clusterID: "1"),
    ]

    private func keys(
        _ mode: SensorAttributionMode, sensors: RawSensors, clusters: [DiarizationInterval]
    ) -> [String] {
        TranscriptAssembler(configuration: .init(sensorMode: mode)).assemble(
            raw: RawTranscript(chunks: [remoteChunk(words: words)]),
            diarization: run(clusters), sensors: sensors,
            micTrackIsLocalUser: true, generatedAt: Date(timeIntervalSince1970: 0)
        ).utterances.map(\.speakerKey)
    }

    private var meet: RawSensors {
        RawSensors(
            source: "google_meet-dom",
            participants: [SensorParticipant(id: "d1", displayName: "Ada")],
            turns: [SensorTurn(start: 0, end: 14, participantID: "d1")]
        )
    }

    @Test("an assembler left alone runs the current mode")
    func anAssemblerLeftAloneRunsTheCurrentMode() async throws {
        #expect(TranscriptAssembler.Configuration().sensorMode == .current)
    }

    @Test("diarizer-names files no word under a participant's own key")
    func diarizerNamesFilesNoWordUnderAParticipantsOwnKey() async throws {
        // Grace holds the floor over a stretch no cluster reaches, and no
        // cluster is matched to her. `current` files those words under her
        // sensor key, which is the only key she has.
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
            ],
            turns: [
                SensorTurn(start: 0, end: 10, participantID: "d1"),
                SensorTurn(start: 12, end: 20, participantID: "d2"),
            ]
        )
        let reached = [DiarizationInterval(start: 1, end: 9, clusterID: "1")]
        let current = keys(.current, sensors: sensors, clusters: reached)
        let alone = keys(.diarizerNames, sensors: sensors, clusters: reached)
        #expect(current.contains(SpeakerLabel.sensor(participantID: "d2")), "got \(current)")
        #expect(!alone.contains(SpeakerLabel.sensor(participantID: "d2")), "got \(alone)")
    }

    @Test("sensor-first lets a turn outrank the cluster that reaches the word")
    func sensorFirstLetsATurnOutrankTheClusterThatReachesTheWord() async throws {
        let sensorFirst = keys(.sensorFirst, sensors: meet, clusters: clusters)
        #expect(sensorFirst.first == SpeakerLabel.sensor(participantID: "d1"), "got \(sensorFirst)")
        #expect(keys(.current, sensors: meet, clusters: clusters).first == "remote-001_speaker_01")
    }

    @Test("diarizer-names carries a one-to-one call's name onto every remote cluster")
    func diarizerNamesCarriesAOneToOneCallsNameOntoEveryRemoteCluster() async throws {
        let sensors = RawSensors(
            source: "slack-huddle-ax",
            participants: [
                SensorParticipant(id: "U_ME", displayName: "Marlow Fenn", isSelf: true),
                SensorParticipant(id: "U_ADA", displayName: "Ada"),
            ],
            turns: [SensorTurn(start: 0, end: 10, participantID: "U_ADA")],
            selfIsAuthoritative: true
        )
        // The diarizer split the one remote voice in two, and the second
        // cluster is one no turn covers.
        let split = [
            DiarizationInterval(start: 1, end: 9, clusterID: "1"),
            DiarizationInterval(start: 14, end: 18, clusterID: "2"),
        ]
        let diarization = run(split)
        let named = SensorAttribution.assignments(
            diarization: diarization, sensors: sensors, mode: .diarizerNames
        )
        #expect(Set(named.map(\.assignment.displayName)) == ["Ada"])
        #expect(named.count == 2)
        #expect(
            SensorAttribution.assignments(diarization: diarization, sensors: sensors, mode: .current)
                .count == 1)
        #expect(
            keys(.diarizerNames, sensors: sensors, clusters: split)
                == ["remote-001_speaker_01", "remote-001_speaker_02"])
    }

    @Test("a cluster the turns cover only in part takes the name strict-names refuses")
    func aClusterTheTurnsCoverOnlyInPartTakesTheNameStrictNamesRefuses() async throws {
        // Ada's turn reaches 3 s of a 10 s cluster and nobody else's does: not
        // half of the cluster, but all of what the turns say about it.
        let diarization = run([DiarizationInterval(start: 0, end: 10, clusterID: "1")])
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Marlow"),
            ],
            turns: [SensorTurn(start: 0, end: 3, participantID: "d1")]
        )
        #expect(
            SensorAttribution.assignments(
                diarization: diarization, sensors: sensors, mode: .strictNames
            ).isEmpty)
        let named = SensorAttribution.assignments(diarization: diarization, sensors: sensors)
        #expect(named.map(\.assignment.displayName) == ["Ada"])
    }

    @Test("the naming rule still refuses a cluster the local user's turns explain")
    func theNamingRuleStillRefusesAClusterTheLocalUsersTurnsExplain() async throws {
        let diarization = run([DiarizationInterval(start: 0, end: 10, clusterID: "1")])
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "me", displayName: "Marlow", isSelf: true),
            ],
            turns: [
                SensorTurn(start: 0, end: 8, participantID: "me"),
                SensorTurn(start: 8, end: 10, participantID: "d1"),
            ]
        )
        #expect(
            SensorAttribution.assignments(
                diarization: diarization, sensors: sensors
            ).isEmpty)
    }

    @Test("the naming rule does not let a competing speaker's turns tie")
    func theNamingRuleDoesNotLetACompetingSpeakersTurnsTie() async throws {
        let diarization = run([DiarizationInterval(start: 0, end: 10, clusterID: "1")])
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Marlow"),
            ],
            turns: [
                SensorTurn(start: 0, end: 4, participantID: "d1"),
                SensorTurn(start: 4, end: 7.5, participantID: "d2"),
            ]
        )
        #expect(
            SensorAttribution.assignments(
                diarization: diarization, sensors: sensors
            ).isEmpty)
    }

    @Test("a cluster an overlapping call's turns cover only in part takes its name")
    func aClusterAnOverlappingCallsTurnsCoverOnlyInPartTakesItsName() async throws {
        // The shape of a call where people talk over each other: the client
        // marks one floor holder at a time, so Ada's turns reach 4 s of her
        // 10 s cluster, the local user talking over her reaches 2 s, and no
        // turn covers the rest. Nothing points at anyone but Ada.
        let diarization = run([DiarizationInterval(start: 0, end: 10, clusterID: "1")])
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
                SensorParticipant(id: "me", displayName: "You", isSelf: true),
            ],
            turns: [
                SensorTurn(start: 0, end: 4, participantID: "d1"),
                SensorTurn(start: 5, end: 7, participantID: "me"),
            ]
        )
        let named = SensorAttribution.assignments(diarization: diarization, sensors: sensors)
        #expect(named.map(\.assignment.displayName) == ["Ada"])
        #expect(
            SensorAttribution.assignments(
                diarization: diarization, sensors: sensors, mode: .strictNames
            ).isEmpty)
    }

    @Test("a voice is enrolled only from a cluster the strict rule matches")
    func aVoiceIsEnrolledOnlyFromAClusterTheStrictRuleMatches() async throws {
        // Ada's turn covers 8 s of a 20 s cluster: enough to name it, not
        // enough to put its audio in her profile. A wrong name shows once and
        // can be corrected; a wrong voice in a profile reaches every later
        // meeting.
        let partial = [DiarizationInterval(start: 0, end: 20, clusterID: "1")]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
            ],
            turns: [SensorTurn(start: 0, end: 8, participantID: "d1")]
        )
        #expect(
            SensorAttribution.assignments(diarization: run(partial), sensors: sensors)
                .map(\.assignment.displayName) == ["Ada"])
        #expect(SensorAttribution.enrollmentIntervals(sensors: sensors, diarized: partial).isEmpty)
        // The same turn over a cluster it covers in full enrolls.
        let covered = [DiarizationInterval(start: 0, end: 8, clusterID: "1")]
        #expect(!SensorAttribution.enrollmentIntervals(sensors: sensors, diarized: covered).isEmpty)
    }

    @Test("the local user counts in full against a name only under the strict rule")
    func theLocalUserCountsInFullAgainstANameOnlyUnderTheStrictRule() async throws {
        // Ada holds 6 s of the cluster and the local user, talking over her,
        // 4.5 s. At full weight that is a 1.33 lead, under the 1.5 margin; at
        // half weight it is 2.67. Enrolment keeps the full weight, so none of
        // this audio reaches Ada's profile.
        let intervals = [DiarizationInterval(start: 0, end: 10, clusterID: "1")]
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "me", displayName: "You", isSelf: true),
            ],
            turns: [
                SensorTurn(start: 0, end: 6, participantID: "d1"),
                SensorTurn(start: 5.5, end: 10, participantID: "me"),
            ]
        )
        #expect(
            SensorAttribution.assignments(diarization: run(intervals), sensors: sensors)
                .map(\.assignment.displayName) == ["Ada"])
        #expect(
            SensorAttribution.assignments(
                diarization: run(intervals), sensors: sensors, mode: .strictNames
            ).isEmpty)
        #expect(SensorAttribution.enrollmentIntervals(sensors: sensors, diarized: intervals).isEmpty)
    }

    @Test("turns scattered over three people name nobody")
    func turnsScatteredOverThreePeopleNameNobody() async throws {
        // Ada clears the coverage bar (3 s of 10) and leads each rival by more
        // than 1.5 times, but holds only 3 of the 6.8 s the turns cover.
        let sensors = RawSensors(
            source: "google_meet-dom",
            participants: [
                SensorParticipant(id: "d1", displayName: "Ada"),
                SensorParticipant(id: "d2", displayName: "Grace"),
                SensorParticipant(id: "d3", displayName: "Hal"),
            ],
            turns: [
                SensorTurn(start: 0, end: 3, participantID: "d1"),
                SensorTurn(start: 3, end: 4.9, participantID: "d2"),
                SensorTurn(start: 4.9, end: 6.8, participantID: "d3"),
            ]
        )
        #expect(
            SensorAttribution.assignments(
                diarization: run([DiarizationInterval(start: 0, end: 10, clusterID: "1")]),
                sensors: sensors
            ).isEmpty)
    }
}
