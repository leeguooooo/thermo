import AgentCore
import Darwin
import Foundation

extension MachinePulse {
    /// A simulator is a family of services, not a process that can safely be quit.
    public struct SimulatorActivity: Codable, Sendable, Equatable {
        public let launchPID: Int32
        public let processCount: Int
        public let cpu: Double
        public internal(set) var installingApp: String? = nil
        public internal(set) var installerOwner: String? = nil

        // Match an explicit device UUID only. Never expose paths, arguments or a
        // guessed association with "booted" when multiple devices are present.
        static func installation(bootstrap: [String], command: [String]) -> String? {
            guard let path = bootstrap.last, let range = path.range(of: "/CoreSimulator/Devices/"),
                  let component = path[range.upperBound...].split(separator: "/").first,
                  let device = UUID(uuidString: String(component)),
                  command.count == 4, (command[0] as NSString).lastPathComponent == "simctl",
                  command[1] == "install", UUID(uuidString: command[2]) == device else { return nil }
            let name = (command[3] as NSString).lastPathComponent
            guard name.hasSuffix(".app"), name.count <= 128,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return name
        }

        // Use the complete snapshot before filtering or ranking. Never attribute a host
        // disk image service to one simulator: it can serve unrelated volumes too.
        static func busiest(in processes: [ProcessUsage], uid: uid_t,
                            cpu: (ProcessUsage) -> Double) -> Self? {
            let roots = processes.filter { $0.uid == uid && $0.name == "launchd_sim" }
            guard !roots.isEmpty else { return nil }
            let children = Dictionary(grouping: processes, by: \.ppid)
            return roots.map { root in
                var pending = [root], seen = Set<pid_t>()
                var total = 0.0
                while let p = pending.popLast() {
                    guard p.uid == uid, seen.insert(p.pid).inserted else { continue }
                    total += cpu(p)
                    for child in children[p.pid] ?? [] where child.name != "launchd_sim" {
                        pending.append(child)
                    }
                }
                return Self(launchPID: root.pid, processCount: seen.count, cpu: total)
            }.max { $0.cpu < $1.cpu }
        }
    }

    /// Count each worker against its nearest parallel runner. This evidence
    /// overlaps the program list and never supplies a signal/quit target.
    public struct ParallelTask: Codable, Sendable, Equatable {
        public let pid: Int32
        public let name: String
        public let workers: Int
        public let cpu: Double

        static func sample(_ mine: [ProcessUsage], byPid: [pid_t: ProcessUsage],
                           cpu: (ProcessUsage) -> Double, label: (ProcessUsage) -> String) -> [Self] {
            var counts: [pid_t: Int] = [:]
            for p in mine where p.ppid > 1 { counts[p.ppid, default: 0] += 1 }
            let runners = Set(counts.compactMap { pid, count -> pid_t? in
                guard count >= 4, let parent = byPid[pid] else { return nil }
                let name = parent.name.lowercased()
                return ["python", "python3", "node", "make", "ninja", "xcodebuild"].contains(name) ? pid : nil
            })
            guard !runners.isEmpty else { return [] }
            var totals: [pid_t: Double] = [:]
            for p in mine {
                let usage = cpu(p)
                guard usage > 0 else { continue }
                var current = p
                for _ in 0..<12 {
                    guard let parent = byPid[current.ppid], parent.uid == p.uid, parent.pid > 1 else { break }
                    if runners.contains(parent.pid) {
                        totals[parent.pid, default: 0] += usage
                        break
                    }
                    current = parent
                }
            }
            return totals.filter { $0.value >= 50 }.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }.prefix(2).compactMap { pid, total in
                guard let root = byPid[pid], let count = counts[pid] else { return nil }
                return Self(pid: pid, name: label(root), workers: count, cpu: total)
            }
        }
    }

    public struct Activity: Codable, Sendable, Equatable {
        public let seconds: Double
        public let cpuBusyPercent: Double?
        public let swapInMiBPerSecond: Double?
        public let swapOutMiBPerSecond: Double?
        public let simulator: SimulatorActivity?
        public internal(set) var parallelTasks: [ParallelTask]? = nil

        // A prompt to inspect, never proof that swapping caused a stall.
        var exchanging: Bool {
            guard let input = swapInMiBPerSecond, let output = swapOutMiBPerSecond else { return false }
            return input + output >= 32
        }
    }

    var simulatorLoad: SimulatorActivity? {
        guard let sim = activity?.simulator, sim.cpu >= 100,
              sim.cpu >= (hogs.map(\.cpu).max() ?? 0) else { return nil }
        return sim
    }

    public var hasLivePressureEvidence: Bool {
        simulatorLoad != nil || (memory.isHigh && activity?.exchanging == true) || showsParallelWork
    }

    var showsParallelWork: Bool {
        guard let a = activity, let tasks = a.parallelTasks, !tasks.isEmpty else { return false }
        return (a.cpuBusyPercent ?? 0) >= 85 && tasks.reduce(0) { $0 + $1.cpu } >= 100
    }

    public var prioritizesLiveSummary: Bool {
        hasLivePressureEvidence || verdict == .disk || verdict == .hot
    }

    var activityText: String? {
        guard let a = activity else { return nil }
        var parts: [String] = []
        if let sim = simulatorLoad {
            parts.append(tr("Simulator (launchd_sim %1$@): %2$@ processes using %3$@ logical CPUs.",
                            String(sim.launchPID), String(sim.processCount), String(format: "%.1f", sim.cpu / 100)))
            if let app = sim.installingApp {
                parts.append(tr("Installing %1$@.", app))
                if let owner = sim.installerOwner { parts.append(tr("Installer source: %1$@.", owner)) }
            }
        }
        if showsParallelWork {
            for task in a.parallelTasks ?? [] {
                parts.append(tr("%1$@ (PID %2$@): %3$@ direct workers, descendants using %4$@ logical CPUs.",
                                task.name, String(task.pid), String(task.workers), String(format: "%.1f", task.cpu / 100)))
            }
        }
        if let busy = a.cpuBusyPercent {
            parts.append(tr("Current CPU usage: %1$@%%.", String(format: "%.0f", busy)))
        }
        if memory.isHigh, let input = a.swapInMiBPerSecond, let output = a.swapOutMiBPerSecond {
            parts.append(tr("Elevated memory pressure. Swap in %1$@ MiB/s, out %2$@ MiB/s.",
                            String(format: "%.1f", input), String(format: "%.1f", output)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

struct PulseCounters {
    let ticks: [UInt32]?
    let swap: (input: UInt64, output: UInt64)?

    static func read() -> Self {
        let stats = MemoryBreakdown.vmStatistics()
        return Self(ticks: QuickLoad.cpuTicks(), swap: stats.map { ($0.swapins, $0.swapouts) })
    }

    func activity(since previous: Self, seconds: Double, simulator: MachinePulse.SimulatorActivity?,
                  pageSize: UInt64 = UInt64(vm_kernel_page_size)) -> MachinePulse.Activity? {
        guard seconds >= 0.25, seconds <= 60 else { return nil }
        var input: Double?, output: Double?
        if let swap, let old = previous.swap, swap.input >= old.input, swap.output >= old.output {
            let scale = Double(pageSize) / 1_048_576 / seconds
            input = Double(swap.input - old.input) * scale
            output = Double(swap.output - old.output) * scale
        }
        let busy = ticks.flatMap { now in previous.ticks.flatMap { QuickLoad.cpuPercent(now, since: $0) } }
        return .init(seconds: seconds, cpuBusyPercent: busy, swapInMiBPerSecond: input,
                     swapOutMiBPerSecond: output, simulator: simulator)
    }
}
