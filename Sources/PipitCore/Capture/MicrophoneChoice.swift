import Foundation

/// How an input device is attached, as far as choosing a microphone cares.
///
/// Read from CoreAudio's `kAudioDevicePropertyTransportType`. The constants are
/// four-character codes, spelled out so this needs no CoreAudio import.
public enum InputTransport: String, Sendable, Equatable, CaseIterable {
    case builtIn = "built_in"
    case usb
    case thunderbolt
    case pci
    case fireWire = "firewire"
    case avb
    case bluetooth
    case bluetoothLE = "bluetooth_le"
    case continuityWired = "continuity_wired"
    case continuityWireless = "continuity_wireless"
    case hdmi
    case displayPort = "display_port"
    case airPlay = "airplay"
    case aggregate
    case virtual
    case unknown

    public init(coreAudioTransportType value: UInt32) {
        switch value {
        case Self.fourCC("bltn"): self = .builtIn
        case Self.fourCC("usb "): self = .usb
        case Self.fourCC("thun"): self = .thunderbolt
        case Self.fourCC("pci "): self = .pci
        case Self.fourCC("1394"): self = .fireWire
        case Self.fourCC("eavb"): self = .avb
        case Self.fourCC("blue"): self = .bluetooth
        case Self.fourCC("blea"): self = .bluetoothLE
        case Self.fourCC("ccwd"): self = .continuityWired
        case Self.fourCC("ccwl"): self = .continuityWireless
        case Self.fourCC("hdmi"): self = .hdmi
        case Self.fourCC("dprt"): self = .displayPort
        case Self.fourCC("airp"): self = .airPlay
        case Self.fourCC("grup"), Self.fourCC("fgrp"): self = .aggregate
        case Self.fourCC("virt"): self = .virtual
        default: self = .unknown
        }
    }

    /// Opening this input when nothing else has it open can change what the
    /// person hears. A Bluetooth headset whose microphone opens drops every
    /// application's output to its low-rate headset profile, so Pipit must not
    /// be the process that opens it.
    public var isCostlyToOpenFirst: Bool {
        switch self {
        case .bluetooth, .bluetoothLE, .continuityWireless: true
        default: false
        }
    }

    /// A microphone wired to this Mac. Only these are picked automatically in
    /// place of the device the person chose: a virtual input can record
    /// nothing at all, and a Continuity microphone belongs to another device.
    public var isPhysical: Bool {
        switch self {
        case .builtIn, .usb, .thunderbolt, .pci, .fireWire, .avb: true
        default: false
        }
    }

    static func fourCC(_ text: String) -> UInt32 {
        text.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}

/// One input device as CoreAudio describes it at the moment of choosing.
public struct InputDeviceState: Sendable, Equatable {
    public let uid: String
    public let transport: InputTransport
    /// An aggregate that contains a Bluetooth input is as costly to open as the
    /// headset itself.
    public let containsCostlyInput: Bool
    /// Another process, not Pipit, is recording from this device's input. For
    /// a device with only input streams this is CoreAudio's "running
    /// somewhere"; for one that also plays (many headsets are one device) it
    /// comes from the processes recording input, because playback alone runs
    /// the device.
    public let isInUseByOthers: Bool
    public let inputChannelCount: Int

    public init(
        uid: String, transport: InputTransport, containsCostlyInput: Bool = false,
        isInUseByOthers: Bool, inputChannelCount: Int
    ) {
        self.uid = uid
        self.transport = transport
        self.containsCostlyInput = containsCostlyInput
        self.isInUseByOthers = isInUseByOthers
        self.inputChannelCount = inputChannelCount
    }

    public var isCostlyToOpenFirst: Bool { transport.isCostlyToOpenFirst || containsCostlyInput }
}

/// Everything the choice depends on, read fresh each time.
public struct MicrophoneChoiceInput: Sendable, Equatable {
    /// The macOS default input device.
    public var defaultUID: String?
    /// Every device with input streams.
    public var devices: [InputDeviceState]
    /// The input device the meeting application is recording from, when that
    /// is known and unambiguous.
    public var meetingAppUID: String?
    /// The device Pipit is recording from now, if any, and why it was chosen.
    public var currentUID: String?
    public var currentReason: MicrophoneChoice.Reason?
    /// Devices that delivered only digital zero this session.
    public var excludedUIDs: Set<String>
    /// Whether the meeting is being recorded, as opposed to waiting armed for
    /// it to start.
    public var isRecording: Bool

    public init(
        defaultUID: String?, devices: [InputDeviceState], meetingAppUID: String? = nil,
        currentUID: String? = nil, currentReason: MicrophoneChoice.Reason? = nil,
        excludedUIDs: Set<String> = [], isRecording: Bool
    ) {
        self.defaultUID = defaultUID
        self.devices = devices
        self.meetingAppUID = meetingAppUID
        self.currentUID = currentUID
        self.currentReason = currentReason
        self.excludedUIDs = excludedUIDs
        self.isRecording = isRecording
    }
}

/// Which microphone to record, and why.
public enum MicrophoneChoice: Sendable, Equatable {
    case device(uid: String, reason: Reason)
    /// Nothing to open now. Either no input exists, or the only one would put a
    /// headset into its headset profile before the meeting has started.
    case none(reason: Reason)

    public enum Reason: String, Sendable, Equatable {
        /// The device the meeting application is recording from.
        case meetingApp = "meeting_app"
        /// The macOS default input.
        case systemDefault = "system_default"
        /// The default is a headset nobody else has open; this wired
        /// microphone is recorded instead so the headset keeps its listening
        /// profile.
        case avoidOpeningHeadset = "avoid_opening_headset"
        /// The default delivered only digital zero; this is the next microphone.
        case defaultSilent = "default_silent"
        /// Waiting for the meeting to start before opening a headset.
        case waitingToOpenHeadset = "waiting_to_open_headset"
        case noInputDevice = "no_input_device"
    }

    public var uid: String? {
        if case .device(let uid, _) = self { return uid }
        return nil
    }

    public var reason: Reason {
        switch self {
        case .device(_, let reason), .none(let reason): reason
        }
    }

    /// The rules, in order:
    /// 1. The meeting application's own microphone, when it is known, and
    ///    kept while the application briefly lets go of it, unless it is a
    ///    headset.
    /// 2. The macOS default input, unless it is a costly device (a Bluetooth
    ///    headset) that no other process has open, or it delivered only zeros.
    /// 3. In that case a physical microphone: one another process already has
    ///    open first, then the built-in one, then any other.
    /// 4. With none, the costly default once the meeting is being recorded,
    ///    since its voice beats no voice; while armed, nothing.
    /// 5. With no usable default at all, a physical microphone, else nothing.
    public static func choose(_ input: MicrophoneChoiceInput) -> MicrophoneChoice {
        let usable = input.devices.filter { $0.inputChannelCount > 0 }
        func find(_ uid: String?) -> InputDeviceState? {
            guard let uid else { return nil }
            return usable.first { $0.uid == uid }
        }

        if let app = find(input.meetingAppUID) {
            return .device(uid: app.uid, reason: .meetingApp)
        }
        // Some meeting apps let go of the microphone while the person is
        // muted. Following that would rebuild twice a mute, and the second
        // gap lands as they start to speak, so the app's device is kept. A
        // headset is the exception: holding its microphone keeps the headset
        // in its low-quality profile after the app has let it go.
        if input.meetingAppUID == nil, input.currentReason == .meetingApp,
            let current = find(input.currentUID), !current.isCostlyToOpenFirst,
            !input.excludedUIDs.contains(current.uid)
        {
            return .device(uid: current.uid, reason: .meetingApp)
        }

        let fallback = physicalFallback(
            usable.filter { !input.excludedUIDs.contains($0.uid) && $0.uid != input.defaultUID },
            currentUID: input.currentUID
        )

        guard let preferred = find(input.defaultUID) else {
            // With no default to honour, only a microphone wired to this Mac
            // is opened. A virtual input here is as likely a loopback of the
            // call as a microphone.
            if let fallback { return .device(uid: fallback.uid, reason: .defaultSilent) }
            return .none(reason: .noInputDevice)
        }

        if input.excludedUIDs.contains(preferred.uid) {
            if let fallback { return .device(uid: fallback.uid, reason: .defaultSilent) }
            // Nothing else to try. A silent default is still the person's choice.
            return .device(uid: preferred.uid, reason: .systemDefault)
        }

        // Once Pipit records the headset it keeps it: switching back when the
        // meeting application lets go is the job of the meeting-app rule.
        let alreadyOurs = preferred.uid == input.currentUID
        guard preferred.isCostlyToOpenFirst, !preferred.isInUseByOthers, !alreadyOurs else {
            return .device(uid: preferred.uid, reason: .systemDefault)
        }
        if let fallback { return .device(uid: fallback.uid, reason: .avoidOpeningHeadset) }
        return input.isRecording
            ? .device(uid: preferred.uid, reason: .systemDefault)
            : .none(reason: .waitingToOpenHeadset)
    }

    private static func physicalFallback(
        _ devices: [InputDeviceState], currentUID: String?
    ) -> InputDeviceState? {
        let physical = devices.filter { $0.transport.isPhysical && !$0.isCostlyToOpenFirst }
        // A microphone another process has open is one the person is using.
        // Pipit's own current device counts too: staying put avoids a rebuild.
        if let current = physical.first(where: { $0.uid == currentUID }) { return current }
        if let inUse = physical.first(where: \.isInUseByOthers) { return inUse }
        if let builtIn = physical.first(where: { $0.transport == .builtIn }) { return builtIn }
        return physical.first
    }
}

/// A process recording audio input, as CoreAudio lists it.
public struct InputRecorder: Sendable, Equatable {
    public let target: RemoteAudioTarget
    /// UIDs of the devices the process records from, as `recordingInputs` reads its device list.
    public let deviceUIDs: [String]

    public init(target: RemoteAudioTarget, deviceUIDs: [String]) {
        self.target = target
        self.deviceUIDs = deviceUIDs
    }

    /// The devices a process really records from, given what it lists on each
    /// side.
    ///
    /// The two sides do not say which way the process uses a device. A device
    /// with input and output streams, a wired headset among them, is listed on both
    /// sides whether the process records from it, plays to it, or both: a
    /// browser recording one microphone and playing to another device listed
    /// both devices on both sides. So:
    /// - A process that plays nothing records from every device it lists.
    /// - A process that plays sound records from the devices it lists that it
    ///   does not also play to. One that lists only devices it plays to names
    ///   no input. That is either a headset used both ways or a moment while
    ///   the app sets up its microphone; a browser did the second for 120 to
    ///   250 ms each time it opened a microphone, and reading it as the input
    ///   switched the recording to the call's output device. The Bluetooth
    ///   headphones measured on macOS 27.2 were not one device: their
    ///   microphone was an input device of its own, which a call using it
    ///   listed apart from the output.
    public static func recordingInputs(inputSide: [String], outputSide: [String], isRunningOutput: Bool) -> [String] {
        guard isRunningOutput else { return inputSide }
        let played = Set(outputSide)
        return inputSide.filter { !played.contains($0) }
    }
}

public enum MeetingAppInput {
    /// The input device the meeting application records from, when that is
    /// unambiguous.
    ///
    /// The application's processes are found the way the call audio's are,
    /// through the same scope, so a browser's helper processes and a desktop
    /// app's own are covered alike. Only devices that really have input count:
    /// a process doing echo cancellation can list its output device on the
    /// input side too. Anything other than exactly one device leaves the choice
    /// to the other rules rather than guessing.
    public static func resolve(
        recorders: [InputRecorder], scope: RemoteTargetScope?, ownProcessID: Int32, inputUIDs: Set<String>
    ) -> String? {
        guard let scope, !scope.isEmpty else { return nil }
        let devices = Set(
            recorders
                .filter { scope.selects($0.target, ownProcessID: ownProcessID) && $0.target.processID != ownProcessID }
                .flatMap(\.deviceUIDs)
                .filter(inputUIDs.contains)
        )
        return devices.count == 1 ? devices.first : nil
    }
}
