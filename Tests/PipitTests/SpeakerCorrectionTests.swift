import Foundation
import PipitCore
import Testing

// Attribution, the layers above it, and the rule that a person's correction is
// the last word.

private func interval(_ start: Double, _ end: Double, _ cluster: String) -> DiarizationInterval {
    DiarizationInterval(start: start, end: end, clusterID: cluster)
}

private func word(_ text: String, _ start: Double, _ end: Double) -> RawTranscriptWord {
    RawTranscriptWord(start: start, end: end, text: text)
}

@Suite("SpeakerAlignment")
struct SpeakerAlignmentTests {
    @Test("a word goes to the cluster it overlaps most")
    func aWordGoesToTheClusterItOverlapsMost() async throws {
        let intervals = [interval(0, 5, "S1"), interval(4.5, 10, "S2")]
        let (clusters, statistics) = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 4.6, end: 6.0)], to: intervals
        )
        #expect((clusters.first ?? nil) == "S2", "1.5 s of overlap beats 0.4 s")
        #expect(statistics.byOverlap == 1)
        #expect(statistics.straddled == 1, "a boundary word is counted, not special-cased")
    }

    @Test("a speaker keeps the word when their turn is split into two intervals")
    func splitTurn() {
        let (clusters, statistics) = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 0, end: 1)],
            to: [interval(0.6, 1, "A"), interval(0.2, 0.8, "B"), interval(0, 0.4, "A")])
        #expect(clusters == ["A"])
        #expect(statistics.straddled == 1)
    }

    @Test("duplicate intervals count once for both overlap and speaker changes")
    func duplicateIntervals() {
        let (clusters, statistics) = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 0, end: 1), TimedSpan(start: 0, end: 0.1)],
            to: [interval(0, 0.4, "A"), interval(0, 0.4, "A"), interval(0.2, 0.8, "B")])
        #expect(clusters == ["B", "A"])
        #expect(statistics.straddled == 1)
    }

    @Test("a turn that only touches a word cannot claim it when the fallback is off")
    func touchingTurn() {
        let spans = [TimedSpan(start: 1, end: 2)]
        let turns = [interval(0, 1, "A"), interval(2, 3, "B")]
        let strict = SpeakerAlignment.assign(spans: spans, to: turns, nearestWithinSeconds: 0)
        #expect(strict.clusters == [nil])
        #expect(strict.statistics.unassigned == 1)
        #expect(SpeakerAlignment.assign(spans: spans, to: turns).clusters == ["A"])
    }

    @Test("equal coverage goes to the first turn regardless of dictionary order")
    func tiedCoverage() {
        let (clusters, _) = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 0, end: 1)],
            to: [interval(0.25, 0.75, "A"), interval(0, 0.25, "B"), interval(0.75, 1, "B")])
        #expect(clusters == ["B"])
    }

    @Test("a word in a gap adopts the nearest cluster within half a second")
    func aWordInAGapAdoptsTheNearestClusterWithinHalfASecond() async throws {
        let intervals = [interval(0, 5, "S1"), interval(8, 12, "S2")]
        let near = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 5.2, end: 5.4)], to: intervals
        )
        #expect((near.clusters.first ?? nil) == "S1")
        #expect(near.statistics.byNearest == 1)

        let far = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 6.0, end: 6.4)], to: intervals
        )
        #expect((far.clusters.first ?? nil) == nil, "1 s from any speech is nobody's word")
        #expect(far.statistics.unassigned == 1)
    }

    @Test("with no diarization at all every word is unattributed")
    func withNoDiarizationAtAllEveryWordIsUnattributed() async throws {
        let (clusters, statistics) = SpeakerAlignment.assign(
            spans: [TimedSpan(start: 1, end: 2), TimedSpan(start: 3, end: 4)], to: []
        )
        #expect(clusters.count == 2)
        #expect(clusters.allSatisfy { $0 == nil })
        #expect(statistics.unassigned == 2)
        #expect(
            abs(statistics.attributedShare - 0) <= 0.0001,
            "expected \(0) ± \(0.0001), got \(statistics.attributedShare)"
        )
    }

    @Test("a long meeting's words are attributed in the order they were given")
    func aLongMeetingsWordsAreAttributedInTheOrderTheyWereGiven() async throws {
        var intervals: [DiarizationInterval] = []
        for index in 0..<400 {
            let start = Double(index) * 5
            intervals.append(interval(start, start + 4, index.isMultiple(of: 2) ? "S1" : "S2"))
        }
        let spans = (0..<400).map { TimedSpan(start: Double($0) * 5 + 1, end: Double($0) * 5 + 2) }
        let (clusters, statistics) = SpeakerAlignment.assign(spans: spans, to: intervals)
        #expect(statistics.byOverlap == 400)
        #expect(clusters[0] == "S1")
        #expect(clusters[1] == "S2")
        #expect(clusters[399] == "S2")
    }
}

@Suite("SpeakerAttribution")
struct SpeakerAttributionTests {
    @Test("a segment spanning two speakers is split at the change")
    func aSegmentSpanningTwoSpeakersIsSplitAtTheChange() async throws {
        let chunk = RawTranscriptChunk(
            id: "remote_full", track: .remote, timelineOffset: 0, durationSeconds: 20,
            model: "whisperkit", responseFormat: "local_words",
            segments: [
                RawTranscriptSegment(
                    start: 0, end: 8, text: "yes exactly no i disagree", speaker: nil,
                    words: [
                        word(" yes", 0.0, 0.5), word(" exactly", 0.6, 1.2),
                        word(" no", 5.0, 5.3), word(" i", 5.4, 5.6),
                        word(" disagree", 5.7, 6.4),
                    ]
                )
            ]
        )
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "fluidaudio-offline-0.15.6",
                producedAt: Date(), timelineOffset: 0,
                clusters: [
                    DiarizationCluster(id: "S1", speechSeconds: 2),
                    DiarizationCluster(id: "S2", speechSeconds: 2),
                ],
                intervals: [interval(0, 2, "S1"), interval(4.8, 7, "S2")]
            ))

        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [chunk]), diarization: diarization,
            micTrackIsLocalUser: false, generatedAt: Date()
        )
        #expect(transcript.utterances.count == 2)
        #expect(transcript.utterances[0].text == "yes exactly")
        #expect(transcript.utterances[1].text == "no i disagree")
        #expect(transcript.utterances[0].speakerKey != transcript.utterances[1].speakerKey)
        #expect(
            transcript.utterances[0].speakerKey.hasPrefix("remote-001_speaker_"),
            "the run is part of the key, so a re-analysis cannot inherit its names"
        )
    }

    @Test("segments that already name a speaker are left exactly as they are")
    func segmentsThatAlreadyNameASpeakerAreLeftExactlyAsTheyAre() async throws {
        // The cloud diarizer's own output. Re-deriving it from intervals
        // would change a working result for nothing.
        let chunk = RawTranscriptChunk(
            id: "remote_chunk_001", track: .remote, timelineOffset: 0, durationSeconds: 10,
            model: "gpt-4o-transcribe-diarize", responseFormat: "diarized_json",
            segments: [
                RawTranscriptSegment(start: 0, end: 3, text: "hello", speaker: "A"),
                RawTranscriptSegment(start: 4, end: 7, text: "hi there", speaker: "B"),
            ]
        )
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "gpt-4o-transcribe-diarize",
                producedAt: Date(), timelineOffset: 0,
                intervals: [interval(0, 7, "everything-is-one-speaker")]
            ))
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [chunk]), diarization: diarization,
            micTrackIsLocalUser: false, generatedAt: Date()
        )
        #expect(transcript.utterances.count == 2)
        #expect(transcript.utterances[0].speakerKey == "remote_chunk_001_speaker_00")
        #expect(transcript.utterances[1].speakerKey == "remote_chunk_001_speaker_01")
    }

    @Test("a backchannel nobody claimed stays with the words around it")
    func aBackchannelNobodyClaimedStaysWithTheWordsAroundIt() async throws {
        let chunk = RawTranscriptChunk(
            id: "remote_full", track: .remote, timelineOffset: 0, durationSeconds: 20,
            model: "whisperkit", responseFormat: "local_words",
            segments: [
                RawTranscriptSegment(
                    start: 0, end: 6, text: "so the plan yeah is to ship", speaker: nil,
                    words: [
                        word(" so", 0.0, 0.3), word(" the", 0.4, 0.6), word(" plan", 0.7, 1.0),
                        // Spoken over the speaker, so the diarizer dropped it.
                        word(" yeah", 3.0, 3.2),
                        word(" is", 5.1, 5.3), word(" to", 5.4, 5.5), word(" ship", 5.6, 5.9),
                    ]
                )
            ]
        )
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "fluidaudio-offline-0.15.6",
                producedAt: Date(), timelineOffset: 0,
                clusters: [DiarizationCluster(id: "S1", speechSeconds: 5)],
                intervals: [interval(0, 1.2, "S1"), interval(5.0, 6.0, "S1")]
            ))
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [chunk]), diarization: diarization,
            micTrackIsLocalUser: false, generatedAt: Date()
        )
        let text = transcript.utterances.map(\.text).joined(separator: " ")
        #expect(text.contains("yeah"), "an unattributed word is kept, not dropped")
        #expect(Set(transcript.utterances.map(\.speakerKey)).count == 1)
    }

    @Test("a turn's opening words stay with the turn")
    func aTurnsOpeningWordsStayWithTheTurn() async throws {
        // Measured on a Meet recording on 3 September 2026. The
        // diarizer's first interval for a turn can land seconds after
        // the words start: on that call one turn opened at 170.56 and
        // the interval began at 174.30. Inheritance ran forwards only,
        // so the words before it had nothing to inherit and came out as
        // a speakerless line of their own. Bryn B's "Okay. Okay," was
        // torn off the front of his own sentence nine times over.
        //
        // The recogniser's segment is the unit. A leading run takes the
        // first speaker named inside its own segment rather than the
        // one before it, because the segment is one pass over one
        // stretch of speech and its words belong together.
        let chunk = RawTranscriptChunk(
            id: "remote_full", track: .remote, timelineOffset: 0, durationSeconds: 20,
            model: "fluidaudio-parakeet-tdt-v3", responseFormat: "local_words",
            segments: [
                RawTranscriptSegment(
                    start: 0, end: 6, text: "okay okay great we can build it", speaker: nil,
                    words: [
                        // The diarizer's interval starts at 3.0, so these
                        // three fall outside every interval it produced.
                        word(" okay", 0.0, 0.4), word(" okay", 0.5, 0.9),
                        word(" great", 1.0, 1.4),
                        word(" we", 3.1, 3.3), word(" can", 3.4, 3.6),
                        word(" build", 3.7, 4.0), word(" it", 4.1, 4.3),
                    ]
                )
            ]
        )
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "fluidaudio-offline-0.15.6",
                producedAt: Date(), timelineOffset: 0,
                clusters: [DiarizationCluster(id: "S1", speechSeconds: 5)],
                intervals: [interval(3.0, 6.0, "S1")]
            ))
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [chunk]), diarization: diarization,
            micTrackIsLocalUser: false, generatedAt: Date()
        )
        #expect(transcript.utterances.count == 1, "the turn is not torn in two")
        #expect(
            transcript.utterances.first?.text.hasPrefix("okay okay great") == true,
            "the opening words stay at the front of the turn"
        )
        #expect(
            !transcript.utterances.contains { $0.speakerKey.hasSuffix("unattributed") },
            "and they are not left speakerless"
        )
    }

    @Test("a segment the diarizer never reached stays unattributed")
    func aSegmentTheDiarizerNeverReachedStaysUnattributed() async throws {
        // The seed is the segment's own first named speaker, so a
        // segment holding none keeps today's answer. Nothing is better
        // than a name borrowed from a stretch of audio nobody scored.
        let chunk = RawTranscriptChunk(
            id: "remote_full", track: .remote, timelineOffset: 0, durationSeconds: 20,
            model: "fluidaudio-parakeet-tdt-v3", responseFormat: "local_words",
            segments: [
                RawTranscriptSegment(
                    start: 0, end: 2, text: "okay", speaker: nil,
                    words: [word(" okay", 0.0, 0.4)]
                )
            ]
        )
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "fluidaudio-offline-0.15.6",
                producedAt: Date(), timelineOffset: 0,
                clusters: [DiarizationCluster(id: "S1", speechSeconds: 5)],
                intervals: [interval(40, 46, "S1")]
            ))
        let transcript = TranscriptAssembler().assemble(
            raw: RawTranscript(chunks: [chunk]), diarization: diarization,
            micTrackIsLocalUser: false, generatedAt: Date()
        )
        #expect(transcript.utterances.allSatisfy { $0.speakerKey.hasSuffix("unattributed") })
    }
}

@Suite("SpeakerCorrections")
struct SpeakerCorrectionsTests {
    @Test("renaming a cluster changes every line it owns and nothing else")
    func renamingAClusterChangesEveryLineItOwnsAndNothingElse() async throws {
        var map = SpeakerMap()
        map.assign("Talia", to: "remote-001_speaker_00")
        let mine = Utterance(
            id: "u1", start: 0, end: 3, track: .remote,
            rawSpeakerLabel: "remote-001_speaker_00",
            speakerKey: "remote-001_speaker_00", text: "hello",
            chunkID: "remote_full", model: "whisperkit"
        )
        let theirs = Utterance(
            id: "u2", start: 4, end: 6, track: .remote,
            rawSpeakerLabel: "remote-001_speaker_01",
            speakerKey: "remote-001_speaker_01", text: "hi",
            chunkID: "remote_full", model: "whisperkit"
        )
        #expect(map.resolvedName(for: mine, numbers: SpeakerNumbers()) == "Talia")
        #expect(map.resolvedName(for: theirs, numbers: SpeakerNumbers()) == "Speaker 2")
    }

    @Test("correcting one line leaves every other line in its cluster alone")
    func correctingOneLineLeavesEveryOtherLineInItsClusterAlone() async throws {
        var map = SpeakerMap()
        map.assign("Talia", to: "remote-001_speaker_00")
        let first = Utterance(
            id: "u1", start: 0, end: 3, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_00", text: "one",
            chunkID: "remote_full", model: "whisperkit"
        )
        let second = Utterance(
            id: "u2", start: 4, end: 7, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_00", text: "two",
            chunkID: "remote_full", model: "whisperkit"
        )
        map.overrideUtterance(
            second,
            with: SpeakerAssignment(displayName: "Bryn", origin: .human),
            at: Date()
        )
        #expect(map.resolvedName(for: first, numbers: SpeakerNumbers()) == "Talia")
        #expect(map.resolvedName(for: second, numbers: SpeakerNumbers()) == "Bryn")
        #expect(
            map.entries["remote-001_speaker_00"]?.displayName == "Talia",
            "the cluster mapping is untouched"
        )
    }

    @Test("a line correction beats the cluster it belongs to")
    func aLineCorrectionBeatsTheClusterItBelongsTo() async throws {
        var map = SpeakerMap()
        let line = Utterance(
            id: "u1", start: 10, end: 14, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_02", text: "friday",
            chunkID: "remote_full", model: "whisperkit"
        )
        map.overrideUtterance(
            line, with: SpeakerAssignment(displayName: "Bryn", origin: .human), at: Date()
        )
        map.assign("Talia", to: "remote-001_speaker_02")
        #expect(map.resolvedName(for: line, numbers: SpeakerNumbers()) == "Bryn")
    }

    @Test("a correction survives the transcript being reassembled differently")
    func aCorrectionSurvivesTheTranscriptBeingReassembledDifferently() async throws {
        // Anchored to a moment, not to a line identifier, because
        // re-analysing speakers moves where turns begin and end.
        var map = SpeakerMap()
        let before = Utterance(
            id: "remote_full-3", start: 20, end: 26, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_00", text: "we can have that friday",
            chunkID: "remote_full", model: "whisperkit"
        )
        map.overrideUtterance(
            before, with: SpeakerAssignment(displayName: "Bryn", origin: .human), at: Date()
        )

        // The same moment, in a line with a different identifier, a
        // different cluster and different boundaries.
        let after = Utterance(
            id: "remote_full-11", start: 22, end: 24, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-002_speaker_04", text: "we can have that friday",
            chunkID: "remote_full", model: "whisperkit"
        )
        #expect(map.resolvedName(for: after, numbers: SpeakerNumbers()) == "Bryn")
    }

    @Test("a correction survives the corrected line being split in two")
    func aCorrectionSurvivesTheCorrectedLineBeingSplitInTwo() async throws {
        // Re-analysing at a higher speaker count splits turns. Anchored
        // to the midpoint alone, the correction landed on whichever half
        // happened to contain that instant and vanished from the other.
        var map = SpeakerMap()
        let before = Utterance(
            id: "u1", start: 10, end: 14, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_00", text: "and then we shipped it on friday",
            chunkID: "remote_full", model: "whisperkit"
        )
        map.overrideUtterance(
            before, with: SpeakerAssignment(displayName: "Bryn", origin: .human), at: Date()
        )

        let firstHalf = Utterance(
            id: "u9", start: 10, end: 12, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-002_speaker_03", text: "and then we",
            chunkID: "remote_full", model: "whisperkit"
        )
        let secondHalf = Utterance(
            id: "u10", start: 12, end: 14, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-002_speaker_04", text: "shipped it on friday",
            chunkID: "remote_full", model: "whisperkit"
        )
        #expect(map.resolvedName(for: firstHalf, numbers: SpeakerNumbers()) == "Bryn")
        #expect(map.resolvedName(for: secondHalf, numbers: SpeakerNumbers()) == "Bryn")

        // And a line the correction never covered is untouched.
        let elsewhere = Utterance(
            id: "u11", start: 30, end: 34, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-002_speaker_05", text: "different turn",
            chunkID: "remote_full", model: "whisperkit"
        )
        #expect(map.resolvedName(for: elsewhere, numbers: SpeakerNumbers()) == "Speaker 6")
    }

    @Test("correcting the same line twice leaves one correction")
    func correctingTheSameLineTwiceLeavesOneCorrection() async throws {
        var map = SpeakerMap()
        let line = Utterance(
            id: "u1", start: 0, end: 4, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_00", text: "x", chunkID: "c", model: "m"
        )
        for name in ["Bryn", "Talia", "John"] {
            map.overrideUtterance(
                line, with: SpeakerAssignment(displayName: name, origin: .human), at: Date()
            )
        }
        #expect(map.utteranceOverrides.count == 1)
        #expect(map.resolvedName(for: line, numbers: SpeakerNumbers()) == "John")

        map.clearOverride(for: line)
        #expect(map.utteranceOverrides.isEmpty)
        #expect(map.resolvedName(for: line, numbers: SpeakerNumbers()) == "Speaker 1")
    }

    @Test("a correction on one track does not reach the same moment on the other")
    func aCorrectionOnOneTrackDoesNotReachTheSameMomentOnTheOther() async throws {
        var map = SpeakerMap()
        let remote = Utterance(
            id: "r", start: 10, end: 14, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "k", text: "x", chunkID: "c", model: "m"
        )
        let mic = Utterance(
            id: "m", start: 10, end: 14, track: .mic, rawSpeakerLabel: nil,
            speakerKey: SpeakerLabel.localUser, text: "y", chunkID: "c", model: "m"
        )
        map.overrideUtterance(
            remote, with: SpeakerAssignment(displayName: "Bryn", origin: .human), at: Date()
        )
        #expect(map.resolvedName(for: remote, numbers: SpeakerNumbers()) == "Bryn")
        #expect(map.resolvedName(for: mic, numbers: SpeakerNumbers()) == "Me")
    }

    @Test("the precedence of automatic sources is enforced when they are written")
    func thePrecedenceOfAutomaticSourcesIsEnforcedWhenTheyAreWritten() async throws {
        var map = SpeakerMap()
        let key = "remote-001_speaker_00"

        map.applySuggestion(
            SpeakerAssignment(displayName: "Guessed", origin: .ai), for: key
        )
        map.applySuggestion(
            SpeakerAssignment(displayName: "Recognized", origin: .voiceProfile), for: key
        )
        #expect(map.displayName(for: key) == "Recognized", "a voice match beats a guess")

        map.applySuggestion(
            SpeakerAssignment(displayName: "Guessed again", origin: .ai), for: key
        )
        #expect(
            map.displayName(for: key) == "Recognized",
            "a later textual guess must not undo a voice match"
        )

        map.assign("Bryn", to: key)
        map.applySuggestion(
            SpeakerAssignment(displayName: "Someone else", origin: .voiceProfile), for: key
        )
        #expect(map.displayName(for: key) == "Bryn", "a person's answer is final")

        var mine = SpeakerMap.withLocalUser(named: "Marlow")
        mine.applySuggestion(
            SpeakerAssignment(displayName: "Not me", origin: .voiceProfile),
            for: SpeakerLabel.localUser
        )
        #expect(
            mine.displayName(for: SpeakerLabel.localUser) == "Marlow",
            "the microphone track is not a guess"
        )
    }

    @Test("one account names one person on every key it holds")
    func oneAccountNamesOnePersonOnEveryKeyItHolds() async throws {
        // The people bank is the truth and a platform handle points at
        // it. Measured on a Slack huddle recorded on 3 September 2026,
        // the pointer reached exactly one key: `sensor_U0619AZFDT6`
        // read "Bryn C" from the bank while four cluster keys carrying
        // the same account read Slack's roster string "Bryn Callister"
        // with no identity at all. One person, two names, one meeting.
        //
        // The keys with no identity are the worse half. `refreshName`
        // follows the identity, so renaming that person in People never
        // reached them, and the picker could not offer the person the
        // cluster already belonged to.
        var map = SpeakerMap()
        let roster = SpeakerAssignment(
            displayName: "Bryn Callister", origin: .sensor,
            participantID: "U0619AZFDT6",
            provenance: SpeakerProvenance(source: .sensor)
        )
        map.applySuggestion(roster, for: "remote-001_speaker_02")
        map.applySuggestion(roster, for: "remote-002_speaker_03")
        map.applySuggestion(
            SpeakerAssignment(
                displayName: "Rowan Ashby", origin: .sensor,
                participantID: "U0B17GB9VPA"
            ),
            for: "remote-001_speaker_01"
        )
        map.assign("Someone else", to: "remote-001_speaker_09", participantID: "U0619AZFDT6")

        let bound = SpeakerAssignment(
            displayName: "Bryn C", origin: .sensor,
            participantID: "U0619AZFDT6", identityID: IdentityID(2),
            provenance: SpeakerProvenance(
                source: .sensor, identityID: IdentityID(2), humanVerified: true
            )
        )
        map.applySuggestion(bound, toParticipant: "U0619AZFDT6")

        #expect(map.displayName(for: "remote-001_speaker_02") == "Bryn C")
        #expect(map.displayName(for: "remote-002_speaker_03") == "Bryn C")
        #expect(
            map.entries["remote-002_speaker_03"]?.identityID == IdentityID(2),
            "and the key now knows who it belongs to, so a rename reaches it"
        )
        #expect(
            map.displayName(for: "remote-001_speaker_01") == "Rowan Ashby",
            "another account is untouched"
        )
        #expect(
            map.displayName(for: "remote-001_speaker_09") == "Someone else",
            "and a name a person typed is still theirs"
        )
    }

    @Test("a stored icon ligature is dropped when the meeting is rebuilt")
    func aStoredIconLigatureIsDroppedWhenTheMeetingIsRebuilt() async throws {
        // The map on disk still holds what the extension sent before it
        // was fixed, and `sensors.raw.json` is immutable, so nothing
        // else takes these names back out: applying sensor names only
        // ever adds. Rebuilding a Meet recording from 3 September 2026
        // would otherwise keep showing four people as `keep_outline`.
        var map = SpeakerMap()
        map.applySuggestion(
            SpeakerAssignment(
                displayName: "keep_outline", origin: .sensor,
                participantID: "spaces/x/devices/406",
                provenance: SpeakerProvenance(source: .sensor)
            ),
            for: "remote-001_speaker_01"
        )
        map.applySuggestion(
            SpeakerAssignment(
                displayName: "frame_person", origin: .sensor,
                provenance: SpeakerProvenance(source: .sensor)
            ),
            for: SpeakerLabel.sensor(participantID: "spaces/x/devices/411")
        )
        map.applySuggestion(
            SpeakerAssignment(displayName: "Ada Lovelace", origin: .sensor),
            for: "remote-001_speaker_02"
        )
        map.assign("keep_outline", to: "remote-001_speaker_03")

        #expect(map.dropIconNamedSensorEntries() == 2)
        #expect(map.displayName(for: "remote-001_speaker_01") == nil)
        #expect(
            map.displayName(for: SpeakerLabel.sensor(participantID: "spaces/x/devices/411")) == nil
        )
        #expect(
            map.displayName(for: "remote-001_speaker_02") == "Ada Lovelace",
            "a real name from the same source is untouched"
        )
        #expect(
            map.displayName(for: "remote-001_speaker_03") == "keep_outline",
            "a name a person typed is theirs, however odd it looks"
        )
    }

    @Test("renaming an identity updates its cached name everywhere in one meeting")
    func renamingAnIdentityUpdatesItsCachedNameEverywhereInOneMeeting() async throws {
        var map = SpeakerMap()
        let identity = IdentityID(17)
        map.assign(
            SpeakerAssignment(
                displayName: "Anonymous #17", origin: .anonymousVoice, identityID: identity
            ),
            to: "remote-001_speaker_00"
        )
        let line = Utterance(
            id: "u1", start: 0, end: 4, track: .remote, rawSpeakerLabel: nil,
            speakerKey: "remote-001_speaker_01", text: "x", chunkID: "c", model: "m"
        )
        map.overrideUtterance(
            line,
            with: SpeakerAssignment(
                displayName: "Anonymous #17", origin: .human, identityID: identity
            ),
            at: Date()
        )
        #expect(map.referencedIdentities == [identity])

        let renamed = map.refreshName(of: identity, to: "Talia Brightwood")
        #expect(renamed)
        #expect(map.displayName(for: "remote-001_speaker_00") == "Talia Brightwood")
        #expect(map.resolvedName(for: line, numbers: SpeakerNumbers()) == "Talia Brightwood")
        let unknown = map.refreshName(of: IdentityID(99), to: "Nobody")
        #expect(!unknown, "an identity this meeting never saw changes nothing")
    }

    @Test("renaming a person reaches the meetings that saw the merged one")
    func renamingAPersonReachesTheMeetingsThatSawTheMergedOne() async throws {
        let (store, storeRoot) = try SpeakerFixtures.makeStore()
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let ann = try await store.createPerson(name: "Ann")
        let bob = try await store.createPerson(name: "Bob")
        for (identity, meeting) in [(ann, "m1"), (bob, "m2")] {
            try await store.recordOccurrence(
                meetingID: meeting, clusterID: "remote-001_speaker_00", track: .remote,
                speechSeconds: 120, embedding: nil, model: nil, resolution: nil,
                identityID: identity.id, source: .human,
                humanVerified: true, wasExpectedParticipant: false
            )
        }
        try await store.merge(ann.id, into: bob.id)

        // The meeting keeps the link it was written with, so a rename
        // of the survivor has to reach the merged identifier too.
        let family = try await store.family(of: bob.id)
        #expect(family.contains(ann.id), "the family carries what was merged in")

        var map = SpeakerMap()
        map.assign("Bob", to: "remote-001_speaker_00", identityID: ann.id)
        _ = try await store.rename(bob.id, to: "Bob Trask")
        let current = try await store.current(bob.id)

        var changed = false
        for member in family
        where map.refreshName(of: member, to: current?.resolvedName ?? "") {
            changed = true
        }
        #expect(changed, "the entry written under the merged id is found")
        #expect(map.displayName(for: "remote-001_speaker_00") == "Bob Trask")
    }

    @Test("a speaker map written before line corrections existed still loads")
    func aSpeakerMapWrittenBeforeLineCorrectionsExistedStillLoads() async throws {
        let legacy = """
            {"version":1,"entries":{"local":{"displayName":"Marlow","origin":"deterministic"}}}
            """
        let map = try JSONDecoder().decode(SpeakerMap.self, from: Data(legacy.utf8))
        #expect(map.entries.count == 1)
        #expect(map.displayName(for: SpeakerLabel.localUser) == "Marlow")
        #expect(map.utteranceOverrides.isEmpty)
    }

    @Test("correcting one line leaves an overlapping neighbour alone")
    func correctingOneLineLeavesAnOverlappingNeighbourAlone() async throws {
        // Chunks overlap by eight seconds and near-duplicate text
        // survives when it is not similar enough to drop, so two
        // utterances on one track routinely share a moment.
        func line(
            _ id: String, _ start: Double, _ end: Double, _ text: String, chunk: String
        ) -> Utterance {
            Utterance(
                id: id, start: start, end: end, track: .remote, rawSpeakerLabel: nil,
                speakerKey: "remote-001_speaker_00", text: text, chunkID: chunk, model: "m"
            )
        }
        // The tail of one chunk and the fuller version from the next.
        let tail = line("u1", 1_130, 1_134, "so I think we should", chunk: "chunk_000")
        let full = line(
            "u2", 1_130, 1_138, "so I think we should ship it on friday",
            chunk: "chunk_001"
        )

        var map = SpeakerMap()
        map.overrideUtterance(
            full,
            with: SpeakerAssignment(displayName: "Bryn", origin: .human),
            at: Date()
        )
        #expect(map.resolvedName(for: full, numbers: SpeakerNumbers()) == "Bryn")
        #expect(
            map.resolvedName(for: tail, numbers: SpeakerNumbers()) != "Bryn",
            "a line the user never touched keeps its own speaker"
        )

        // And correcting the shorter line does not delete the longer
        // one's correction.
        map.overrideUtterance(
            tail,
            with: SpeakerAssignment(displayName: "Dara", origin: .human),
            at: Date()
        )
        #expect(map.resolvedName(for: tail, numbers: SpeakerNumbers()) == "Dara")
        #expect(map.resolvedName(for: full, numbers: SpeakerNumbers()) == "Bryn")
    }

    @Test("a correction survives the line being split in two")
    func aCorrectionSurvivesTheLineBeingSplitInTwo() async throws {
        func line(_ id: String, _ start: Double, _ end: Double) -> Utterance {
            Utterance(
                id: id, start: start, end: end, track: .remote, rawSpeakerLabel: nil,
                speakerKey: "remote-001_speaker_00", text: "x", chunkID: "c", model: "m"
            )
        }
        var map = SpeakerMap()
        map.overrideUtterance(
            line("u1", 10, 20),
            with: SpeakerAssignment(displayName: "Bryn", origin: .human),
            at: Date()
        )
        // Re-assembly splits the turn where the speaker changed.
        #expect(map.resolvedName(for: line("u1", 10, 15), numbers: SpeakerNumbers()) == "Bryn")
        #expect(map.resolvedName(for: line("u2", 15, 20), numbers: SpeakerNumbers()) == "Bryn")
    }

    @Test("words no interval claimed are not filed under a real cluster")
    func wordsNoIntervalClaimedAreNotFiledUnderARealCluster() async throws {
        let raw = RawTranscript(chunks: [
            RawTranscriptChunk(
                id: "remote_full", track: .remote, timelineOffset: 0, durationSeconds: 10,
                model: "whisper", responseFormat: "verbose_json",
                segments: [
                    RawTranscriptSegment(
                        start: 0, end: 6, text: "yeah we ship friday", speaker: nil,
                        words: [
                            // Dropped by the diarizer: 0.8s before the first interval.
                            RawTranscriptWord(start: 0.0, end: 0.2, text: " yeah"),
                            RawTranscriptWord(start: 1.2, end: 1.6, text: " we"),
                            RawTranscriptWord(start: 1.7, end: 2.1, text: " ship"),
                            RawTranscriptWord(start: 2.2, end: 2.8, text: " friday"),
                        ]
                    )
                ]
            )
        ])
        var diarization = RawDiarization()
        diarization.setActive(
            DiarizationRun(
                id: "remote-001", track: .remote, backend: "fluidaudio",
                producedAt: Date(), timelineOffset: 0, configuration: [:],
                clusters: [DiarizationCluster(id: "remote-001_speaker_00", speechSeconds: 5)],
                intervals: [
                    DiarizationInterval(
                        start: 1.0, end: 6.0, clusterID: "remote-001_speaker_00"
                    )
                ]
            ))

        let transcript = TranscriptAssembler().assemble(
            raw: raw, diarization: diarization,
            micTrackIsLocalUser: true, generatedAt: Date()
        )
        let keys = Set(transcript.speakerKeys)
        for key in keys where key != SpeakerLabel.localUser {
            #expect(
                !(key.hasSuffix("_speaker_00") && !key.hasPrefix("remote-001")),
                "no key outside the run may render as one of its clusters: \(key)"
            )
        }
        if let stray = keys.first(where: { $0.hasSuffix(SpeakerLabel.unattributed) }) {
            #expect(SpeakerMap.fallbackName(for: stray, numbers: SpeakerNumbers()) == "Unattributed")
        }
    }
}
