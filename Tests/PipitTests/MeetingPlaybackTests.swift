import AVFoundation
import Foundation
import PipitUI
import Testing

@MainActor
@Suite("MeetingPlayback")
struct MeetingPlaybackTests {
    @Test("seeking to the end stops instead of restarting the final recording")
    func seekingToEndStops() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("recording.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) { samples[index] = 0 }
        do {
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            try file.write(from: buffer)
        }
        let playback = MeetingPlaybackModel()
        defer { playback.stop() }
        playback.update(recordings: [.init(id: "recording", audio: audio, timelineOffset: 0)], lines: [])
        playback.play()
        #expect(playback.isPlaying)

        playback.skip(by: 15)

        #expect(!playback.isPlaying)
        #expect(playback.position == playback.timeline.duration)
    }

    @Test("playback carries on when the meeting's folder is renamed under it")
    func playbackSurvivesAFolderRename() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = root.appendingPathComponent("Meeting (Dec 17, 2:00 PM)", isDirectory: true)
        let after = root.appendingPathComponent("Weekly sync (Dec 17, 2:00 PM)", isDirectory: true)
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 72_000))
        buffer.frameLength = buffer.frameCapacity
        do {
            let file = try AVAudioFile(
                forWriting: before.appendingPathComponent("recording.wav"), settings: format.settings)
            try file.write(from: buffer)
        }
        let playback = MeetingPlaybackModel()
        defer { playback.stop() }
        playback.update(
            recordings: [
                .init(id: "recording", audio: before.appendingPathComponent("recording.wav"), timelineOffset: 0)
            ],
            lines: [])
        playback.play()
        #expect(playback.isPlaying)

        try FileManager.default.moveItem(at: before, to: after)
        // A read that took its paths before the move and finishes after it.
        playback.update(
            recordings: [
                .init(id: "recording", audio: before.appendingPathComponent("recording.wav"), timelineOffset: 0)
            ],
            lines: [])
        #expect(playback.isPlaying, "a read from before the rename does not stop the recording")
        #expect(abs(playback.timeline.duration - 3) < 0.01, "and the recording is still on the timeline")

        playback.update(
            recordings: [
                .init(id: "recording", audio: after.appendingPathComponent("recording.wav"), timelineOffset: 0)
            ],
            lines: [])

        #expect(playback.isPlaying, "the rename does not stop the recording")
        #expect(
            playback.timeline.parts.first?.audio.deletingLastPathComponent().lastPathComponent
                == after.lastPathComponent)
    }

    @Test("playback carries on when a folder holding two recordings is renamed under it")
    func playbackSurvivesARenameOfTwoRecordings() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = root.appendingPathComponent("Call", isDirectory: true)
        let after = root.appendingPathComponent("Weekly sync", isDirectory: true)
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        for name in ["one.wav", "two.wav"] {
            let file = try AVAudioFile(forWriting: before.appendingPathComponent(name), settings: format.settings)
            try file.write(from: buffer)
        }
        func recordings(in folder: URL) -> [MeetingPlaybackModel.Recording] {
            [
                .init(id: "one", audio: folder.appendingPathComponent("one.wav"), timelineOffset: 0),
                .init(id: "two", audio: folder.appendingPathComponent("two.wav"), timelineOffset: 10),
            ]
        }
        let playback = MeetingPlaybackModel()
        defer { playback.stop() }
        playback.update(recordings: recordings(in: before), lines: [])
        playback.play()
        #expect(playback.isPlaying)

        try FileManager.default.moveItem(at: before, to: after)
        playback.update(recordings: recordings(in: before), lines: [])
        #expect(playback.isPlaying, "a read from before the rename does not stop the recording")
        #expect(playback.timeline.parts.count == 2, "and both recordings stay on the timeline")
        playback.update(recordings: recordings(in: after), lines: [])

        #expect(playback.isPlaying)
        #expect(abs(playback.timeline.duration - 4) < 0.01)
    }

    @Test("a recording removed while nothing plays it leaves the timeline")
    func aRemovedRecordingLeaves() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("recording.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = buffer.frameCapacity
        do {
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            try file.write(from: buffer)
        }
        let playback = MeetingPlaybackModel()
        let recordings = [MeetingPlaybackModel.Recording(id: "recording", audio: audio, timelineOffset: 0)]
        playback.update(recordings: recordings, lines: [])
        #expect(playback.hasAudio)

        try FileManager.default.removeItem(at: audio)
        playback.update(recordings: recordings, lines: [])

        #expect(!playback.hasAudio, "a file nothing has open that is gone is gone")
    }

    @Test("a recording replaced by a shorter one at the same path is read again")
    func aReplacedRecordingIsReadAgain() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("recording.wav")
        func write(seconds: Double) throws {
            try? FileManager.default.removeItem(at: audio)
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
            let frames = AVAudioFrameCount(seconds * 24_000)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            try file.write(from: buffer)
        }
        let playback = MeetingPlaybackModel()
        defer { playback.stop() }
        let recordings = [MeetingPlaybackModel.Recording(id: "recording", audio: audio, timelineOffset: 0)]

        try write(seconds: 2)
        playback.update(recordings: recordings, lines: [])
        #expect(abs(playback.timeline.duration - 2) < 0.01)

        try write(seconds: 0.5)
        playback.update(recordings: recordings, lines: [])
        #expect(abs(playback.timeline.duration - 0.5) < 0.01, "got \(playback.timeline.duration)")
    }
}
