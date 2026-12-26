import AppKit
import CoreAudio
import Foundation

struct SoundDevice: Equatable, Sendable, Identifiable {
    enum Kind: Sendable { case builtIn, bluetooth, usb, display, airPlay, virtual, other }
    let id: AudioObjectID
    let uid: String
    let name: String
    let kind: Kind
    let hasOutput: Bool
    let hasInput: Bool

    func symbol(input: Bool) -> String {
        switch kind {
        case .builtIn: return input ? "mic" : "laptopcomputer"
        case .bluetooth: return "headphones"
        case .usb: return "cable.connector"
        case .display: return "tv"
        case .airPlay: return "airplayaudio"
        case .virtual: return "waveform"
        case .other: return input ? "mic" : "hifispeaker"
        }
    }
}

/// An app that has opened sound output, with every process that plays on its behalf.
struct AudioApp: Equatable, Sendable, Identifiable {
    /// The bundle id, or the process id for programs without one.
    let id: String
    let name: String
    let path: String?
    var processes: [AudioObjectID]
    var playing: Bool
    /// No window or Dock icon. Many such services keep sound open without ever playing.
    var background = false
}

struct SoundSnapshot: Equatable, Sendable {
    var devices: [SoundDevice] = []
    var output: AudioObjectID?
    var input: AudioObjectID?
    var outputRate: Double = 0
    var apps: [AudioApp] = []
    var outputs: [SoundDevice] { devices.filter(\.hasOutput) }
    var inputs: [SoundDevice] { devices.filter(\.hasInput) }
    var outputDevice: SoundDevice? { devices.first { $0.id == output } }
}

/// Reads and device choice. Calls go to the audio server and stay off the main actor.
protocol SoundSystem: Sendable {
    func read(apps: Bool) -> SoundSnapshot
    func setDefault(_ id: AudioObjectID, input: Bool) -> Bool
    /// Calls back on any thread when devices, defaults or sound-playing programs change. Run the result to stop.
    func watch(_ changed: @escaping @Sendable () -> Void) -> () -> Void
}

/// Thin wrappers over the Core Audio property calls.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    /// For plain Core Audio value types only.
    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) -> T? {
        var a = address(selector, scope), v = initial, size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0) } == noErr ? v : nil
    }
    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(selector, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
    static func text(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector), value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

struct MacSoundSystem: SoundSystem {
    func read(apps: Bool) -> SoundSnapshot {
        var result = SoundSnapshot()
        result.devices = HAL.objects(HAL.system, kAudioHardwarePropertyDevices).compactMap(device)
        result.output = known(HAL.value(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0)))
        result.input = known(HAL.value(HAL.system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioObjectID(0)))
        if let output = result.output { result.outputRate = HAL.value(output, kAudioDevicePropertyNominalSampleRate, initial: 0.0) ?? 0 }
        if apps, #available(macOS 14.4, *) { result.apps = AudioAppReader.read() }
        return result
    }

    private func known(_ id: AudioObjectID?) -> AudioObjectID? { id == kAudioObjectUnknown ? nil : id }

    private func device(_ id: AudioObjectID) -> SoundDevice? {
        guard let uid = HAL.text(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(TapRequest.devicePrefix),
              let name = HAL.text(id, kAudioObjectPropertyName) else { return nil }
        func usable(_ scope: AudioObjectPropertyScope) -> Bool {
            !HAL.objects(id, kAudioDevicePropertyStreams, scope).isEmpty
                && HAL.value(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope, initial: UInt32(1)) != 0
        }
        return .init(id: id, uid: uid, name: name, kind: Self.kind(HAL.value(id, kAudioDevicePropertyTransportType, initial: UInt32(0))),
                     hasOutput: usable(kAudioDevicePropertyScopeOutput), hasInput: usable(kAudioDevicePropertyScopeInput))
    }

    static func kind(_ transport: UInt32?) -> SoundDevice.Kind {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .bluetooth
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return .display
        case kAudioDeviceTransportTypeAirPlay: return .airPlay
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: return .virtual
        default: return .other
        }
    }

    func setDefault(_ id: AudioObjectID, input: Bool) -> Bool {
        let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        var a = HAL.address(selector), value = id
        guard AudioObjectSetPropertyData(HAL.system, &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value) == noErr else { return false }
        // The server applies the change a moment later, and can accept a call it then ignores.
        for _ in 0..<10 {
            if HAL.value(HAL.system, selector, initial: AudioObjectID(0)) == id { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    func watch(_ changed: @escaping @Sendable () -> Void) -> () -> Void {
        var selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice]
        if #available(macOS 14.4, *) { selectors.append(kAudioHardwarePropertyProcessObjectList) }
        let queue = DispatchQueue(label: "dev.thermo.displays.sound-watch", qos: .utility)
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        let added = selectors.filter { selector in
            var a = HAL.address(selector)
            return AudioObjectAddPropertyListenerBlock(HAL.system, &a, queue, block) == noErr
        }
        return {
            for selector in added {
                var a = HAL.address(selector)
                AudioObjectRemovePropertyListenerBlock(HAL.system, &a, queue, block)
            }
        }
    }
}

/// Groups the audio server's clients by the app a person would recognise.
@available(macOS 14.4, *)
enum AudioAppReader {
    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    /// Browsers and web views play from helper processes; macOS knows which app each one works for.
    private static let responsible = PrivateSymbol.find("/usr/lib/libSystem.B.dylib", "responsibility_get_pid_responsible_for_pid", as: Responsible.self)

    static func read() -> [AudioApp] {
        let own = ProcessInfo.processInfo.processIdentifier
        var apps: [String: AudioApp] = [:]
        for object in HAL.objects(HAL.system, kAudioHardwarePropertyProcessObjectList) {
            guard let pid = HAL.value(object, kAudioProcessPropertyPID, initial: pid_t(-1)), pid > 0, pid != own else { continue }
            let playing = HAL.value(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) == 1
            let app = owner(pid)
            guard app?.processIdentifier != own else { continue }
            let bundle = app?.bundleIdentifier ?? HAL.text(object, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 }
            let id = bundle ?? "pid:\(pid)"
            if apps[id] != nil {
                apps[id]!.processes.append(object)
                if playing { apps[id]!.playing = true }
            } else {
                // Without an app or bundle there is no name worth showing, only a number.
                apps[id] = .init(id: id, name: app?.localizedName ?? bundle ?? "PID \(pid)",
                                 path: app?.bundleURL?.path, processes: [object], playing: playing,
                                 background: app?.activationPolicy != .regular)
            }
        }
        return apps.values.map { var app = $0; app.processes.sort(); return app }
            .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    private static func owner(_ pid: pid_t) -> NSRunningApplication? {
        let own = NSRunningApplication(processIdentifier: pid)
        if own?.activationPolicy == .regular { return own }
        if let parent = responsible?(pid), parent > 0, parent != pid, let app = NSRunningApplication(processIdentifier: parent), app.bundleIdentifier != nil { return app }
        return own
    }
}
