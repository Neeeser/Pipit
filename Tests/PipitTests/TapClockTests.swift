import CoreAudio
import Foundation
import PipitCore
import Testing

@testable import PipitAudio

@Suite("Call audio tap clock")
struct TapClockTests {
    @Test("buffers are labelled with the aggregate's rate, not the tap's reported format")
    func labelFollowsAggregate() {
        // A Bluetooth headset in its headset profile clocked the aggregate at
        // 16 kHz while the tap kept reporting 48 kHz.
        #expect(RemoteAudioSource.labelRate(aggregateNominalRate: 16_000, tapFormatRate: 48_000) == 16_000)
        #expect(RemoteAudioSource.labelRate(aggregateNominalRate: 44_100, tapFormatRate: 48_000) == 44_100)
        #expect(RemoteAudioSource.labelRate(aggregateNominalRate: 0, tapFormatRate: 48_000) == 48_000)
    }

    @Test("a tap-only aggregate is tried first and alternates after binds that never tick")
    func clockAlternates() {
        #expect(RemoteAudioSource.clock(afterBindsWithoutCallback: 0) == .tapOnly)
        #expect(RemoteAudioSource.clock(afterBindsWithoutCallback: 1) == .defaultOutput)
        #expect(RemoteAudioSource.clock(afterBindsWithoutCallback: 2) == .tapOnly)
    }

    @Test("the tap-only aggregate holds no output device and does not auto-start")
    func tapOnlyDescription() {
        let uuid = UUID()
        let description = RemoteAudioSource.aggregateDescription(
            tapUUID: uuid, clock: .tapOnly, outputUID: "speakers"
        )
        #expect(description[kAudioAggregateDeviceMainSubDeviceKey] == nil)
        #expect((description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])?.isEmpty == true)
        #expect(description[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)
        let taps = description[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        #expect(taps?.first?[kAudioSubTapUIDKey] as? String == uuid.uuidString)
    }

    @Test("the fallback aggregate is clocked by the default output")
    func outputClockedDescription() {
        let description = RemoteAudioSource.aggregateDescription(
            tapUUID: UUID(), clock: .defaultOutput, outputUID: "speakers"
        )
        #expect(description[kAudioAggregateDeviceMainSubDeviceKey] as? String == "speakers")
        let subDevices = description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
        #expect(subDevices?.first?[kAudioSubDeviceUIDKey] as? String == "speakers")
    }

    @Test("a bind's live flag stops delivery once ended")
    func liveFlag() {
        let flag = LiveFlag()
        #expect(flag.isLive)
        flag.end()
        #expect(!flag.isLive)
    }

    @Test("remote_bind keeps its clock and label rate through a round trip, and old lines still decode")
    func manifestRoundTrip() throws {
        let bind = ManifestEvent.RemoteBind(
            reason: "session_start", targets: [], bindCount: 1, streamCount: 1, tapStreamIndex: 0,
            clock: TapClock.tapOnly.rawValue, sampleRate: 48_000
        )
        let data = try JSONEncoder().encode(bind)
        let decoded = try JSONDecoder().decode(ManifestEvent.RemoteBind.self, from: data)
        #expect(decoded == bind)
        let old = Data(#"{"reason":"session_start","targets":[],"bindCount":3}"#.utf8)
        let legacy = try JSONDecoder().decode(ManifestEvent.RemoteBind.self, from: old)
        #expect(legacy.clock == nil && legacy.sampleRate == nil)
    }
}
