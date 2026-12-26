import Foundation

/// One group of the counters macOS keeps for an Apple silicon chip. They come from a private library, found at
/// run time: where it or its functions are missing there is no report. Keep each one inside a single actor.
final class ChipReport {
    private struct Library {
        typealias Copy = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
        typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
        typealias Sample = @convention(c) (AnyObject, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
        typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
        typealias Text = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
        typealias Value = @convention(c) (CFDictionary, Int32) -> Int64
        typealias Count = @convention(c) (CFDictionary) -> Int32
        typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
        let copy: Copy, subscribe: Subscribe, sample: Sample, delta: Delta, name: Text, unit: Text, value: Value
        let stateCount: Count, stateName: StateName, residency: Value

        init?() {
            guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
            func find<T>(_ symbol: String, _ type: T.Type) -> T? { dlsym(handle, symbol).map { unsafeBitCast($0, to: type) } }
            guard let copy = find("IOReportCopyChannelsInGroup", Copy.self), let subscribe = find("IOReportCreateSubscription", Subscribe.self),
                  let sample = find("IOReportCreateSamples", Sample.self), let delta = find("IOReportCreateSamplesDelta", Delta.self),
                  let name = find("IOReportChannelGetChannelName", Text.self), let unit = find("IOReportChannelGetUnitLabel", Text.self),
                  let value = find("IOReportSimpleGetIntegerValue", Value.self), let stateCount = find("IOReportStateGetCount", Count.self),
                  let stateName = find("IOReportStateGetNameForIndex", StateName.self), let residency = find("IOReportStateGetResidency", Value.self) else { return nil }
            self.copy = copy; self.subscribe = subscribe; self.sample = sample; self.delta = delta
            self.name = name; self.unit = unit; self.value = value
            self.stateCount = stateCount; self.stateName = stateName; self.residency = residency
        }
    }
    private let library: Library
    private let channels: CFMutableDictionary
    private let subscription: AnyObject
    private var previous: CFDictionary?

    init?(group: String, subgroup: String? = nil) {
        guard let library = Library(), let all = library.copy(group as CFString, subgroup as CFString?, 0, 0, 0)?.takeRetainedValue() else { return nil }
        var accepted: Unmanaged<CFMutableDictionary>?
        guard let subscription = library.subscribe(nil, all, &accepted, 0, nil)?.takeRetainedValue() else { return nil }
        self.library = library; self.subscription = subscription
        channels = accepted?.takeRetainedValue() ?? all
    }

    /// The channels with what they counted since the last call; empty the first time.
    func change() -> [CFDictionary]? {
        guard let now = library.sample(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        defer { previous = now }
        guard let previous else { return [] }
        guard let difference = library.delta(previous, now, nil)?.takeRetainedValue(),
              let list = (difference as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return nil }
        return list.map { $0 as CFDictionary }
    }
    func name(_ channel: CFDictionary) -> String? { library.name(channel)?.takeUnretainedValue() as String? }
    func unit(_ channel: CFDictionary) -> String? { (library.unit(channel)?.takeUnretainedValue() as String?)?.trimmingCharacters(in: .whitespaces) }
    func value(_ channel: CFDictionary) -> Int64 { library.value(channel, 0) }
    /// How long the channel spent in each of its states, in ticks of its own.
    func states(_ channel: CFDictionary) -> [(name: String, time: Int64)] {
        (0..<max(0, library.stateCount(channel))).map { index in
            (library.stateName(channel, index)?.takeUnretainedValue() as String? ?? "", library.residency(channel, index))
        }
    }
}
