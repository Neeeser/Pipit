import AVFoundation
import Foundation
import PipitCore
import PipitServices
import Testing

@testable import PipitAudio

/// Real audio through the real writers and readers. These use AVFoundation but no
/// audio hardware, so they run anywhere.
@Suite("Audio")
struct AudioTests {
    /// A buffer in the shape a multi-channel built-in microphone delivers: more
    /// than two channels, discrete, with no surround layout to mix down from.
    ///
    /// `toneChannel` puts the tone on one channel and leaves the rest at zero,
    /// which is the shape that made channel 0 the wrong channel to keep.
    private static func makeDiscreteTone(
        seconds: Double, sampleRate: Double, channels: UInt32,
        frequency: Double = 440, amplitude: Float = 0.5, toneChannel: Int? = nil
    ) -> AVAudioPCMBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | channels
        let format = AVAudioFormat(
            streamDescription: &description,
            channelLayout: AVAudioChannelLayout(layout: &layout)
        )!
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData!
        for frame in 0..<Int(frames) {
            let value = amplitude * Float(sin(2 * Double.pi * frequency * Double(frame) / sampleRate))
            for channel in 0..<Int(channels) {
                data[channel][frame] = toneChannel == nil || toneChannel == channel ? value : 0
            }
        }
        return buffer
    }

    @Test("decoding block by block gives the whole-file samples and can stop early")
    func decodingBlockByBlockGivesTheWholeFileSamples() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // 48 kHz, so the samples pass through the resampler, and long enough
        // that the decoder hands over several blocks.
        let url = root.appendingPathComponent("tone.wav")
        let tone = Self.makeDiscreteTone(seconds: 10, sampleRate: 48_000, channels: 1)
        // Its own scope, so the writer closes and the file is complete before it is read.
        do {
            let file = try AVAudioFile(forWriting: url, settings: tone.format.settings)
            try file.write(from: tone)
        }

        let whole = try MonoAudioDecoder.loadMono16k(url)
        var blocks: [[Float]] = []
        try MonoAudioDecoder.forEachBlock(url) { block in
            blocks.append(block)
            return true
        }
        #expect(blocks.count > 1, "a ten-second file comes in more than one block")
        #expect(blocks.allSatisfy { !$0.isEmpty })
        let joined = blocks.flatMap { $0 }
        #expect(joined == whole)
        // Checked against the tone itself, since `loadMono16k` is built on the
        // block decoder: ten seconds at 16 kHz, at the tone's level.
        #expect(abs(joined.count - 160_000) <= 160, "\(joined.count) samples")
        let middle = joined[16_000..<144_000]
        let rms = (middle.reduce(0) { $0 + Double($1) * Double($1) } / Double(middle.count)).squareRoot()
        #expect(abs(rms - 0.5 / 2.0.squareRoot()) < 0.01, "rms \(rms)")

        var read = 0
        try MonoAudioDecoder.forEachBlock(url) { block in
            read += 1
            return false
        }
        #expect(read == 1, "returning false stops after the block that said so")
    }

    @Test("takes read minutes apart are judged as one reading")
    func takesReadMinutesApartAreJudgedAsOneReading() async throws {
        // Somebody read part of the script, was told they were short,
        // and read some more. The two files are one reading with a
        // pause in the middle, and what judges it has to see them that
        // way or the second take is measured on its own and is short
        // too.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

        func write(_ seconds: Double, to name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            let file = try AVAudioFile(
                forWriting: url, settings: format.settings,
                commonFormat: .pcmFormatFloat32, interleaved: false
            )
            try file.write(from: AudioFixtures.makeTone(seconds: seconds, sampleRate: 48_000))
            return url
        }

        let first = try write(2, to: "take-1.wav")
        let second = try write(3, to: "take-2.wav")
        let joined = root.appendingPathComponent("reading.wav")
        try AudioConcatenation.join([first, second], into: joined)

        let read = try AVAudioFile(forReading: joined)
        #expect(read.processingFormat.sampleRate == 48_000)
        let seconds = Double(read.length) / read.processingFormat.sampleRate
        #expect(abs(seconds - 5) < 0.01, "five seconds of reading, got \(seconds)")
    }

    @Test("takes recorded at different rates are refused rather than resampled")
    func takesRecordedAtDifferentRatesAreRefusedRatherThanResampled() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        func write(_ rate: Double, to name: String) throws -> URL {
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let url = root.appendingPathComponent(name)
            let file = try AVAudioFile(
                forWriting: url, settings: format.settings,
                commonFormat: .pcmFormatFloat32, interleaved: false
            )
            try file.write(from: AudioFixtures.makeTone(seconds: 1, sampleRate: rate))
            return url
        }

        // The input device changed between takes. Joining them anyway
        // would play one of them at the wrong speed, which is a voice
        // that is not this person's.
        let first = try write(48_000, to: "take-1.wav")
        let second = try write(16_000, to: "take-2.wav")
        do {
            try AudioConcatenation.join(
                [first, second], into: root.appendingPathComponent("reading.wav")
            )
            Issue.record("two rates cannot be one reading")
        } catch let error as AudioConcatenationError {
            #expect(error == .formatMismatch)
        }
    }

    @Test("the reading meter counts speech and ignores a quiet room")
    func theReadingMeterCountsSpeechAndIgnoresAQuietRoom() async throws {
        // The bar a reader watches. Elapsed time told a quick reader
        // they had done enough when they had not, so it counts audio
        // loud enough to be somebody talking instead.
        let speech = VoiceEnrollmentRecorder.speechSeconds(
            in: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000, amplitude: 0.4)
        )
        #expect(abs(speech - 0.5) < 0.001, "half a second of speech, got \(speech)")

        #expect(
            VoiceEnrollmentRecorder.speechSeconds(
                in: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000, amplitude: 0.001)
            ) == 0, "a room nobody is talking in fills no bar")
    }

    @Test("a three-channel microphone opens its first segment at three channels")
    func threeChannelMicrophoneOpensFirstSegmentAtThreeChannels() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = try #require(CaptureFormat.make(sampleRate: 48_000, channelCount: 3))
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest, format: format, segmentSeconds: 60
        )
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        writer.enqueueSynchronously(AudioBufferPacket(buffer: buffer, hostTime: 100))
        writer.finish(reason: "test")
        manifest.close()

        let segments = try ManifestReader.timeline(contentsOf: layout.manifest).segments(track: .mic)
        #expect(segments.count == 1, "one segment, got \(segments.count)")
        #expect(segments.first?.format.channelCount == 3)
        #expect(segments.first?.frameCount == 4_800)
        #expect(!segments.contains { $0.closeReason == "buffer_format_mismatch" })
    }

    @Test("a format change to the format the writer is already at opens no segment")
    func aFormatChangeToTheFormatTheWriterIsAlreadyAtOpensNoSegment() throws {
        // A buffer at a new rate rotates the segment itself. The coordinator
        // then reports the same change, and closing again left a short or
        // empty segment between two at one format.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let first = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let second = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest, format: first, segmentSeconds: 60
        )
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: second, frameCapacity: 4_410))
        buffer.frameLength = 4_410
        writer.enqueueSynchronously(AudioBufferPacket(buffer: buffer, hostTime: 100))
        writer.changeFormat(second, reason: "config_change")
        writer.finish(reason: "test")
        manifest.close()

        let segments = try ManifestReader.timeline(contentsOf: layout.manifest).segments(track: .mic)
        #expect(segments.count == 2, "the empty first segment and the 44.1 kHz one, got \(segments.count)")
        #expect(segments.last?.frameCount == 4_410)
    }

    @Test("an empty file is lost audio only when the manifest recorded frames in it")
    func anEmptyFileIsLostAudioOnlyWhenTheManifestRecordedFrames() {
        #expect(!TrackAudioReader.emptyFileLosesAudio(manifestFrameCount: 0))
        #expect(!TrackAudioReader.emptyFileLosesAudio(manifestFrameCount: nil))
        #expect(TrackAudioReader.emptyFileLosesAudio(manifestFrameCount: 4_800))
    }

    @Test("segments rotate, close cleanly and report per-segment duration")
    func segmentsRotateCloseCleanlyAndReportPerSegmentDuration() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments,
            withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest, format: format, segmentSeconds: 1
        )

        for index in 0..<5 {
            let packet = AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: Double(index) * 0.5
            )
            writer.enqueueSynchronously(packet)
        }
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(timeline.segments(track: .mic).count == 3, "1 s segments over 2.5 s of audio")
        #expect(
            abs((timeline.duration(track: .mic)) - (2.5)) <= 0.01,
            "expected 2.5 ± 0.01, got \(timeline.duration(track: .mic))"
        )
        for segment in timeline.segments(track: .mic) where segment.isClosed {
            let url = layout.segments.appendingPathComponent(segment.file)
            let info = try AudioFileInspector().inspect(url: url)
            #expect(
                info.frameCount == segment.frameCount ?? -1,
                "manifest disagrees with \(segment.file)"
            )
        }
    }

    @Test("audio lost to an engine rebuild is written as silence")
    func audioLostToAnEngineRebuildIsWrittenAsSilence() async throws {
        // Measured across 34 recordings on disk: 3750 rotation
        // boundaries lose a median of 11 microseconds, and the only
        // real losses are 9 engine rebuilds costing 1.01 to 3.47 s,
        // every one of them the microphone changing format underneath
        // capture.
        //
        // The frames are gone either way. What matters is that the file
        // still says how long the silence was, because everything above
        // reads a track's audio as one contiguous run: without this the
        // microphone ran 0.74 s ahead of the call audio for a whole
        // meeting, and every time downstream was measured against it.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 60
        )

        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 100
            ))
        // The engine tears down and rebuilds. Nothing arrives for
        // 1.13 s, then capture resumes.
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 101.6317
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(
            abs((timeline.duration(track: .mic)) - (2.1317)) <= 0.01,
            """
            expected 2.1317 ± 0.01, got \(timeline.duration(track: .mic)) — 1 s of audio \
            plus the 1.1317 s nobody recorded
            """
        )
        #expect(
            timeline.firstGapHostTime(track: .mic) == nil,
            "and the track now reads as the unbroken run it claims to be"
        )
    }

    @Test("a source that stalled across the pre-roll seam still has its silence written")
    func aSourceThatStalledAcrossThePreRollSeamStillHasItsSilenceWritten() async throws {
        // The seam between the last packet drained out of the pre-roll ring and
        // the first one written live. Both are handed over inside the lock that
        // flips the engine into recording, so a running source makes them
        // contiguous. A stalled one leaves a hole, and this used to discard it:
        // on 10 September 2026 that put the microphone 2.45 s ahead of the call
        // audio for 31 minutes and the echo canceller never locked on.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 60
        )

        // The ring's last packet.
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 100
            ))
        writer.breakContinuity()
        // The watchdog reports the microphone stalled, and live capture resumes
        // 2.45 s after the last frame the ring held.
        writer.resumeContinuity()
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 102.95
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(
            abs((timeline.duration(track: .mic)) - (3.45)) <= 0.01,
            """
            expected 3.45 ± 0.01, got \(timeline.duration(track: .mic)) — 1 s of audio \
            plus the 2.45 s the stall cost
            """
        )
        #expect(timeline.firstGapHostTime(track: .mic) == nil)
    }

    @Test("many short rebuilds do not pull a track ahead of the other")
    func manyShortRebuildsDoNotPullATrackAhead() async throws {
        // Rebuilding the call audio's tap leaves a hole of 41 to 61 ms, and
        // only holes of 50 ms or more were filled. One call rebuilt it 88
        // times, 54 of the holes left no trace, and the call audio ended 2.46 s
        // ahead of the microphone.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(at: layout.segments, withIntermediateDirectories: true)
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .remote, layout: layout, manifest: manifest, format: format, segmentSeconds: 60
        )
        let hole = 0.045
        var hostTime = 100.0
        for _ in 0..<20 {
            writer.enqueueSynchronously(
                AudioBufferPacket(
                    buffer: AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000), hostTime: hostTime
                ))
            hostTime += 0.1
            // The rebuild is reported before the old tap is torn down, so a
            // packet it had already captured can still arrive after the report.
            writer.resumeContinuity()
            writer.enqueueSynchronously(
                AudioBufferPacket(
                    buffer: AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000), hostTime: hostTime
                ))
            hostTime += 0.1 + hole
        }
        writer.finish(reason: "test")
        manifest.close()

        let recorded = try ManifestReader.timeline(contentsOf: layout.manifest).duration(track: .remote)
        let elapsed = hostTime - hole - 100
        #expect(abs(recorded - elapsed) <= 0.001, "recorded \(recorded) s of \(elapsed) s")
    }

    @Test("short losses with no rebuild behind them keep the track's length")
    func shortLossesWithNoRebuildKeepTheTracksLength() async throws {
        // One call lost 12 to 33 ms of its call audio 27 times with no rebuild
        // reported, and the track ended 0.46 s ahead of the microphone.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(at: layout.segments, withIntermediateDirectories: true)
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .remote, layout: layout, manifest: manifest, format: format, segmentSeconds: 60
        )
        var hostTime = 100.0
        var elapsed = 0.0
        for index in 0..<27 {
            for _ in 0..<3 {
                writer.enqueueSynchronously(
                    AudioBufferPacket(
                        buffer: AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000), hostTime: hostTime
                    ))
                hostTime += 0.1
            }
            elapsed = hostTime - 100
            hostTime += 0.012 + Double(index % 4) * 0.007
        }
        writer.finish(reason: "test")
        manifest.close()

        let recorded = try ManifestReader.timeline(contentsOf: layout.manifest).duration(track: .remote)
        #expect(abs(recorded - elapsed) <= 0.001, "recorded \(recorded) s of \(elapsed) s")
    }

    @Test("packet timing jitter is not written as silence")
    func packetTimingJitterIsNotWrittenAsSilence() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(at: layout.segments, withIntermediateDirectories: true)
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest, format: format, segmentSeconds: 60
        )
        for index in 0..<20 {
            writer.enqueueSynchronously(
                AudioBufferPacket(
                    buffer: AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000),
                    hostTime: 100 + Double(index) * 0.1 + (index.isMultiple(of: 2) ? 0 : 0.001)
                ))
        }
        writer.finish(reason: "test")
        manifest.close()
        let recorded = try ManifestReader.timeline(contentsOf: layout.manifest).duration(track: .mic)
        #expect(abs(recorded - 2) <= 0.0001, "recorded \(recorded) s")
    }

    @Test("one rebuild never pays for a whole reconnect wait")
    func oneRebuildNeverPaysForAWholeReconnectWait() async throws {
        // A source gone for the whole of a reconnect window leaves a hole as
        // long as the wait, and only a stall's worth of that is audio anybody
        // meant to record. The ceiling is what keeps a minute of waiting from
        // becoming a minute of silence in the file.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 600
        )

        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 100
            ))
        writer.breakContinuity()
        writer.resumeContinuity()
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 190
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(
            abs((timeline.duration(track: .mic)) - (1 + SegmentWriter.rebuildGapCeilingSeconds))
                <= 0.01,
            """
            expected \(1 + SegmentWriter.rebuildGapCeilingSeconds) ± 0.01, \
            got \(timeline.duration(track: .mic)) — the 90 s wait capped at a stall's worth
            """
        )
    }

    @Test("the rebuild ceiling applies to one packet and not to the rest of the track")
    func theRebuildCeilingAppliesToOnePacketAndNotToTheRestOfTheTrack() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 600
        )

        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 100
            ))
        writer.breakContinuity()
        writer.resumeContinuity()
        // Crosses the seam with no gap at all, which spends the ceiling.
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 100.5
            ))
        // A later engine rebuild costs 7 s, above the seam ceiling and below
        // the ordinary one, and is written whole.
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 108
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(
            abs((timeline.duration(track: .mic)) - (8.5)) <= 0.01,
            "expected 8.5 ± 0.01, got \(timeline.duration(track: .mic))"
        )
    }

    @Test("a restart reported after the seam is crossed pads nothing")
    func aRestartReportedAfterTheSeamIsCrossedPadsNothing() async throws {
        // A microphone can deliver again before its rebuild is reported. The
        // engine answers for that gap when it flushes the ring, and a gap it
        // left out stays out: the alternative is charging a later one with the
        // whole reconnect window that came before it.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 600
        )

        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 100
            ))
        writer.breakContinuity()
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 190
            ))
        writer.resumeContinuity()
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000), hostTime: 190.5
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(
            abs((timeline.duration(track: .mic)) - (1.5)) <= 0.01,
            "expected 1.5 ± 0.01, got \(timeline.duration(track: .mic))"
        )
    }

    @Test("an ordinary rotation writes no silence")
    func anOrdinaryRotationWritesNoSilence() async throws {
        // The fill has to stay off the path it does not belong on.
        // A rotation boundary costs microseconds, and padding those
        // would stretch every meeting a little.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 1
        )
        for index in 0..<5 {
            writer.enqueueSynchronously(
                AudioBufferPacket(
                    buffer: AudioFixtures.makeTone(seconds: 0.5, sampleRate: 48_000),
                    // A hair late every time, as a real clock is.
                    hostTime: Double(index) * 0.5 + Double(index) * 0.000_02
                ))
        }
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(
            abs((timeline.duration(track: .mic)) - (2.5)) <= 0.001,
            "expected 2.5 ± 0.001, got \(timeline.duration(track: .mic))"
        )
    }

    @Test("a mid-recording format change opens a new segment and is recorded")
    func aMidRecordingFormatChangeOpensANewSegmentAndIsRecorded() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments,
            withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let wideband = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let narrowband = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest, format: wideband, segmentSeconds: 60
        )

        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 2, sampleRate: 48_000), hostTime: 0
            ))
        // Bluetooth switches to the hands-free profile.
        writer.changeFormat(narrowband, reason: "config_change")
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 3, sampleRate: 16_000), hostTime: 2
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(timeline.segments(track: .mic).count == 2)
        #expect(timeline.formatChanges.count == 1)
        #expect(timeline.formatChanges[0].to.sampleRate == 16_000)
        #expect(
            abs((timeline.duration(track: .mic)) - (5.0)) <= 0.01,
            "expected 5.0 ± 0.01, got \(timeline.duration(track: .mic))"
        )
        // The naive formula would report 2 + 3*16000/48000 = 3 s.
        let totalFrames = timeline.segments(track: .mic).reduce(Int64(0)) { $0 + ($1.frameCount ?? 0) }
        #expect(
            abs((Double(totalFrames) / 48_000) - (3.0)) <= 0.01,
            "expected 3.0 ± 0.01, got \(Double(totalFrames) / 48_000)"
        )
    }

    @Test("the pre-roll ring stays bounded and keeps the newest audio")
    func thePreRollRingStaysBoundedAndKeepsTheNewestAudio() async throws {
        let ring = PreRollBuffer(capacitySeconds: 2)
        for index in 0..<40 {
            ring.append(
                AudioBufferPacket(
                    buffer: AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000), hostTime: Double(index) * 0.1
                ))
        }
        #expect(ring.bufferedSeconds <= 2.05, "buffered \(ring.bufferedSeconds)s")
        #expect(ring.bufferedSeconds >= 1.9)
        let drained = ring.drain()
        #expect(
            abs((drained.last?.hostTime ?? 0) - (3.9)) <= 0.001,
            "expected 3.9 ± 0.001, got \(drained.last?.hostTime ?? 0)"
        )
        #expect(ring.bufferedSeconds == 0)
        #expect(ring.drain().count == 0)
    }

    @Test("a track reads back across a sample-rate change at the right length")
    func aTrackReadsBackAcrossASampleRateChangeAtTheRightLength() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments,
            withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!,
            segmentSeconds: 60
        )
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 2, sampleRate: 48_000), hostTime: 0
            ))
        writer.changeFormat(
            AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!, reason: "bluetooth"
        )
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 2, sampleRate: 16_000), hostTime: 2
            ))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        let stream = TrackAudioStream(
            segments: timeline.segments(track: .mic),
            segmentsDirectory: layout.segments,
            targetFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        )
        var frames: Int64 = 0
        try stream.forEachBuffer { buffer, _ in
            frames += Int64(buffer.frameLength)
            return true
        }
        #expect(
            abs((Double(frames) / 16_000) - (4.0)) <= 0.15,
            "expected 4.0 ± 0.15, got \(Double(frames) / 16_000) — read back the whole track"
        )
    }

    @Test("an aggregate device's own stream is not mistaken for the tap")
    func anAggregateDeviceSOwnStreamIsNotMistakenForTheTap() async throws {
        // Measured on this machine: a stereo process tap arrives as
        // [8ch/16384B, 2ch/4096B], the output device's stream first and
        // the tap's second, both carrying 512 frames. Reading the first
        // stream's bytes as frames recorded eight seconds of audio for
        // every second of the meeting.
        let frames = 512
        let deviceChannels = 8
        let tapChannels = 2
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var deviceSamples = [Float](repeating: 0.9, count: frames * deviceChannels)
        var tapSamples = [Float](repeating: 0.25, count: frames * tapChannels)

        let result: AVAudioPCMBuffer? = deviceSamples.withUnsafeMutableBufferPointer { device in
            tapSamples.withUnsafeMutableBufferPointer { tap in
                let storage = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(storage.unsafeMutablePointer) }
                storage[0] = AudioBuffer(
                    mNumberChannels: UInt32(deviceChannels),
                    mDataByteSize: UInt32(frames * deviceChannels * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(device.baseAddress)
                )
                storage[1] = AudioBuffer(
                    mNumberChannels: UInt32(tapChannels),
                    mDataByteSize: UInt32(frames * tapChannels * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(tap.baseAddress)
                )
                return makeBuffer(
                    from: storage.unsafePointer, format: format, tapStreamIndex: nil
                ).buffer
            }
        }
        guard let buffer = result else {
            Issue.record("no buffer produced")
            return
        }
        #expect(
            Int(buffer.frameLength) == frames,
            "the frame count comes from the stream's own channels"
        )
        #expect(
            abs((Double(buffer.floatChannelData![0][0])) - (0.25)) <= 0.001,
            """
            expected 0.25 ± 0.001, got \(Double(buffer.floatChannelData![0][0])) — the audio \
            comes from the tap's stream, not the device's
            """
        )
    }

    @Test("tap stream is selected by index, not by channel count")
    func tapStreamIsSelectedByIndexNotByChannelCount() async throws {
        // Jump Desktop Audio and a stereo USB interface both publish a
        // two-channel input stream ahead of the tap. Matching on channel
        // count reads that device's silence and the far side of the call
        // is lost, so the tap is taken from the index the aggregate's
        // input stream count gives.
        let frames = 512
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var silent = [Float](repeating: 0, count: frames * 2)
        var tone = [Float](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            let sample = Float(sin(2 * Double.pi * 1_000 * Double(frame) / 48_000))
            tone[frame * 2] = sample
            tone[frame * 2 + 1] = sample
        }

        let result: AVAudioPCMBuffer? = silent.withUnsafeMutableBufferPointer { first in
            tone.withUnsafeMutableBufferPointer { second in
                let storage = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(storage.unsafeMutablePointer) }
                storage[0] = AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(first.baseAddress)
                )
                storage[1] = AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(second.baseAddress)
                )
                return makeBuffer(
                    from: storage.unsafePointer, format: format, tapStreamIndex: 1
                ).buffer
            }
        }
        guard let buffer = result else {
            Issue.record("no buffer produced")
            return
        }
        let samples = buffer.floatChannelData![0]
        var peak: Float = 0
        for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[frame])) }
        #expect(
            peak > 0.5,
            "the tap's stream carries the tone, and the first stereo stream is silent"
        )
    }

    @Test("an out-of-range tap index falls back to channel-count matching")
    func anOutOfRangeTapIndexFallsBackToChannelCountMatching() async throws {
        // A list that does not line up with the reported stream count
        // still has to produce audio, so the old match stays as a
        // fallback and the caller logs that it was used.
        let frames = 256
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var first = [Float](repeating: 0.4, count: frames * 2)
        var second = [Float](repeating: 0.9, count: frames * 2)

        let selection: TapStreamSelection = first.withUnsafeMutableBufferPointer { one in
            second.withUnsafeMutableBufferPointer { two in
                let storage = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(storage.unsafeMutablePointer) }
                storage[0] = AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(one.baseAddress)
                )
                storage[1] = AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(two.baseAddress)
                )
                return makeBuffer(
                    from: storage.unsafePointer, format: format, tapStreamIndex: 7
                )
            }
        }
        guard let buffer = selection.buffer else {
            Issue.record("no buffer produced")
            return
        }
        #expect(
            abs((Double(buffer.floatChannelData![0][0])) - (0.4)) <= 0.001,
            """
            expected 0.4 ± 0.001, got \(Double(buffer.floatChannelData![0][0])) — the first \
            stream matching the tap's channel count is read
            """
        )
        #expect(selection.usedFallback, "the fallback is reported to the caller")
    }

    @Test("a non-interleaved list is not reported as the fallback")
    func aNonInterleavedListIsNotReportedAsTheFallback() async throws {
        // One buffer per channel is what a non-interleaved source
        // delivers, and the tap index counts streams, so it never
        // addresses those buffers. Reporting the miss made a device
        // where nothing is wrong log that the index was unusable on
        // every bind.
        let frames = 128
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var left = [Float](repeating: 0.3, count: frames)
        var right = [Float](repeating: 0.6, count: frames)

        let selection: TapStreamSelection = left.withUnsafeMutableBufferPointer { one in
            right.withUnsafeMutableBufferPointer { two in
                let storage = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(storage.unsafeMutablePointer) }
                storage[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(one.baseAddress)
                )
                storage[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(two.baseAddress)
                )
                return makeBuffer(
                    from: storage.unsafePointer, format: format, tapStreamIndex: 1
                )
            }
        }
        guard let buffer = selection.buffer else {
            Issue.record("no buffer produced")
            return
        }
        #expect(
            abs((Double(buffer.floatChannelData![1][0])) - (0.6)) <= 0.001,
            "expected 0.6 ± 0.001, got \(Double(buffer.floatChannelData![1][0]))"
        )
        #expect(
            !(selection.usedFallback),
            "an index that cannot address per-channel buffers is not a fallback"
        )
    }

    @Test("a single interleaved stream keeps its frame count")
    func aSingleInterleavedStreamKeepsItsFrameCount() async throws {
        let frames = 256
        let channels = 2
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var samples = [Float](repeating: 0.5, count: frames * channels)
        let result: AVAudioPCMBuffer? = samples.withUnsafeMutableBufferPointer { pointer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels),
                    mDataByteSize: UInt32(frames * channels * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(pointer.baseAddress)
                )
            )
            return withUnsafePointer(to: &list) {
                makeBuffer(from: $0, format: format, tapStreamIndex: nil).buffer
            }
        }
        #expect(Int(result?.frameLength ?? 0) == frames)
    }

    @Test("a three-channel microphone is still audible when it is read back")
    func aThreeChannelMicrophoneIsStillAudibleWhenItIsReadBack() async throws {
        // The built-in microphone on this machine reports three channels.
        // A file with that many channels and no surround layout has no
        // mixdown matrix, and a converter left to itself returns silence,
        // so the recording exists at full duration and contains nothing.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments,
            withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let tone = Self.makeDiscreteTone(seconds: 2, sampleRate: 48_000, channels: 3)
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: tone.format, segmentSeconds: 60
        )
        writer.enqueueSynchronously(AudioBufferPacket(buffer: tone, hostTime: 0))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(timeline.segments(track: .mic).first?.format.channelCount == 3)

        let stream = TrackAudioStream(
            segments: timeline.segments(track: .mic),
            segmentsDirectory: layout.segments,
            targetFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        )
        var peak: Float = 0
        var frames: Int64 = 0
        try stream.forEachBuffer { buffer, _ in
            frames += Int64(buffer.frameLength)
            if let data = buffer.floatChannelData {
                for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[0][frame])) }
            }
            return true
        }
        #expect(
            abs((Double(frames) / 16_000) - (2.0)) <= 0.15,
            "expected 2.0 ± 0.15, got \(Double(frames) / 16_000) — the whole track reads back"
        )
        #expect(peak > 0.2, "the audio read back silent: peak \(peak)")
    }

    @Test("the loudest channel is the one read back, not channel 0")
    func theLoudestChannelIsTheOneReadBackNotChannel0() async throws {
        // The raw built-in microphone presents three channels and the
        // voice is not always on the first. On 2026-09-02 and
        // 2026-09-03 channel 0 of a three-channel track came out around
        // -47.8 dBFS at p99 against the usual -17 to -18 dBFS, about
        // 30 dB down, and that meeting transcribed badly end to end.
        for (channels, toneChannel) in [(UInt32(3), 2), (UInt32(9), 4)] {
            let root = try TestPaths.makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MeetingLayout(root: root)
            try FileManager.default.createDirectory(
                at: layout.segments, withIntermediateDirectories: true
            )
            let manifest = try ManifestWriter(url: layout.manifest)
            // -6 dBFS on one channel, digital silence on the rest.
            let tone = Self.makeDiscreteTone(
                seconds: 3, sampleRate: 48_000, channels: channels,
                amplitude: 0.5, toneChannel: toneChannel
            )
            let writer = SegmentWriter(
                track: .mic, layout: layout, manifest: manifest,
                format: tone.format, segmentSeconds: 60
            )
            writer.enqueueSynchronously(AudioBufferPacket(buffer: tone, hostTime: 0))
            writer.finish(reason: "test")
            manifest.close()

            let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
            #expect(timeline.segments(track: .mic).first?.format.channelCount == Int(channels))

            let stream = TrackAudioStream(
                segments: timeline.segments(track: .mic),
                segmentsDirectory: layout.segments,
                targetFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
            )
            var sumOfSquares: Double = 0
            var frames = 0
            try stream.forEachBuffer { buffer, _ in
                guard let data = buffer.floatChannelData else { return true }
                for frame in 0..<Int(buffer.frameLength) {
                    sumOfSquares += Double(data[0][frame] * data[0][frame])
                }
                frames += Int(buffer.frameLength)
                return true
            }
            let rms = frames > 0 ? (sumOfSquares / Double(frames)).squareRoot() : 0
            let dBFS = 20 * log10(max(rms, 1e-9))
            #expect(
                dBFS > -12,
                "channel \(toneChannel) of \(channels) read back at \(Int(dBFS)) dBFS"
            )
        }
    }

    @Test("a group that opens with silence still finds the later channel")
    func aGroupThatOpensWithSilenceStillFindsTheLaterChannel() async throws {
        // The scan measures every segment in the group, so a meeting whose
        // first half minute is silent on every channel still reads back the
        // channel carrying the voice. This was pinned the other way while the
        // scan looked at the group's first file alone, which left such a
        // meeting reading back silent.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let silence = Self.makeDiscreteTone(
            seconds: 31, sampleRate: 16_000, channels: 3, amplitude: 0
        )
        let tone = Self.makeDiscreteTone(
            seconds: 3, sampleRate: 16_000, channels: 3, amplitude: 0.5, toneChannel: 2
        )
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: silence.format, segmentSeconds: 30
        )
        writer.enqueueSynchronously(AudioBufferPacket(buffer: silence, hostTime: 0))
        writer.enqueueSynchronously(AudioBufferPacket(buffer: tone, hostTime: 31))
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        #expect(timeline.segments(track: .mic).count == 2, "the group has two segments")

        let stream = TrackAudioStream(
            segments: timeline.segments(track: .mic),
            segmentsDirectory: layout.segments,
            targetFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        )
        var peak: Float = 0
        try stream.forEachBuffer { buffer, _ in
            guard let data = buffer.floatChannelData else { return true }
            for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[0][frame])) }
            return true
        }
        #expect(peak > 0.1, "the channel carrying the later tone is kept, got peak \(peak)")
    }

    @Test("a chunk exports to an m4a small enough for the request limit")
    func aChunkExportsToAnM4aSmallEnoughForTheRequestLimit() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments,
            withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let writer = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest,
            format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!,
            segmentSeconds: 5
        )
        for index in 0..<6 {
            writer.enqueueSynchronously(
                AudioBufferPacket(
                    buffer: AudioFixtures.makeTone(seconds: 2, sampleRate: 48_000), hostTime: Double(index) * 2
                ))
        }
        writer.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        let destination = root.appendingPathComponent("chunk_001.m4a")
        let exporter = ChunkExporter()
        let written = try exporter.export(
            plan: ChunkPlan(index: 1, start: 2, end: 8, overlapEnd: 0),
            segments: timeline.segments(track: .mic),
            segmentsDirectory: layout.segments,
            to: destination
        )
        #expect(written > 0, "nothing was written")
        let info = try AudioFileInspector().inspect(url: destination)
        #expect(
            abs((info.seconds) - (6.0)) <= 0.35,
            "expected 6.0 ± 0.35, got \(info.seconds) — exported the requested span"
        )

        // 20 minutes at this bit rate has to stay well under 25 MiB.
        let bytesPerSecond = Double(info.byteCount) / max(info.seconds, 0.001)
        #expect(
            bytesPerSecond * 1_200 < 25 * 1_024 * 1_024,
            "a 20-minute chunk would be \(Int(bytesPerSecond * 1_200 / 1_048_576)) MiB"
        )
    }

    @Test("mixing aligns the two tracks by their first-frame host times")
    func mixingAlignsTheTwoTracksByTheirFirstFrameHostTimes() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments,
            withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

        let remoteWriter = SegmentWriter(
            track: .remote, layout: layout, manifest: manifest, format: format, segmentSeconds: 60
        )
        remoteWriter.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 4, sampleRate: 48_000, frequency: 220), hostTime: 100.0
            ))
        remoteWriter.finish(reason: "test")

        // The microphone starts a second later, exactly as it does in a real
        // session where the tap comes up first.
        let micWriter = SegmentWriter(
            track: .mic, layout: layout, manifest: manifest, format: format, segmentSeconds: 60
        )
        micWriter.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 3, sampleRate: 48_000, frequency: 440), hostTime: 101.0
            ))
        micWriter.finish(reason: "test")
        manifest.close()

        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)
        try AudioMixer().mix(
            mic: TrackAudioLocation(
                segments: timeline.segments(track: .mic), directory: layout.segments
            ),
            remote: TrackAudioLocation(
                segments: timeline.segments(track: .remote), directory: layout.segments
            ),
            to: layout.recordingAudio
        )
        let info = try AudioFileInspector().inspect(url: layout.recordingAudio)
        // Remote runs 0–4 s, mic is delayed to 1–4 s, so the mix is 4 s long.
        #expect(abs((info.seconds) - (4.0)) <= 0.1, "expected 4.0 ± 0.1, got \(info.seconds)")

        // The final name appears only once the mix is complete. It is
        // written incrementally, and the caller skips the mix when that
        // path already exists, so a quit part way through used to leave a
        // short but perfectly valid file that nothing would ever rebuild.
        let partial = layout.recordingAudio.deletingPathExtension()
            .appendingPathExtension("partial")
            .appendingPathExtension(layout.recordingAudio.pathExtension)
        #expect(
            !(FileManager.default.fileExists(atPath: partial.path)),
            "and the partial it was built under is gone"
        )
    }

    @Test("a mix that cannot finish leaves no file to be mistaken for one")
    func aMixThatCannotFinishLeavesNoFileToBeMistakenForOne() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MeetingLayout(root: root)
        try FileManager.default.createDirectory(
            at: layout.segments, withIntermediateDirectories: true
        )
        let manifest = try ManifestWriter(url: layout.manifest)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let writer = SegmentWriter(
            track: .remote, layout: layout, manifest: manifest,
            format: format, segmentSeconds: 60
        )
        writer.enqueueSynchronously(
            AudioBufferPacket(
                buffer: AudioFixtures.makeTone(seconds: 4, sampleRate: 48_000, frequency: 220),
                hostTime: 100.0
            ))
        writer.finish(reason: "test")
        manifest.close()
        let timeline = try ManifestReader.timeline(contentsOf: layout.manifest)

        // The manifest still names the segment; the audio is gone, which
        // is what a half-written archive looks like after a SIGKILL.
        for file in try FileManager.default.contentsOfDirectory(
            at: layout.segments, includingPropertiesForKeys: nil
        ) {
            try FileManager.default.removeItem(at: file)
        }
        try? AudioMixer().mix(
            mic: TrackAudioLocation(
                segments: timeline.segments(track: .mic), directory: layout.segments
            ),
            remote: TrackAudioLocation(
                segments: timeline.segments(track: .remote), directory: layout.segments
            ),
            to: layout.recordingAudio
        )
        #expect(
            !(FileManager.default.fileExists(atPath: layout.recordingAudio.path)),
            "nothing at the final path, rather than an empty file that reads as done"
        )
    }

    @Test("importing preserves the original and produces normal segments")
    func importingPreservesTheOriginalAndProducesNormalSegments() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("voice-memo.caf")
        let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let sourceFile = try AVAudioFile(
            forWriting: sourceURL,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        _ = sourceFormat
        try sourceFile.write(
            from: AudioFixtures.makeTone(seconds: 6, sampleRate: 44_100, channels: 2)
        )
        let originalBytes = try Data(contentsOf: sourceURL)

        let archive = root.appendingPathComponent("archive", isDirectory: true)
        let repository = MeetingRepository(root: archive)
        let now = Date(timeIntervalSince1970: 1_787_070_000)
        let created = try repository.createMeeting(
            source: .imported, provider: .unknown, startedAt: now, now: now
        )
        let result = try AudioImporter(segmentSeconds: 2).import(
            source: sourceURL, into: created.store, meetingID: created.metadata.id
        )

        #expect(
            abs((result.durationSeconds) - (6.0)) <= 0.1,
            "expected 6.0 ± 0.1, got \(result.durationSeconds)"
        )
        #expect(result.segmentCount == 3)
        #expect(result.originalFilename == "voice-memo.caf")

        let preserved = created.store.layout.originals.appendingPathComponent("voice-memo.caf")
        #expect(try Data(contentsOf: preserved) == originalBytes, "the original was modified")

        let timeline = try created.store.readTimeline()
        #expect(
            abs((timeline.duration(track: .mic)) - (6.0)) <= 0.1,
            "expected 6.0 ± 0.1, got \(timeline.duration(track: .mic))"
        )
        #expect(timeline.isComplete)
    }

    /// A CAF whose header promises six seconds of audio that is not there.
    ///
    /// A CAF keeps its frame count in the header, so a file cut short after the
    /// header opens, reads a few buffers and then fails. A truncated WAV does
    /// not. Its length is clamped to the bytes that are there.
    private static func writeTruncatedRecording(in root: URL) throws -> (url: URL, bytes: Data) {
        let sourceURL = root.appendingPathComponent("voice-memo.caf")
        do {
            let sourceFile = try AVAudioFile(
                forWriting: sourceURL,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            )
            try sourceFile.write(
                from: AudioFixtures.makeTone(seconds: 6, sampleRate: 44_100, channels: 1)
            )
        }
        let whole = try Data(contentsOf: sourceURL)
        let truncated = Data(whole.prefix(whole.count / 4))
        try truncated.write(to: sourceURL)
        return (sourceURL, truncated)
    }

    @Test("an import that stops on a read error throws and is not marked complete")
    func anImportThatStopsOnAReadErrorThrowsAndIsNotMarkedComplete() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (sourceURL, truncated) = try Self.writeTruncatedRecording(in: root)

        let archive = root.appendingPathComponent("archive", isDirectory: true)
        let repository = MeetingRepository(root: archive)
        let now = Date(timeIntervalSince1970: 1_787_070_000)
        let created = try repository.createMeeting(
            source: .imported, provider: .unknown, startedAt: now, now: now
        )

        #expect(throws: ProcessingError.audioUnreadable(path: "voice-memo.caf")) {
            try AudioImporter(segmentSeconds: 2).import(
                source: sourceURL, into: created.store, meetingID: created.metadata.id
            )
        }

        let manifest = try String(contentsOf: created.store.layout.manifest, encoding: .utf8)
        #expect(
            !manifest.contains("import_complete"),
            "an import that failed partway was recorded as complete"
        )
        #expect(manifest.contains("import_failed"))
        #expect(try Data(contentsOf: sourceURL) == Data(truncated), "the source was modified")
    }

    @Test("an import that fails is left failed rather than offered for recovery")
    @MainActor
    func anImportThatFailsIsLeftFailedRatherThanOfferedForRecovery() async throws {
        // The meeting directory is created before the audio is read, so an
        // import that throws leaves one behind in `recording`. Recovery adopts
        // a meeting in that state at the next launch and hands the user a
        // partial import as if it were an interrupted call.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (sourceURL, _) = try Self.writeTruncatedRecording(in: root)

        let runtime = RuntimeFixtures.makeRuntime(root: root)
        await #expect(throws: ProcessingError.audioUnreadable(path: "voice-memo.caf")) {
            _ = try await runtime.importRecording(from: sourceURL)
        }

        let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
        let summary = try #require(repository.listMeetings().first)
        let metadata = try MeetingStore(layout: MeetingLayout(root: summary.directory))
            .readMetadata()
        #expect(metadata.processing.state == .failed)
        #expect(metadata.processing.lastFailure?.message.isEmpty == false)

        let report = RecoveryScanner(
            repository: repository, inspector: AudioFileInspector()
        ).scan()
        #expect(report.recovered.isEmpty, "a failed import was recovered as an interrupted call")
        #expect(!report.unreadable.contains(metadata.id))
    }

    @Test("retrying a failed import is refused rather than completed")
    @MainActor
    func retryingAFailedImportIsRefusedRatherThanCompleted() async throws {
        // The import failed before any audio was written, so the stage it
        // failed at holds no work the pipeline can redo. Retrying walked past
        // it and finished the meeting on whatever fraction had been read.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (sourceURL, _) = try Self.writeTruncatedRecording(in: root)

        let runtime = RuntimeFixtures.makeRuntime(root: root)
        await #expect(throws: ProcessingError.audioUnreadable(path: "voice-memo.caf")) {
            _ = try await runtime.importRecording(from: sourceURL)
        }

        let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
        let summary = try #require(repository.listMeetings().first)
        let store = MeetingStore(layout: MeetingLayout(root: summary.directory))
        let meetingID = try store.readMetadata().id

        let pipeline = PipelineFixtures.makePipeline(
            repository: repository, backend: FakeAIBackend()
        )
        await #expect(throws: ProcessingError.self) {
            try await pipeline.retry(meetingID: meetingID)
        }
        let after = try store.readMetadata()
        #expect(after.processing.state == .failed)
    }

    @Test("a refused retry is written to the meeting the user is reading")
    @MainActor
    func aRefusedRetryIsWrittenToTheMeetingTheUserIsReading() async throws {
        // The refusal reaches the user only through the failure line under the
        // Retry button, so the message the pipeline threw has to land there.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (sourceURL, _) = try Self.writeTruncatedRecording(in: root)

        let runtime = RuntimeFixtures.makeRuntime(root: root)
        await #expect(throws: ProcessingError.audioUnreadable(path: "voice-memo.caf")) {
            _ = try await runtime.importRecording(from: sourceURL)
        }

        let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
        let summary = try #require(repository.listMeetings().first)
        let store = MeetingStore(layout: MeetingLayout(root: summary.directory))
        let meetingID = try store.readMetadata().id

        let refusal = ProcessingError.localProcessingFailed(
            reason: "The imported file could not be read to the end. Import it again.",
            retryable: false
        ).userMessage
        runtime.retryProcessing(meetingID: meetingID)
        for _ in 0..<200 where try store.readMetadata().processing.lastFailure?.message != refusal {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let after = try store.readMetadata()
        #expect(after.processing.lastFailure?.message == refusal)
        #expect(after.processing.state == .failed)
    }

    @Test("a failed import stays failed when the launch sweep resumes it")
    @MainActor
    func aFailedImportStaysFailedWhenTheLaunchSweepResumesIt() async throws {
        // Retry refuses this meeting, but the launch sweep hands every
        // unfinished meeting straight to `process`, which treats `finalizing`
        // as work already done and finished the import on a fraction of a file.
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (sourceURL, _) = try Self.writeTruncatedRecording(in: root)

        let runtime = RuntimeFixtures.makeRuntime(root: root)
        await #expect(throws: ProcessingError.audioUnreadable(path: "voice-memo.caf")) {
            _ = try await runtime.importRecording(from: sourceURL)
        }

        let repository = MeetingRepository(root: root.appendingPathComponent("Meetings"))
        let summary = try #require(repository.listMeetings().first)
        let store = MeetingStore(layout: MeetingLayout(root: summary.directory))

        let pipeline = PipelineFixtures.makePipeline(
            repository: repository, backend: FakeAIBackend()
        )
        await pipeline.resumeInterrupted()

        let after = try store.readMetadata()
        #expect(after.processing.state == .failed)
        #expect(after.processing.failedStage == .finalizing)
    }
}

@Suite("BufferLevel")
struct BufferLevelTests {
    @Test("a mono tone's mean square is half its amplitude squared")
    func aMonoTonesMeanSquare() async throws {
        let buffer = AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000, amplitude: 0.5)
        let value = try #require(BufferLevel.meanSquare(of: buffer))
        #expect(abs(value - 0.125) < 0.002)
    }

    @Test("speech on a later channel of a multi-channel microphone is heard")
    func speechOnALaterChannelIsHeard() async throws {
        // The built-in microphone is three channels, and an interface may put
        // the voice on any of them. Reading channel 0 alone called it quiet.
        let buffer = AudioFixtures.makeTone(
            seconds: 0.1, sampleRate: 48_000, channels: 3, amplitude: 0.5, toneChannel: 2
        )
        let value = try #require(BufferLevel.meanSquare(of: buffer))
        #expect(abs(value - 0.125) < 0.002)
    }

    @Test("an interleaved buffer is measured per channel, not as one mixed run")
    func anInterleavedBufferIsMeasuredPerChannel() async throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)
        )
        let frames = 4_800
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = AudioFixtures.makeToneSamples(
            count: frames, sampleRate: 48_000, frequency: 440, amplitude: 0.5
        )
        let data = try #require(buffer.floatChannelData)[0]
        for index in 0..<frames {
            data[index * 2] = 0
            data[index * 2 + 1] = samples[index]
        }
        let value = try #require(BufferLevel.meanSquare(of: buffer))
        #expect(abs(value - 0.125) < 0.002, "mixing both channels would read half: \(value)")
    }

    @Test("an empty buffer has no level")
    func anEmptyBufferHasNoLevel() async throws {
        let buffer = AudioFixtures.makeTone(seconds: 0.1, sampleRate: 48_000)
        buffer.frameLength = 0
        #expect(BufferLevel.meanSquare(of: buffer) == nil)
        #expect(BufferLevel.peak(of: buffer) == nil)
    }
}
