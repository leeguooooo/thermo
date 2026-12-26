import Foundation

/// What each part of an Apple silicon chip draws, in watts, averaged since the previous reading.
public struct ChipPower: Sendable, Equatable {
    public var cpu: Double?
    public var gpu: Double?
    /// The Neural Engine: above zero while a program runs a model on it.
    public var neuralEngine: Double?
    public var memory: Double?
    public init(cpu: Double? = nil, gpu: Double? = nil, neuralEngine: Double? = nil, memory: Double? = nil) {
        self.cpu = cpu; self.gpu = gpu; self.neuralEngine = neuralEngine; self.memory = memory
    }

    struct Channel { let name: String, unit: String, value: Int64 }

    /// Chips made of two dies prefix their channels ("DIE_1_CPU Energy") or number them ("ANE1").
    init?(channels: [Channel], seconds: Double) {
        guard seconds > 0 else { return nil }
        func total(_ belongs: (String) -> Bool) -> Double? {
            let joules = channels.filter { belongs($0.name) }.compactMap { channel -> Double? in
                guard channel.value >= 0 else { return nil }
                switch channel.unit {
                case "mJ": return Double(channel.value) / 1e3
                case "uJ", "µJ": return Double(channel.value) / 1e6
                case "nJ": return Double(channel.value) / 1e9
                default: return nil
                }
            }
            return joules.isEmpty ? nil : joules.reduce(0, +) / seconds
        }
        cpu = total { $0.hasSuffix("CPU Energy") }
        // Some chips report the same energy twice, in millijoules as "GPU" and in nanojoules as "GPU Energy".
        gpu = total { $0.hasSuffix("GPU Energy") } ?? total { $0 == "GPU" }
        neuralEngine = total { Self.numbered($0, "ANE") }
        memory = total { Self.numbered($0, "DRAM") }
        if cpu == nil && gpu == nil && neuralEngine == nil && memory == nil { return nil }
    }
    private static func numbered(_ name: String, _ prefix: String) -> Bool {
        let base = name.split(separator: "_").last.map(String.init) ?? name
        return base.hasPrefix(prefix) && base.dropFirst(prefix.count).allSatisfy(\.isNumber)
    }
}

/// Reads the energy counters macOS keeps for the chip. They come from a private library, found at run time:
/// where it or its functions are missing, there are simply no readings. Needs no privileges.
public actor ChipPowerReader {
    private struct Library {
        typealias Copy = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
        typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
        typealias Sample = @convention(c) (AnyObject, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
        typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
        typealias Text = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
        typealias Value = @convention(c) (CFDictionary, Int32) -> Int64
        let copy: Copy, subscribe: Subscribe, sample: Sample, delta: Delta, name: Text, unit: Text, value: Value

        init?() {
            guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
            func find<T>(_ symbol: String, _ type: T.Type) -> T? { dlsym(handle, symbol).map { unsafeBitCast($0, to: type) } }
            guard let copy = find("IOReportCopyChannelsInGroup", Copy.self), let subscribe = find("IOReportCreateSubscription", Subscribe.self),
                  let sample = find("IOReportCreateSamples", Sample.self), let delta = find("IOReportCreateSamplesDelta", Delta.self),
                  let name = find("IOReportChannelGetChannelName", Text.self), let unit = find("IOReportChannelGetUnitLabel", Text.self),
                  let value = find("IOReportSimpleGetIntegerValue", Value.self) else { return nil }
            self.copy = copy; self.subscribe = subscribe; self.sample = sample; self.delta = delta
            self.name = name; self.unit = unit; self.value = value
        }
    }
    private let library: Library?
    private var channels: CFMutableDictionary?
    private var subscription: AnyObject?
    private var previous: (sample: CFDictionary, at: UInt64)?

    public init() {
        let library = Library()
        self.library = library
        guard let library, let all = library.copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return }
        var accepted: Unmanaged<CFMutableDictionary>?
        subscription = library.subscribe(nil, all, &accepted, 0, nil)?.takeRetainedValue()
        channels = accepted?.takeRetainedValue() ?? all
    }
    /// False on Intel Macs, which have no such counters.
    public var available: Bool { subscription != nil }

    /// Nil the first time: a rate needs two readings.
    public func read() -> ChipPower? {
        guard let library, let subscription, let channels,
              let now = library.sample(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        let time = DispatchTime.now().uptimeNanoseconds
        defer { previous = (now, time) }
        guard let previous, time > previous.at, let difference = library.delta(previous.sample, now, nil)?.takeRetainedValue(),
              let list = (difference as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return nil }
        let values = list.compactMap { entry -> ChipPower.Channel? in
            let channel = entry as CFDictionary
            guard let name = library.name(channel)?.takeUnretainedValue() as String?,
                  let unit = library.unit(channel)?.takeUnretainedValue() as String? else { return nil }
            return .init(name: name, unit: unit.trimmingCharacters(in: .whitespaces), value: library.value(channel, 0))
        }
        return ChipPower(channels: values, seconds: Double(time - previous.at) / 1e9)
    }
}
