import CoreGraphics
import Foundation
import CryptoKit
import IOKit.hid

enum PointerDevices {
    static func manager() -> IOHIDManager {
        let hid = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        // Match the desktop mouse collection. Matching the digitizer usage alone
        // also returns Touch Bar, pens and duplicate trackpad collections.
        IOHIDManagerSetDeviceMatching(hid, ["DeviceUsagePage": 1, "DeviceUsage": 2] as CFDictionary)
        return hid
    }

    static func describe(_ device: IOHIDDevice) -> PointerDevice {
        func value(_ key: String) -> String {
            guard let property = IOHIDDeviceGetProperty(device, key as CFString) else { return "" }
            return String(describing: property)
        }
        let name = value("Product")
        let pad = IOHIDDeviceConformsTo(device, 13, 5)
            || name.localizedCaseInsensitiveContains("trackpad") || name.localizedCaseInsensitiveContains("touchpad")
        let serial = value("SerialNumber")
        let fields = [value("Transport"), value("VendorID"), value("ProductID"), name,
                      serial.isEmpty ? value("LocationID") : serial]
        let key = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
        return PointerDevice(id: Data(key).base64EncodedString(), name: name, trackpad: pad)
    }

    static func inventory() -> [PointerDevice] {
        let manager = manager()
        let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
        return Dictionary(grouping: devices.map(describe), by: \.id).compactMap { $0.value.first }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }
}

// Owned exclusively by the event thread. Observe pointer elements only.
// No device is seized, and no HID property or system preference is written.
final class DeviceReports {
    let manager = PointerDevices.manager()
    private var devices: [ObjectIdentifier: PointerDevice] = [:]
    private var motion = ReportWindow()
    private var button = ReportWindow()
    private var wheel = ReportWindow()
    private var factor = 1.0
    private var opened = false
    private var singleMouse: PointerDevice?
    private var onlyDevice: PointerDevice?

    func open() -> Bool {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom != 0 { factor = Double(info.numer) / Double(info.denom) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerSetInputValueMatchingMultiple(manager, [
            ["UsagePage": 1, "Usage": 48], ["UsagePage": 1, "Usage": 49],
            ["UsagePage": 1, "Usage": 56], ["UsagePage": 12, "Usage": 568],
            ["UsagePage": 9, "Usage": 4], ["UsagePage": 9, "Usage": 5]
        ] as CFArray)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            let owner = Unmanaged<DeviceReports>.fromOpaque(context).takeUnretainedValue()
            owner.devices[ObjectIdentifier(device)] = PointerDevices.describe(device)
            owner.reset()
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let owner = Unmanaged<DeviceReports>.fromOpaque(context).takeUnretainedValue()
            owner.devices[ObjectIdentifier(device)] = nil
            owner.reset()
        }, context)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard let context, result == kIOReturnSuccess else { return }
            Unmanaged<DeviceReports>.fromOpaque(context).takeUnretainedValue().record(value)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        opened = IOHIDManagerOpen(manager, 0) == kIOReturnSuccess
        return opened
    }

    func close() {
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, 0)
        opened = false
    }

    private func reset() {
        motion = ReportWindow()
        button = ReportWindow()
        wheel = ReportWindow()
        let mice = devices.values.filter { !$0.trackpad }
        singleMouse = mice.count == 1 ? mice.first : nil
        onlyDevice = devices.count == 1 ? devices.values.first : nil
    }

    private func record(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let device = IOHIDElementGetDevice(element)
        guard let item = devices[ObjectIdentifier(device)] else { return }
        let time = UInt64(Double(IOHIDValueGetTimeStamp(value)) * factor)
        switch (IOHIDElementGetUsagePage(element), IOHIDElementGetUsage(element)) {
        case (1, 48), (1, 49): motion.record(item.id, at: time)
        case (1, 56), (12, 568): wheel.record(item.id, at: time)
        case (9, 4), (9, 5): button.record(item.id, at: time)
        default: break
        }
    }

    func movement(at time: UInt64) -> String? { motion.device(at: time) ?? onlyDevice?.id }
    func sideButton(at time: UInt64) -> String? { button.device(at: time) ?? singleMouse?.id }
    func trackpad(_ event: CGEvent) -> Bool? {
        let known = wheel.device(at: event.timestamp).flatMap { id in
            devices.values.first { $0.id == id }?.trackpad
        }
        return Wheel.trackpad(known: known,
            continuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
            phased: event.getIntegerValueField(.scrollWheelEventScrollPhase) != 0 ||
                event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0,
            competing: wheel.competing(at: event.timestamp))
    }
}
