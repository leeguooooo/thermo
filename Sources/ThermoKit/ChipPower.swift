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

    /// Chips made of two dies prefix their channels ("DIE_1_CPU Energy") or number them ("ANE1", "DRAM0_1").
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
        let parts = name.split(separator: "_").filter { $0 != "DIE" && !$0.allSatisfy(\.isNumber) }
        guard parts.count == 1, let part = parts.first else { return false }
        return part.hasPrefix(prefix) && part.dropFirst(prefix.count).allSatisfy(\.isNumber)
    }
}

/// Reads the energy counters macOS keeps for the chip. Needs no privileges.
public actor ChipPowerReader {
    private let report = ChipReport(group: "Energy Model")
    private var previous: UInt64?

    public init() {}
    /// False on Intel Macs, which have no such counters.
    public var available: Bool { report != nil }

    /// Nil the first time: a rate needs two readings.
    public func read() -> ChipPower? {
        guard let report, let list = report.change() else { return nil }
        let time = DispatchTime.now().uptimeNanoseconds
        defer { previous = time }
        guard let previous, time > previous else { return nil }
        return ChipPower(channels: list.compactMap { channel in
            guard let name = report.name(channel), let unit = report.unit(channel) else { return nil }
            return .init(name: name, unit: unit, value: report.value(channel))
        }, seconds: Double(time - previous) / 1e9)
    }
}
