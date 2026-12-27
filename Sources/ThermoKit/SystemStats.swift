import Darwin
import Foundation

/// Memory in use and free disk space, for the Overview gauges. Cheap: one host_statistics64 call
/// and one volume lookup.
package enum SystemStats {
    package struct Memory: Equatable, Sendable { package var usedBytes: UInt64; package var totalBytes: UInt64; package init(usedBytes:UInt64,totalBytes:UInt64){self.usedBytes=usedBytes;self.totalBytes=totalBytes} }
    package struct Disk: Equatable, Sendable { package var freeBytes: Int64; package var totalBytes: Int64; package init(freeBytes:Int64,totalBytes:Int64){self.freeBytes=freeBytes;self.totalBytes=totalBytes} }

    /// "Used" as Activity Monitor counts it: app memory, wired and compressed.
    package static func memory() -> Memory? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return nil }
        let page = UInt64(vm_kernel_page_size)
        let app = UInt64(stats.internal_page_count) - min(UInt64(stats.internal_page_count), UInt64(stats.purgeable_count))
        let used = (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return Memory(usedBytes: used, totalBytes: ProcessInfo.processInfo.physicalMemory)
    }

    /// For gauges that refresh every second or two: macOS works out purgeable space for each question, and the
    /// answer hardly changes, so one is kept for a while. A failed read is not kept.
    package final class RecentDisk: @unchecked Sendable {
        private let lock = NSLock(), keep: TimeInterval, read: @Sendable () -> Disk?, uptime: @Sendable () -> TimeInterval
        private var last: (disk: Disk, at: TimeInterval)?
        package init(keep: TimeInterval = 15, read: @escaping @Sendable () -> Disk? = { SystemStats.disk() },
                     uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
            self.keep = keep; self.read = read; self.uptime = uptime
        }
        package func value() -> Disk? {
            lock.lock(); defer { lock.unlock() }
            let now = uptime()
            if let last, now - last.at < keep { return last.disk }
            last = read().map { ($0, now) }
            return last?.disk
        }
    }
    package static let recentDisk = RecentDisk()

    package static func disk() -> Disk? {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        guard let free = v?.volumeAvailableCapacityForImportantUsage, let total = v?.volumeTotalCapacity else { return nil }
        return Disk(freeBytes: free, totalBytes: Int64(total))
    }
}
