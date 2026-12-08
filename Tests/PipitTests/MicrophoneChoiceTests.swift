import Foundation
import PipitCore
import Testing

@Suite("Microphone choice")
struct MicrophoneChoiceTests {
    // Devices as CoreAudio would describe them on different setups.
    static func device(
        _ uid: String, _ transport: InputTransport, inUse: Bool = false, channels: Int = 1,
        containsCostly: Bool = false
    ) -> InputDeviceState {
        InputDeviceState(
            uid: uid, transport: transport, containsCostlyInput: containsCostly, isInUseByOthers: inUse,
            inputChannelCount: channels
        )
    }
    static let builtIn = device("built-in", .builtIn)
    static let builtInInUse = device("built-in", .builtIn, inUse: true)
    static let usbMic = device("usb-mic", .usb)
    static let usbMicInUse = device("usb-mic", .usb, inUse: true)
    static let interface = device("interface", .usb, channels: 8)
    static let headset = device("headset", .bluetooth)
    static let headsetInUse = device("headset", .bluetooth, inUse: true)
    static let leHeadset = device("le-headset", .bluetoothLE)
    static let phone = device("phone", .continuityWireless)
    static let phoneUnknown = device("phone-unknown", .unknown)
    static let virtualMic = device("virtual", .virtual, channels: 2)
    static let headsetAggregate = device("aggregate", .aggregate, channels: 2, containsCostly: true)
    static let outputOnly = device("display", .hdmi, channels: 0)

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let input: MicrophoneChoiceInput
        let expected: MicrophoneChoice
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(
            name: "built-in mic is the default",
            input: .init(defaultUID: "built-in", devices: [builtIn], isRecording: true),
            expected: .device(uid: "built-in", reason: .systemDefault)
        ),
        Case(
            name: "USB mic is the default, built-in also present",
            input: .init(defaultUID: "usb-mic", devices: [builtIn, usbMic], isRecording: true),
            expected: .device(uid: "usb-mic", reason: .systemDefault)
        ),
        Case(
            name: "multichannel interface is the default and is used whole",
            input: .init(defaultUID: "interface", devices: [builtIn, interface], isRecording: true),
            expected: .device(uid: "interface", reason: .systemDefault)
        ),
        Case(
            name: "headset is the default but nobody has its mic open: record the built-in mic",
            input: .init(defaultUID: "headset", devices: [builtIn, headset], isRecording: true),
            expected: .device(uid: "built-in", reason: .avoidOpeningHeadset)
        ),
        Case(
            name: "headset is the default, the meeting app has a USB mic open: prefer it over built-in",
            input: .init(defaultUID: "headset", devices: [builtIn, usbMicInUse, headset], isRecording: true),
            expected: .device(uid: "usb-mic", reason: .avoidOpeningHeadset)
        ),
        Case(
            name: "headset is the default and another app has opened it: record the headset",
            input: .init(defaultUID: "headset", devices: [builtIn, headsetInUse], isRecording: true),
            expected: .device(uid: "headset", reason: .systemDefault)
        ),
        Case(
            name: "Pipit already records the headset: keep it",
            input: .init(defaultUID: "headset", devices: [builtIn, headset], currentUID: "headset", isRecording: true),
            expected: .device(uid: "headset", reason: .systemDefault)
        ),
        Case(
            name: "Bluetooth LE headset is costly too",
            input: .init(defaultUID: "le-headset", devices: [builtIn, leHeadset], isRecording: true),
            expected: .device(uid: "built-in", reason: .avoidOpeningHeadset)
        ),
        Case(
            name: "an aggregate containing a headset is costly too",
            input: .init(defaultUID: "aggregate", devices: [builtIn, headsetAggregate], isRecording: true),
            expected: .device(uid: "built-in", reason: .avoidOpeningHeadset)
        ),
        Case(
            name: "desktop Mac with only a headset, recording: open it, a voice beats none",
            input: .init(defaultUID: "headset", devices: [headset], isRecording: true),
            expected: .device(uid: "headset", reason: .systemDefault)
        ),
        Case(
            name: "desktop Mac with only a headset, still armed: open nothing yet",
            input: .init(defaultUID: "headset", devices: [headset], isRecording: false),
            expected: .none(reason: .waitingToOpenHeadset)
        ),
        Case(
            name: "fallback never picks a virtual or Continuity mic",
            input: .init(defaultUID: "headset", devices: [virtualMic, phoneUnknown, headset], isRecording: true),
            expected: .device(uid: "headset", reason: .systemDefault)
        ),
        Case(
            name: "a virtual mic the person made the default is used as chosen",
            input: .init(defaultUID: "virtual", devices: [builtIn, virtualMic], isRecording: true),
            expected: .device(uid: "virtual", reason: .systemDefault)
        ),
        Case(
            name: "a Continuity mic the person made the default is costly but used once recording if nothing else",
            input: .init(defaultUID: "phone", devices: [phone], isRecording: true),
            expected: .device(uid: "phone", reason: .systemDefault)
        ),
        Case(
            name: "the default delivered only zeros (lid closed): next physical mic",
            input: .init(
                defaultUID: "built-in", devices: [builtIn, usbMic], excludedUIDs: ["built-in"], isRecording: true),
            expected: .device(uid: "usb-mic", reason: .defaultSilent)
        ),
        Case(
            name: "the default delivered only zeros and nothing else exists: keep the default",
            input: .init(defaultUID: "built-in", devices: [builtIn], excludedUIDs: ["built-in"], isRecording: true),
            expected: .device(uid: "built-in", reason: .systemDefault)
        ),
        Case(
            name: "the meeting app's mic wins over the default",
            input: .init(
                defaultUID: "built-in", devices: [builtIn, headsetInUse], meetingAppUID: "headset", isRecording: true),
            expected: .device(uid: "headset", reason: .meetingApp)
        ),
        Case(
            name: "a meeting app device that is not an input is ignored",
            input: .init(
                defaultUID: "built-in", devices: [builtIn, outputOnly], meetingAppUID: "display", isRecording: true),
            expected: .device(uid: "built-in", reason: .systemDefault)
        ),
        Case(
            name: "no default device: first physical mic",
            input: .init(defaultUID: nil, devices: [virtualMic, usbMic], isRecording: true),
            expected: .device(uid: "usb-mic", reason: .defaultSilent)
        ),
        Case(
            name: "no default device and only a virtual input: open nothing rather than a loopback",
            input: .init(defaultUID: nil, devices: [virtualMic], isRecording: true),
            expected: .none(reason: .noInputDevice)
        ),
        Case(
            name: "the meeting app lets go of its USB mic while muted: keep recording it",
            input: .init(
                defaultUID: "built-in", devices: [builtIn, usbMic], currentUID: "usb-mic",
                currentReason: .meetingApp, isRecording: true
            ),
            expected: .device(uid: "usb-mic", reason: .meetingApp)
        ),
        Case(
            name: "the meeting app lets go of a headset: release it so the headset can play at full quality",
            input: .init(
                defaultUID: "built-in", devices: [builtIn, headset], currentUID: "headset",
                currentReason: .meetingApp, isRecording: true
            ),
            expected: .device(uid: "built-in", reason: .systemDefault)
        ),
        Case(
            name: "no inputs at all",
            input: .init(defaultUID: nil, devices: [outputOnly], isRecording: true),
            expected: .none(reason: .noInputDevice)
        ),
        Case(
            name: "staying on the current fallback avoids a rebuild",
            input: .init(
                defaultUID: "headset", devices: [builtInInUse, usbMic, headset], currentUID: "usb-mic",
                isRecording: true
            ),
            expected: .device(uid: "usb-mic", reason: .avoidOpeningHeadset)
        ),
    ]

    @Test("chooses the microphone for each device setup", arguments: cases)
    func choose(_ testCase: Case) {
        #expect(MicrophoneChoice.choose(testCase.input) == testCase.expected)
    }

    @Test("transports map from CoreAudio codes")
    func transports() {
        func code(_ text: String) -> UInt32 { text.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } }
        #expect(InputTransport(coreAudioTransportType: code("blue")).isCostlyToOpenFirst)
        #expect(InputTransport(coreAudioTransportType: code("blea")).isCostlyToOpenFirst)
        #expect(InputTransport(coreAudioTransportType: code("ccwl")).isCostlyToOpenFirst)
        #expect(InputTransport(coreAudioTransportType: code("bltn")).isPhysical)
        #expect(InputTransport(coreAudioTransportType: code("usb ")).isPhysical)
        #expect(InputTransport(coreAudioTransportType: code("thun")).isPhysical)
        #expect(!InputTransport(coreAudioTransportType: code("virt")).isPhysical)
        #expect(InputTransport(coreAudioTransportType: 0) == .unknown)
        #expect(!InputTransport.unknown.isPhysical && !InputTransport.unknown.isCostlyToOpenFirst)
    }
}

@Suite("Meeting app microphone")
struct MeetingAppInputTests {
    static func recorder(_ bundle: String, pid: Int32, _ uids: [String]) -> InputRecorder {
        InputRecorder(
            target: RemoteAudioTarget(
                audioObjectID: UInt32(pid), processID: pid, bundleIdentifier: bundle, isRunningOutput: true),
            deviceUIDs: uids
        )
    }
    static let inputs: Set<String> = ["built-in", "headset-in", "usb-mic"]

    @Test("a browser helper recording from one mic names it")
    func browserHelper() {
        let uid = MeetingAppInput.resolve(
            recorders: [Self.recorder("com.google.Chrome.helper", pid: 10, ["headset-in"])],
            scope: .bundlePrefixes(["com.google.Chrome"]), ownProcessID: 1, inputUIDs: Self.inputs
        )
        #expect(uid == "headset-in")
    }

    @Test("another application's recording is ignored")
    func otherApplication() {
        let uid = MeetingAppInput.resolve(
            recorders: [Self.recorder("com.example.dictation", pid: 11, ["usb-mic"])],
            scope: .bundlePrefixes(["com.tinyspeck.slackmacgap"]), ownProcessID: 1, inputUIDs: Self.inputs
        )
        #expect(uid == nil)
    }

    @Test("an output device listed on the input side is dropped")
    func outputListedAsInput() {
        let uid = MeetingAppInput.resolve(
            recorders: [Self.recorder("us.zoom.xos", pid: 12, ["built-in", "speakers"])],
            scope: .bundlePrefixes(["us.zoom.xos"]), ownProcessID: 1, inputUIDs: Self.inputs
        )
        #expect(uid == "built-in")
    }

    @Test("two different mics is ambiguous and decides nothing")
    func ambiguous() {
        let uid = MeetingAppInput.resolve(
            recorders: [Self.recorder("us.zoom.xos", pid: 12, ["built-in", "headset-in"])],
            scope: .bundlePrefixes(["us.zoom.xos"]), ownProcessID: 1, inputUIDs: Self.inputs
        )
        #expect(uid == nil)
    }

    @Test("Pipit's own recording never counts, even for a manual recording")
    func ownProcess() {
        let uid = MeetingAppInput.resolve(
            recorders: [Self.recorder("com.pipit.app", pid: 1, ["usb-mic"])],
            scope: .anyApplication, ownProcessID: 1, inputUIDs: Self.inputs
        )
        #expect(uid == nil)
    }

    @Test("no scope, as for an in-person recording, decides nothing")
    func noScope() {
        let uid = MeetingAppInput.resolve(
            recorders: [Self.recorder("us.zoom.xos", pid: 12, ["usb-mic"])],
            scope: nil, ownProcessID: 1, inputUIDs: Self.inputs
        )
        #expect(uid == nil)
    }
}

@Suite("Input devices a process records from")
struct RecordingInputsTests {
    @Test("an output device listed on the input side is not counted when the process has another input")
    func echoCancellationListing() {
        // A meeting app on the built-in microphone that plays through a
        // headset can list the headset on its input side too.
        #expect(
            InputRecorder.recordingInputs(
                inputSide: ["built-in", "headset"], outputSide: ["headset"], isRunningOutput: true
            ) == ["built-in"])
    }

    @Test("a process that plays sound and lists only the device it plays to names no input")
    func playedDeviceAlone() {
        // A browser recording from one microphone listed only the device it
        // plays to for 120 to 250 ms each time it opened one. Read as its input,
        // that switched the recording to the output device.
        #expect(
            InputRecorder.recordingInputs(inputSide: ["headset"], outputSide: ["headset"], isRunningOutput: true)
                .isEmpty)
    }

    @Test("a process that only records counts every device it lists")
    func recordingOnly() {
        // CoreAudio lists a device with input and output streams on both
        // sides whichever way the process uses it, so a process recording
        // a headset's microphone lists the headset as played too. One that
        // plays nothing records from all of them.
        #expect(
            InputRecorder.recordingInputs(inputSide: ["headset"], outputSide: ["headset"], isRunningOutput: false)
                == ["headset"])
    }

    @Test("inputs the process does not play to are kept as listed")
    func plainInputs() {
        #expect(
            InputRecorder.recordingInputs(inputSide: ["usb-mic"], outputSide: ["speakers"], isRunningOutput: true)
                == ["usb-mic"])
        #expect(
            InputRecorder.recordingInputs(inputSide: [], outputSide: ["speakers"], isRunningOutput: true).isEmpty)
    }

    @Test("a call that briefly lists only its output device keeps the microphone it uses")
    func briefOutputOnlyListing() {
        // Recording the built-in microphone through a meeting app, then one
        // read where the app lists only the headphones it plays to.
        let devices = [
            InputDeviceState(uid: "built-in", transport: .builtIn, isInUseByOthers: false, inputChannelCount: 1),
            InputDeviceState(uid: "headset", transport: .bluetooth, isInUseByOthers: false, inputChannelCount: 1),
        ]
        let browser = InputRecorder(
            target: RemoteAudioTarget(
                audioObjectID: 10, processID: 10, bundleIdentifier: "com.google.Chrome.helper", isRunningOutput: true),
            deviceUIDs: InputRecorder.recordingInputs(
                inputSide: ["headset"], outputSide: ["headset"], isRunningOutput: true)
        )
        let appUID = MeetingAppInput.resolve(
            recorders: [browser], scope: .bundlePrefixes(["com.google.Chrome"]), ownProcessID: 1,
            inputUIDs: Set(devices.map(\.uid))
        )
        let choice = MicrophoneChoice.choose(
            MicrophoneChoiceInput(
                defaultUID: "headset", devices: devices, meetingAppUID: appUID,
                currentUID: "built-in", currentReason: .meetingApp, isRecording: true
            ))
        #expect(choice == .device(uid: "built-in", reason: .meetingApp))
    }
}
