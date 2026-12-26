import CSMC
import Foundation
import IOKit

/// What an NVMe drive says about its own wear, from its standard health log. Covers the built-in drive and
/// Thunderbolt NVMe drives; drives behind a USB adapter do not pass the log on.
public struct DriveHealth: Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let name: String
    public let builtIn: Bool
    /// Share of the maker's rated writes already used. Can pass 100 on a drive that still works.
    public let lifeUsed: Int
    public let spare: Int, spareThreshold: Int
    public let bytesRead: UInt64, bytesWritten: UInt64
    public let powerOnHours: UInt64, powerCycles: UInt64
    public let unsafeShutdowns: UInt64, mediaErrors: UInt64
    public let criticalWarning: UInt8

    init(id: UInt64, name: String, builtIn: Bool, log: thermo_ssd_health) {
        self.id = id; self.name = name; self.builtIn = builtIn
        lifeUsed = Int(log.percentage_used); spare = Int(log.available_spare); spareThreshold = Int(log.spare_threshold)
        bytesRead = Self.bytes(log.units_read); bytesWritten = Self.bytes(log.units_written)
        powerOnHours = log.power_on_hours; powerCycles = log.power_cycles
        unsafeShutdowns = log.unsafe_shutdowns; mediaErrors = log.media_errors
        criticalWarning = log.critical_warning
    }
    /// One data unit is a thousand 512-byte blocks.
    private static func bytes(_ units: UInt64) -> UInt64 {
        let (value, overflow) = units.multipliedReportingOverflow(by: 512_000)
        return overflow ? .max : value
    }

    public enum Condition: Sendable, Equatable { case good, worn, failing }
    public var condition: Condition {
        // Bit 1 of the warning is temperature, which passes; the others are about the drive itself.
        if criticalWarning & ~0b10 != 0 || (spareThreshold > 0 && spare < spareThreshold) { return .failing }
        return lifeUsed >= 90 || mediaErrors > 0 ? .worn : .good
    }

    /// Blocks on the drives; call off the main thread. Drives that refuse are left out.
    public static func read() -> [DriveHealth] {
        let match = ["IOPropertyMatch": ["NVMe SMART Capable": true]] as CFDictionary
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [DriveHealth] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0, log = thermo_ssd_health()
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS, thermo_ssd_read(service, &log) == kIOReturnSuccess else { continue }
            func property(_ key: String) -> [String: Any]? {
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively)) as? [String: Any]
            }
            let name = (property("Device Characteristics")?["Product Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let place = property("Protocol Characteristics")?["Physical Interconnect Location"] as? String
            out.append(DriveHealth(id: id, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? "NVMe", builtIn: place == "Internal", log: log))
        }
        return out.sorted { ($0.builtIn ? 0 : 1, $0.name, $0.id) < ($1.builtIn ? 0 : 1, $1.name, $1.id) }
    }
}
