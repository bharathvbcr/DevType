import CoreAudio
import Foundation

/// Immutable snapshot of a Core Audio device and its transport type.
public struct AudioDeviceRoute: Sendable, Equatable {
    public let deviceID: AudioObjectID?
    public let transportType: UInt32?

    public init(deviceID: AudioObjectID?, transportType: UInt32?) {
        self.deviceID = deviceID
        self.transportType = transportType
    }

    /// True when the device uses a wireless or streaming transport that negotiates a profile
    /// before audio flows cleanly (for example Bluetooth HFP/A2DP or AirPlay).
    public var isSlowStartWireless: Bool {
        guard let transportType else { return false }
        return InputDeviceInspector.slowStartTransports.contains(transportType)
    }

    /// Content-free transport classification for diagnostics and logs.
    public var transportLabel: String {
        OutputDeviceInspector.transportLabel(for: transportType)
    }
}

/// Narrow seam for inspecting and observing the system default output device.
///
/// Mirrors `CaptureInput` and `VoiceCaptureEngine`: only the members `VoiceAudioArbitrator`
/// needs, so route-change and wireless-arbitration tests run deterministically without hardware.
public protocol OutputDeviceInspecting: Sendable {
    func defaultOutputDevice() -> AudioObjectID?
    func transportType(of device: AudioObjectID) -> UInt32?
    func currentOutputRoute() -> AudioDeviceRoute
    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void)
    func stopObservingDefaultOutputChanges()
}

/// Read-only inspection and live hot-swap observation of the macOS default output device
/// through the Core Audio HAL.
public final class OutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
    public static let shared = OutputDeviceInspector()

    private let listenerQueue = DispatchQueue(
        label: "com.devtype.voice.output-device-inspector",
        qos: .utility
    )
    private let lock = NSLock()
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    public init() {}

    deinit {
        stopObservingDefaultOutputChanges()
    }

    // MARK: - Instance API

    public func defaultOutputDevice() -> AudioObjectID? {
        Self.defaultOutputDevice()
    }

    public func transportType(of device: AudioObjectID) -> UInt32? {
        Self.transportType(of: device)
    }

    public func currentOutputRoute() -> AudioDeviceRoute {
        let device = defaultOutputDevice()
        return AudioDeviceRoute(
            deviceID: device,
            transportType: device.flatMap(transportType(of:))
        )
    }

    public func startObservingDefaultOutputChanges(
        _ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void
    ) {
        stopObservingDefaultOutputChanges()

        var address = Self.defaultOutputDeviceAddress()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            onChange(self.currentOutputRoute())
        }

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        guard status == noErr else {
            DevTypeLog.voice.error(
                "[Voice] failed to register default output device listener status=\(status, privacy: .public)"
            )
            return
        }

        lock.withLock {
            listenerBlock = block
        }
    }

    public func stopObservingDefaultOutputChanges() {
        let removed: AudioObjectPropertyListenerBlock? = lock.withLock {
            defer { listenerBlock = nil }
            return listenerBlock
        }
        guard let removed else { return }
        var address = Self.defaultOutputDeviceAddress()
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            removed
        )
    }

    // MARK: - Core Audio HAL Queries

    public static func defaultOutputDevice() -> AudioObjectID? {
        var address = defaultOutputDeviceAddress()
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &device
        )
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return device
    }

    public static func transportType(of device: AudioObjectID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        guard status == noErr else { return nil }
        return transport
    }

    public static func currentInputRoute() -> AudioDeviceRoute {
        let device = InputDeviceInspector.defaultInputDevice()
        return AudioDeviceRoute(
            deviceID: device,
            transportType: device.flatMap(InputDeviceInspector.transportType(of:))
        )
    }

    static func transportLabel(for transport: UInt32?) -> String {
        guard let transport else { return "none" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return "builtIn"
        case kAudioDeviceTransportTypeUSB:
            return "usb"
        case kAudioDeviceTransportTypeBluetooth:
            return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE:
            return "bluetoothLE"
        case kAudioDeviceTransportTypeAirPlay:
            return "airPlay"
        case kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "continuityWireless"
        case kAudioDeviceTransportTypeThunderbolt:
            return "thunderbolt"
        case kAudioDeviceTransportTypeVirtual:
            return "virtual"
        case kAudioDeviceTransportTypeAggregate:
            return "aggregate"
        case kAudioDeviceTransportTypeUnknown:
            return "unknown"
        default:
            if InputDeviceInspector.slowStartTransports.contains(transport) {
                return "wireless"
            }
            return "other"
        }
    }

    private static func defaultOutputDeviceAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
