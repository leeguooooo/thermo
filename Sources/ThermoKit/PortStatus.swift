import Foundation
import IOKit

/// What each built-in USB-C or MagSafe port is doing right now, from the I/O registry of Apple silicon
/// Macs. Reading it needs no permission. Other Macs do not publish these entries and get an empty list.
public struct PortStatus: Sendable, Equatable, Identifiable {
    public struct Power: Sendable, Equatable, Hashable {
        public let millivolts: Int, milliamps: Int, milliwatts: Int
        public init(millivolts: Int, milliamps: Int, milliwatts: Int) { self.millivolts = millivolts; self.milliamps = milliamps; self.milliwatts = milliwatts }
        public var volts: Double { Double(millivolts) / 1000 }
        public var amps: Double { Double(milliamps) / 1000 }
        public var watts: Double { Double(milliwatts) / 1000 }
    }
    public enum Link: Sendable, Equatable { case none, usb2, usb3, thunderbolt }

    /// "USB-C", "MagSafe 3".
    public let kind: String
    public let number: Int
    public let connected: Bool
    /// The fastest data connection in use; `none` for a charger or a charge-only cable.
    public let link: Link
    public let display: Bool
    /// The port itself can go faster than USB 2.
    public let supportsFast: Bool
    public let activeCable: Bool
    /// Negotiated with the charger, and everything the charger offers, lowest voltage first.
    public let power: Power?
    public let offers: [Power]
    public var id: String { "\(kind)#\(number)" }
    public var isUSB: Bool { kind == "USB-C" }

    /// `interface` is a port entry; `sources` are the power-source entries of every port.
    init?(interface: [String: Any], sources: [[String: Any]]) {
        guard let kind = interface["PortTypeDescription"] as? String, let number = interface["PortNumber"] as? Int else { return nil }
        self.kind = kind; self.number = number
        connected = interface["ConnectionActive"] as? Bool ?? false
        let active = Set(interface["TransportsActive"] as? [String] ?? [])
        let supported = Set(interface["TransportsSupported"] as? [String] ?? [])
        link = !connected ? .none : active.contains("CIO") ? .thunderbolt : active.contains("USB3") ? .usb3 : active.contains("USB2") ? .usb2 : .none
        display = connected && active.contains("DisplayPort")
        supportsFast = !supported.isDisjoint(with: ["USB3", "CIO"])
        activeCable = connected && interface["ActiveCable"] as? Bool ?? false
        let mine = sources.filter {
            $0["ParentPortTypeDescription"] as? String == kind && $0["ParentPortNumber"] as? Int == number && $0["PowerSourceName"] as? String == "USB-PD"
        }
        func power(_ value: Any?) -> Power? {
            guard let d = value as? [String: Any], let mv = d["Voltage (mV)"] as? Int, let ma = d["Max Current (mA)"] as? Int, mv > 0, ma > 0 else { return nil }
            return Power(millivolts: mv, milliamps: ma, milliwatts: d["Max Power (mW)"] as? Int ?? mv * ma / 1000)
        }
        self.power = connected ? mine.lazy.compactMap { power($0["WinningPowerSourceOption"]) }.first : nil
        let all: [Power] = mine.flatMap { source -> [Power] in
            // The registry publishes an unordered set here, not an array.
            let options = (source["PowerSourceOptions"] as? NSSet)?.allObjects ?? source["PowerSourceOptions"] as? [Any] ?? []
            return options.compactMap { power($0) }
        }
        offers = connected ? Set(all).sorted { ($0.millivolts, $0.milliamps) < ($1.millivolts, $1.milliamps) } : []
    }

    /// Blocking registry read; call off the main thread.
    public static func read() -> [PortStatus] {
        // The first family is M4 and later (seen on macOS 27), the second M3 (macOS 26); the fields are the same.
        let ports = ["AppleHPMInterfaceType10", "AppleHPMInterfaceType11", "AppleHPMInterfaceType12",
                     "AppleTCControllerType10", "AppleTCControllerType11"].flatMap(entries)
        guard !ports.isEmpty else { return [] }
        return list(interfaces: ports, sources: entries("IOPortFeaturePowerSource"))
    }
    static func list(interfaces: [[String: Any]], sources: [[String: Any]]) -> [PortStatus] {
        var seen = Set<String>()
        return interfaces.compactMap { PortStatus(interface: $0, sources: sources) }.filter { seen.insert($0.id).inserted }
            .sorted { ($0.isUSB ? 1 : 0, $0.kind, $0.number) < ($1.isUSB ? 1 : 0, $1.kind, $1.number) }
    }
    private static func entries(_ name: String) -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [[String: Any]] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let values = properties?.takeRetainedValue() as? [String: Any] { out.append(values) }
        }
        return out
    }
}
