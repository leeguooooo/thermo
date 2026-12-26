import Foundation
import IOKit

/// How fast the two kinds of cores in an Apple silicon chip have been running since the previous reading.
public struct CoreSpeed: Sendable, Equatable {
    public struct Cluster: Sendable, Equatable {
        /// Mean clock while the cores had work; nil when they had next to none.
        public var gigahertz: Double?
        /// The highest clock in the chip's own table.
        public var top: Double
        /// Share of the time the cores had work, 0...1.
        public var busy: Double
        public init(gigahertz: Double?, top: Double, busy: Double) { self.gigahertz = gigahertz; self.top = top; self.busy = busy }
    }
    public var performance: Cluster
    public var efficiency: Cluster
    /// macOS's name for the fast cores: "Performance", or "Super" from M5 on.
    public var fastName: String
    public init(performance: Cluster, efficiency: Cluster, fastName: String = "Performance") {
        self.performance = performance; self.efficiency = efficiency; self.fastName = fastName
    }

    struct Core { let name: String; let states: [(name: String, time: Int64)] }

    /// Nil when anything is not as expected: a wrong clock is worse than none. A chip with a third kind of
    /// core, or with more states than its table has clocks, is such a case.
    init?(cores: [Core], performance fast: [Double], efficiency slow: [Double], fastName: String = "Performance") {
        func kind(_ name: String) -> Character? {
            let base = name.split(separator: "_").last.map(String.init) ?? name
            guard let mark = base.range(of: "CPU"), base[mark.upperBound...].allSatisfy(\.isNumber),
                  base.distance(from: base.startIndex, to: mark.lowerBound) == 1 else { return nil }
            return base.first
        }
        func cluster(_ letter: Character, _ clocks: [Double]) -> Cluster? {
            let own = cores.filter { kind($0.name) == letter }
            guard !own.isEmpty, let top = clocks.max(), top > 0 else { return nil }
            var active = 0.0, total = 0.0, cycles = 0.0
            for core in own {
                let running = core.states.filter { !["IDLE", "DOWN", "OFF"].contains($0.name) }
                guard running.count == clocks.count, core.states.allSatisfy({ $0.time >= 0 }) else { return nil }
                for (state, clock) in zip(running, clocks) { active += Double(state.time); cycles += Double(state.time) * clock }
                total += core.states.reduce(0) { $0 + Double($1.time) }
            }
            guard total > 0 else { return nil }
            let busy = active / total
            return Cluster(gigahertz: busy >= 0.005 ? cycles / active : nil, top: top, busy: busy)
        }
        guard cores.allSatisfy({ ["P", "E"].contains(kind($0.name)) }), let performance = cluster("P", fast), let efficiency = cluster("E", slow) else { return nil }
        self.init(performance: performance, efficiency: efficiency, fastName: fastName)
    }

    /// Pairs of little-endian clock and voltage. Clocks are in hertz up to M3 and in kilohertz since.
    static func clocks(_ table: Data) -> [Double] {
        let words = stride(from: 0, to: table.count - table.count % 8, by: 8).map { offset in
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(table[table.startIndex + offset + $1]) << (8 * $1) }
        }
        return words.map { Double($0) / ($0 >= 100_000_000 ? 1e9 : 1e6) }
    }
}

public actor CoreSpeedReader {
    private let report: ChipReport?
    private let fast: [Double], slow: [Double], fastName: String

    public init() {
        var tables: [String: [Double]] = [:]
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"))
        if entry != 0 {
            for key in ["voltage-states5-sram", "voltage-states1-sram"] {
                if let data = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data { tables[key] = CoreSpeed.clocks(data) }
            }
            IOObjectRelease(entry)
        }
        fast = tables["voltage-states5-sram"] ?? []; slow = tables["voltage-states1-sram"] ?? []
        var name = [CChar](repeating: 0, count: 64), size = 64
        fastName = sysctlbyname("hw.perflevel0.name", &name, &size, nil, 0) == 0 ? String(cString: name) : "Performance"
        report = fast.isEmpty || slow.isEmpty ? nil : ChipReport(group: "CPU Stats", subgroup: "CPU Core Performance States")
    }
    public var available: Bool { report != nil }

    /// Nil the first time: it covers the time since the previous call.
    public func read() -> CoreSpeed? {
        guard let report, let list = report.change(), !list.isEmpty else { return nil }
        return CoreSpeed(cores: list.map { .init(name: report.name($0) ?? "", states: report.states($0)) }, performance: fast, efficiency: slow, fastName: fastName)
    }
}
