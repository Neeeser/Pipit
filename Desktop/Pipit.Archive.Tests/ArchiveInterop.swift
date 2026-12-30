import Foundation
import PipitCore

// The desktop tests supply a fresh, synthetic archive. Never open the user's archive.
guard CommandLine.arguments.count == 2 else { fatalError("Expected a test archive.") }
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
let meetings = repository.listMeetings()
guard meetings.count == 1, let meeting = meetings.first,
    let conversation = repository.logicalMeeting(id: meeting.id)
else { fatalError("The desktop meeting could not be read.") }

precondition(meeting.title == "Desktop test" && meeting.folderName == "Checks")
precondition(conversation.recordings.count == 2 && conversation.durationSeconds == 8)
for recording in conversation.recordings {
    let store = recording.store
    let timeline = try store.readTimeline()
    precondition(timeline.isComplete && timeline.duration == 4 && timeline.segments.count == 2)
    let metadata = try store.readMetadata()
    precondition(metadata.audioArchive?.mic?.frameCount == 64_000)
    precondition(metadata.audioArchive?.remote?.file == "system.wav")
    let raw = try store.readRawTranscript()
    precondition(raw.chunks.count == 2)
    let transcript = try store.readCanonicalTranscript()
    precondition(transcript?.utterances.count == 3)
    precondition(transcript?.utterances[1].words?.last?.text == "third.")
}
let original = conversation.primary.store
let speakers = try original.readSpeakerMap()
precondition(speakers.entries["remote_chunk_001_speaker_remote-1"]?.displayName == "Participant B")
precondition(original.readNotes() == "Desktop notes." && original.readSummary() == "Desktop summary.")
try original.updateMetadata { $0.titles.human = "Mac edit" }

let now = Date(timeIntervalSince1970: 1_750_000_000)
let result = try repository.createMeeting(
    source: .zoom, provider: .zoom, startedAt: now,
    titles: TitleCandidates(human: "Mac title", timestampFallback: "Time"),
    rawFiles: .separately(under: root.appendingPathComponent("TemporaryTracks")), now: now
)
let store = result.store
precondition(store.layout.appFolder == .hidden && store.layout.separateRawFiles != nil)
try store.updateMetadata {
    $0.processing = ProcessingStatus(state: .complete, updatedAt: now)
    $0.durationSeconds = 1
}
try store.writeNotes("Mac notes.")
let line = Utterance(
    id: "example", start: 0, end: 1, track: .remote, rawSpeakerLabel: "00",
    speakerKey: "remote_chunk_001_speaker_00", text: "Synthetic example.",
    chunkID: "remote_chunk_001", model: "synthetic"
)
try store.writeCanonicalTranscript(CanonicalTranscript(generatedAt: now, utterances: [line]))
var map = SpeakerMap()
map.assign(SpeakerAssignment(displayName: "Participant C", origin: .human), to: line.speakerKey)
try store.writeSpeakerMap(map)
