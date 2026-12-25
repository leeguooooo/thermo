import Foundation

/// A slowdown you can look back at: one line per minute (five on battery) of load, memory, swap,
/// thermal state and the three biggest programs, kept for 24 hours in
/// ~/Library/Application Support/Thermo/pulse-history.jsonl.
public struct PulseRecord: Codable, Sendable, Equatable {
    public struct Program: Codable, Sendable, Equatable {
        public var name: String
        public var cpu: Double
        public var memoryKB: Int
        public var project: String?
        public var owner: String?
        /// Processes in the row and how its memory was measured; absent in older lines.
        public var processes: Int? = nil
        public var memoryMetric: MachinePulse.MemoryMetric? = nil
    }

    public var t: Date
    public var load1: Double
    public var cores: Int
    public var memory: MachinePulse.Memory
    public var swapUsedMB: Int
    public var swapTotalMB: Int
    public var thermal: MachinePulse.Thermal
    public var top: [Program]
    /// Memory in use (app, wired, compressed) and compressed, MiB; absent in older lines.
    public var usedMB: Int? = nil
    public var compressedMB: Int? = nil
    /// Free space on the startup disk as Finder counts it (purgeable included); absent in older lines.
    public var diskFreeBytes: Int64? = nil

    public init(_ p: MachinePulse, memory breakdown: MemoryBreakdown? = MemoryBreakdown.read()) {
        t = p.sampled
        load1 = p.load1
        cores = p.cores
        memory = p.memory
        swapUsedMB = p.swapUsedMB
        swapTotalMB = p.swapTotalMB
        thermal = p.thermal
        // The three that matter most at that moment: busiest first, then the biggest.
        let byLoad = p.hogs.sorted { ($0.cpu, $0.memoryKB) > ($1.cpu, $1.memoryKB) }
        let biggest = p.hogs.sorted { $0.memoryKB > $1.memoryKB }
        var picked: [MachinePulse.Hog] = []
        for h in byLoad.prefix(2) + biggest where !picked.contains(where: { $0.id == h.id }) && picked.count < 3 { picked.append(h) }
        top = picked.map { Program(name: $0.name, cpu: $0.cpu, memoryKB: $0.memoryKB, project: $0.project, owner: $0.owner,
                                     processes: $0.pids.count, memoryMetric: $0.memoryMetric) }
        usedMB = breakdown.map { Int($0.used >> 20) }
        compressedMB = breakdown.map { Int($0.compressed >> 20) }
        diskFreeBytes = p.diskAvailableBytes ?? p.diskFreeBytes
    }

    public init(t: Date, load1: Double, cores: Int, memory: MachinePulse.Memory, swapUsedMB: Int, swapTotalMB: Int,
                thermal: MachinePulse.Thermal, top: [Program]) {
        self.t = t; self.load1 = load1; self.cores = cores; self.memory = memory; self.swapUsedMB = swapUsedMB
        self.swapTotalMB = swapTotalMB; self.thermal = thermal; self.top = top
    }
}

public final class PulseHistory: @unchecked Sendable {
    public static let keep: TimeInterval = 24 * 3600

    public let url: URL
    private let lock = NSLock()
    private var appendsSinceCompact = 0

    public init(url: URL = PulseHistory.defaultURL) { self.url = url }

    public static var defaultURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Thermo/pulse-history.jsonl")
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    /// Adds one line. Every hour (and on the first append) the file is cut back to 24 hours.
    public func append(_ r: PulseRecord, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard var line = try? Self.encoder.encode(r) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: url)
        }
        if appendsSinceCompact == 0 || appendsSinceCompact >= 60 { compactLocked(now: now) }
        appendsSinceCompact += 1
    }

    /// Drops lines older than 24 hours (and any that do not parse).
    public func compact(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        compactLocked(now: now)
    }

    private func compactLocked(now: Date) {
        appendsSinceCompact = 1
        let kept = readLocked().filter { now.timeIntervalSince($0.t) <= Self.keep }
        var data = Data()
        for r in kept { if let l = try? Self.encoder.encode(r) { data.append(l); data.append(0x0A) } }
        try? data.write(to: url, options: .atomic)
    }

    /// Records since `since`, oldest first.
    public func records(since: Date) -> [PulseRecord] {
        lock.lock(); defer { lock.unlock() }
        return readLocked().filter { $0.t >= since }
    }

    private func readLocked() -> [PulseRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? Self.decoder.decode(PulseRecord.self, from: Data($0)) }
            .sorted { $0.t < $1.t }
    }

    // MARK: who slowed the Mac down

    public struct Share: Codable, Sendable, Equatable {
        public var name: String
        /// Minutes this program was among the top three while the Mac was busy or short on memory.
        public var minutes: Int
        public var peakCPU: Double
        public var peakMemoryKB: Int
        public var project: String?
        public var owner: String?
        /// Most processes the row had while at the top, and its memory metric (footprint unless said).
        public var peakProcesses: Int? = nil
        public var memoryMetric: MachinePulse.MemoryMetric? = nil
    }

    /// Ranks programs by how long they were at the top while the Mac was struggling (load ≥ cores,
    /// memory pressure, or throttling). Each record counts for the time until the next one.
    public static func blame(_ records: [PulseRecord], interval: TimeInterval = 60) -> [Share] {
        var byName: [String: Share] = [:]
        for (i, r) in records.enumerated() {
            let struggling = r.load1 >= Double(max(1, r.cores)) || r.memory.isHigh || r.thermal == .serious || r.thermal == .critical
            guard struggling else { continue }
            let span = i + 1 < records.count ? min(records[i + 1].t.timeIntervalSince(r.t), 10 * 60) : interval
            for p in r.top {
                var s = byName[p.name] ?? Share(name: p.name, minutes: 0, peakCPU: 0, peakMemoryKB: 0, project: p.project, owner: p.owner)
                s.minutes += Int((span / 60).rounded())
                s.peakCPU = max(s.peakCPU, p.cpu)
                s.peakMemoryKB = max(s.peakMemoryKB, p.memoryKB)
                if let n = p.processes { s.peakProcesses = max(s.peakProcesses ?? 0, n) }
                if let m = p.memoryMetric { s.memoryMetric = s.memoryMetric == nil || s.memoryMetric == m ? m : .mixed }
                byName[p.name] = s
            }
        }
        return byName.values.sorted { ($0.minutes, $0.peakMemoryKB) > ($1.minutes, $1.peakMemoryKB) }
    }
}

// MARK: - Alerts

/// Tells you before you notice: swap growing past 8 GB, memory pressure critical for two minutes,
/// one program on more than 1.5 cores for ten minutes, the Mac throttling itself, or the disk
/// running low (30, 15 and 5 GB left, or full within three hours at the current rate). Each reason
/// is told at most once an hour; the early disk steps every twelve. Nothing is ever quit automatically.
public struct SlowdownAlerts: Sendable {
    /// Every threshold in one place.
    public struct Limits: Sendable {
        public var swapGB: Double = 8
        public var memoryCriticalFor: TimeInterval = 2 * 60
        public var cpuPercent: Double = 150
        public var cpuFor: TimeInterval = 10 * 60
        public var cooldown: TimeInterval = 3600
        /// Free space (GB, as Finder counts) that is worth a word. Agents, builds and swap fill a
        /// disk in an afternoon, so the first step comes while there is still room to work.
        public var diskStepsGB: [Double] = [30, 15, 5]
        /// How often the steps above the last one repeat; the last repeats every `cooldown`.
        public var diskReminder: TimeInterval = 12 * 3600
        /// Told when the recent rate would fill the disk within this.
        public var diskFullWithin: TimeInterval = 3 * 3600
        public init() {}
    }

    public struct Alert: Sendable, Equatable {
        /// Identifies the reason for the cooldown, e.g. "swap", "cpu:Google Chrome".
        public var key: String
        public var title: String
        public var body: String
        /// The program to point at in the Overview, if any.
        public var program: String?
        /// Overrides `Limits.cooldown` for this reason.
        public var repeatAfter: TimeInterval? = nil
        /// What the notification's button does; nil for a notification that only tells.
        public var action: String? = nil
    }

    /// Tool processes pile up for days before memory runs out: say so while the Mac still responds.
    public static let toolsAction = "rescue-tools"
    public static let toolsFloorKB = 1_048_576
    public static let toolsFloorProcesses = 50

    public mutating func evaluateTools(_ groups: [ToolProcessGroup], now: Date = Date()) -> [Alert] {
        let processes = ToolProcesses.rescueIdentities(groups).count
        let kb = groups.reduce(0) { $0 + $1.rescueKB }
        guard kb >= Self.toolsFloorKB || processes >= Self.toolsFloorProcesses else { return [] }
        let key = "tools-left"
        if let last = lastFired[key], now.timeIntervalSince(last) < limits.cooldown { return [] }
        lastFired[key] = now
        let names = ToolProcesses.summary(groups.filter { !$0.rescueCopies.isEmpty }).prefix(3).map { "\($0.name) ×\($0.rescueCopies)" }.joined(separator: ", ")
        return [Alert(key: key, title: tr("AI agents left %1$@ tool processes behind", String(processes)),
                      body: tr("They hold %1$@ and nobody is using them (%2$@). End them now, before memory runs out; no session or app is closed.",
                               MemoryFormat.string(kibibytes: kb), names),
                      program: nil, action: Self.toolsAction)]
    }

    public var limits = Limits()
    /// Reason key → when it was last told.
    public private(set) var lastFired: [String: Date] = [:]

    public init(limits: Limits = Limits()) { self.limits = limits }

    /// What to tell now, given the recent history (oldest first, including the latest) and the
    /// latest full sample (for advice such as "restart Chrome").
    public mutating func evaluate(_ recent: [PulseRecord], latest: MachinePulse, now: Date = Date()) -> [Alert] {
        guard let last = recent.last else { return [] }
        var out: [Alert] = []
        func held(for span: TimeInterval, _ ok: (PulseRecord) -> Bool) -> Bool {
            // Every record in the window holds, and the window really is that long.
            let window = recent.filter { now.timeIntervalSince($0.t) <= span + 30 }
            guard let first = window.first, now.timeIntervalSince(first.t) >= span - 30 else { return false }
            return window.allSatisfy(ok)
        }
        let biggest = latest.hogs.max { $0.memoryKB < $1.memoryKB }
        func advice(for name: String?) -> String? { latest.hogs.first { $0.name == name }?.advice?.text }

        // Swap past the limit and still growing.
        if Double(last.swapUsedMB) / 1024 >= limits.swapGB,
           let earlier = recent.first(where: { now.timeIntervalSince($0.t) <= 15 * 60 }), last.swapUsedMB > earlier.swapUsedMB {
            let who = biggest.map { tr("%1$@ uses %2$@.", $0.name, MachinePulse.gb($0.memoryKB)) } ?? ""
            out.append(Alert(key: "swap", title: tr("Your Mac is running out of memory"),
                             body: [tr("%1$@ of memory has been moved to the disk and it keeps growing.", MachinePulse.gb(last.swapUsedMB * 1024)),
                                    advice(for: biggest?.name) ?? who].filter { !$0.isEmpty }.joined(separator: " "),
                             program: biggest?.name))
        }
        if held(for: limits.memoryCriticalFor, { $0.memory == .critical }) {
            out.append(Alert(key: "memory", title: tr("Memory is critically low"),
                             body: biggest.map { advice(for: $0.name) ?? tr("%1$@ uses the most memory (%2$@).", $0.name, MachinePulse.gb($0.memoryKB)) } ?? "",
                             program: biggest?.name))
        }
        // The same program on more than 1.5 cores for the whole window.
        for p in last.top where p.cpu >= limits.cpuPercent {
            if held(for: limits.cpuFor, { r in r.top.contains { $0.name == p.name && $0.cpu >= limits.cpuPercent } }) {
                let place = [p.project, p.owner.map { tr("recorded association: %1$@", $0) }].compactMap { $0 }.joined(separator: " · ")
                out.append(Alert(key: "cpu:\(p.name)", title: tr("%1$@ has been busy for 10 minutes", p.name),
                                 body: tr("It is using %1$@ cores.", String(format: "%.1f", p.cpu / 100))
                                    + (place.isEmpty ? "" : " " + place),
                                 program: p.name))
            }
        }
        if last.thermal == .serious || last.thermal == .critical {
            out.append(Alert(key: "thermal", title: tr("Your Mac is too hot and is slowing itself down"),
                             body: last.top.first.map { tr("%1$@ is the busiest program.", $0.name) } ?? "", program: last.top.first?.name))
        }
        out += diskAlerts(recent, last: last, now: now)
        // Once an hour per reason.
        let fresh = out.filter { a in lastFired[a.key].map { now.timeIntervalSince($0) >= (a.repeatAfter ?? limits.cooldown) } ?? true }
        for a in fresh { lastFired[a.key] = now }
        return fresh
    }

    /// From a slowdown diagnosis: memory actually exhausted (swap nearly out of room, not just big
    /// and no longer growing), a runaway or orphaned process, or a stuck one holding memory while
    /// memory is tight. Same once-an-hour rule per reason; the body names the culprit and the fix.
    public mutating func evaluate(_ d: SlowdownDiagnosis, now: Date = Date()) -> [Alert] {
        var out: [Alert] = []
        let top = d.culprits.first
        func line(_ c: SlowdownCulprit) -> String {
            let frees = c.freesKB > 0 ? " " + tr("Frees about %1$@.", MemoryFormat.string(kibibytes: c.freesKB)) : ""
            return c.evidence + frees
        }
        if d.memoryStrain == .exhausted {
            out.append(Alert(key: "swap-exhausted", title: tr("Your Mac has run out of memory"),
                             body: top.map(line) ?? d.headline, program: top?.name))
        }
        for c in d.culprits {
            switch c.kind {
            case .runaway, .orphan where c.cpu >= SlowdownDiagnosis.busyCPU:
                out.append(Alert(key: "runaway:\(c.name)", title: tr("%1$@ is stuck at high CPU", c.name), body: line(c), program: c.program))
            case .stuck where d.memoryStrain != .none, .orphan where d.memoryStrain != .none:
                out.append(Alert(key: "stuck:\(c.name)", title: tr("%1$@ looks stuck and holds memory", c.name), body: line(c), program: c.program))
            case .respawnChurn where c.cpu >= 30:
                out.append(Alert(key: "churn:\(c.name)", title: tr("%1$@ keeps restarting helper processes", c.name), body: line(c), program: c.program))
            case .idleMCP where d.memoryStrain != .none:
                out.append(Alert(key: "mcp:\(c.name)", title: tr("%1$@ is idle in %2$@ sessions", c.name, String(c.children ?? 0)), body: line(c), program: c.program))
            case .leakyParent where d.memoryStrain != .none:
                out.append(Alert(key: "leak:\(c.name)", title: tr("%1$@ keeps piling up helper processes", c.name), body: line(c), program: c.program))
            // When memory has run out, the alert above already names it.
            case .systemDaemon where d.memoryStrain == .tight:
                out.append(Alert(key: "system:\(c.name)", title: tr("%1$@ holds a lot of memory", c.name), body: line(c), program: c.program))
            default: break
            }
        }
        let fresh = out.filter { a in lastFired[a.key].map { now.timeIntervalSince($0) >= (a.repeatAfter ?? limits.cooldown) } ?? true }
        for a in fresh { lastFired[a.key] = now }
        return fresh
    }

    /// Low disk, early: by the time macOS warns, swap cannot grow and builds fail mid-write.
    func diskAlerts(_ recent: [PulseRecord], last: PulseRecord, now: Date) -> [Alert] {
        guard let free = last.diskFreeBytes else { return [] }
        var out: [Alert] = []
        let swap = last.swapUsedMB >= 4 * 1024 ? tr("Swap takes %1$@ of the disk.", MachinePulse.gb(last.swapUsedMB * 1024)) : nil
        let hint = tr("Thermo's Clean page lists what can go.")
        let steps = limits.diskStepsGB.sorted()
        if let step = steps.first(where: { Double(free) < $0 * 1e9 }) {
            out.append(Alert(key: "disk:\(Int(step))", title: tr("Only %1$@ of disk space left", MachinePulse.bytes(free)),
                             body: [swap, hint].compactMap { $0 }.joined(separator: " "), program: nil,
                             repeatAfter: step == steps.first ? limits.cooldown : limits.diskReminder))
        }
        // Filling fast: at least 1 GB gone over five minutes or more, full soon at that rate.
        if let earlier = recent.first(where: { $0.diskFreeBytes != nil && now.timeIntervalSince($0.t) <= 15 * 60 }),
           let before = earlier.diskFreeBytes, before - free >= 1_000_000_000 {
            let span = last.t.timeIntervalSince(earlier.t)
            let left = Double(free) / (Double(before - free) / span)
            if span >= 5 * 60, left <= limits.diskFullWithin {
                let minutes = Int(left / 60)
                let eta = minutes < 90 ? tr("%1$@ min", String(max(1, minutes))) : tr("%1$@ h", String(minutes / 60))
                out.append(Alert(key: "disk:filling", title: tr("The disk will be full in about %1$@", eta),
                                 body: [tr("%1$@ was written in the last %2$@ minutes.", MachinePulse.bytes(before - free), String(Int(span / 60))),
                                        swap, hint].compactMap { $0 }.joined(separator: " "),
                                 program: nil))
            }
        }
        return out
    }
}
