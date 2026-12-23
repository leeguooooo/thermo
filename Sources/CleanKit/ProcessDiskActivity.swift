import AgentCore
import Foundation

/// Only counters from comparable processes of the current user. These bytes
/// can span volumes. They do not describe drive latency or physical throughput.
public struct ProcessDiskActivity: Sendable {
    public struct Row: Sendable, Identifiable {
        public let id: Int32
        public let name: String
        public let input: Double
        public let output: Double
    }
    public let readers: [Row]
    public let input: Double
    public let output: Double

    public struct Sample: Sendable {
        public let volume: DiskSpaceSnapshot?
        public let at: Date
        let uptime: TimeInterval
        let processes: [Int32: ProcessUsage]

        public static func read() -> Self {
            Sample(volume: DiskSpaceSnapshot.measure(), at: Date(), uptime: ProcessInfo.processInfo.systemUptime,
                   processes: Dictionary(ProcessTable.usage(cancelled: { Task.isCancelled }).map { ($0.pid, $0) },
                                         uniquingKeysWith: { first, _ in first }))
        }
    }
    public init?(from old: Sample, to new: Sample) {
        let elapsed = new.uptime - old.uptime
        guard elapsed >= 1, elapsed <= 30 else { return nil }
        var comparable = false
        var rows: [Row] = []
        for (pid, p) in new.processes {
            guard let prior = old.processes[pid], ComputeSampler.sameProcess(p, prior),
                  let r = p.diskReadBytes, let w = p.diskWrittenBytes,
                  let r0 = prior.diskReadBytes, let w0 = prior.diskWrittenBytes, r >= r0, w >= w0 else { continue }
            comparable = true
            if r == r0 && w == w0 { continue }
            rows.append(Row(id: pid, name: p.name, input: Double(r - r0) / elapsed,
                            output: Double(w - w0) / elapsed))
        }
        guard comparable else { return nil }
        input = rows.reduce(0) { $0 + $1.input }
        output = rows.reduce(0) { $0 + $1.output }
        readers = Array(rows.sorted { $0.input + $0.output > $1.input + $1.output }.prefix(5))
    }
}
