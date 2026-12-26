import AgentCore
import CleanKit
import Foundation

struct TrafficProcess: Identifiable, Equatable, Sendable {
    var id: String
    var pid: Int32
    var label: String
    var folder: String?
    /// Bytes per second over the last sample; nil until there are two.
    var inRate: Double?
    var outRate: Double?
    var bytesIn: UInt64
    var bytesOut: UInt64
}

/// A program with all its processes, grouped the way the CPU page groups them.
struct TrafficProgram: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var app: String?
    var processes: [TrafficProcess] = []
    /// Processes that exited since the page opened; their bytes stay in the program's total.
    var endedCount = 0
    var endedIn: UInt64 = 0
    var endedOut: UInt64 = 0

    var inRate: Double? { Self.sum(processes.map(\.inRate)) }
    var outRate: Double? { Self.sum(processes.map(\.outRate)) }
    var bytesIn: UInt64 { processes.reduce(endedIn) { $0 &+ $1.bytesIn } }
    var bytesOut: UInt64 { processes.reduce(endedOut) { $0 &+ $1.bytesOut } }
    var rate: Double { (inRate ?? 0) + (outRate ?? 0) }
    var total: UInt64 { bytesIn &+ bytesOut }

    private static func sum(_ rates: [Double?]) -> Double? {
        let known = rates.compactMap { $0 }
        return known.isEmpty && !rates.isEmpty ? nil : known.reduce(0, +)
    }
}

struct TrafficSnapshot: Equatable, Sendable {
    var sampled: Date
    var programs: [TrafficProgram]
    /// False for the first sample, which only sets the starting point.
    var measured: Bool
    var skipped = 0
    var inRate: Double? { measured ? programs.reduce(0) { $0 + ($1.inRate ?? 0) } : nil }
    var outRate: Double? { measured ? programs.reduce(0) { $0 + ($1.outRate ?? 0) } : nil }
    var bytesIn: UInt64 { programs.reduce(0) { $0 &+ $1.bytesIn } }
    var bytesOut: UInt64 { programs.reduce(0) { $0 &+ $1.bytesOut } }
}

/// Which program a process belongs to, read once when the process is first seen.
struct TrafficOwner: Equatable, Sendable {
    var id: String
    var name: String
    var app: String?
    var label: String
    var folder: String?
}

/// Process facts the ledger needs; tests pass their own.
struct TrafficLookup: Sendable {
    var identity: @Sendable (Int32) -> ProcessIdentity?
    var exists: @Sendable (Int32) -> Bool
    var owner: @Sendable (Int32, String, ProcessIdentity?) -> TrafficOwner

    static let live = TrafficLookup(
        identity: { ProcessTable.identity($0) ?? ProcessTable.rootProcess($0)?.sampledIdentity },
        exists: { $0 <= 0 || ProcessTable.pidPath($0) != nil },
        owner: { pid, name, identity in describe(name: name, uid: identity?.uid, details: ProcessTable.details(pid), pid: pid) })

    static func describe(name: String, uid: UInt32?, details: ProcessDetails, pid: Int32) -> TrafficOwner {
        guard let executable = details.executable else {
            return TrafficOwner(id: "program:cmd:" + name.lowercased(), name: name, app: nil, label: name, folder: nil)
        }
        let process = AgentProcess(pid: pid, uid: uid ?? 0, name: name, executable: executable, argv: details.argv, cwd: details.cwd)
        let program = MemoryInventory.group(MachinePulse.group([process], limit: nil)).first
        return TrafficOwner(id: program?.id ?? "program:cmd:" + name.lowercased(), name: program?.name ?? name, app: program?.app,
                            label: (executable as NSString).lastPathComponent,
                            folder: ProjectFolder.shown(details.cwd, executable: executable))
    }
}

enum ProjectFolder {
    /// The working directory of a command-line process. An app's, the disk root and the bare home folder name no project.
    static func shown(_ cwd: String?, executable: String?, home: String = NSHomeDirectory()) -> String? {
        guard let cwd, cwd != "/", cwd != home, executable?.contains(".app/") != true else { return nil }
        return FS.tilde(cwd, home: home)
    }
}

/// Adds up what each process moved since the page opened. nettop's counters start when a connection opened,
/// so the first sample is only the starting point.
struct TrafficLedger {
    private struct Key: Hashable { var pid: Int32; var name: String }
    private struct Entry {
        var identity: ProcessIdentity?
        var owner: TrafficOwner
        var lastIn: UInt64, lastOut: UInt64
        var bytesIn: UInt64 = 0, bytesOut: UInt64 = 0
        var movedIn: UInt64 = 0, movedOut: UInt64 = 0
        var present = true
    }
    private var entries: [Key: Entry] = [:]
    /// Programs with the bytes of their exited processes.
    private var ended: [String: TrafficProgram] = [:]
    private var needsBaseline = true
    private var last: UInt64?

    /// The next sample comes from a new nettop run: keep the totals, count nothing until the one after.
    mutating func rebase() { needsBaseline = true; last = nil }

    mutating func apply(_ block: TrafficBlock, at uptime: UInt64, date: Date = Date(), lookup: TrafficLookup) -> TrafficSnapshot {
        let baseline = needsBaseline
        needsBaseline = false
        let seconds = last.map { uptime > $0 ? Double(uptime - $0) / 1e9 : 0 } ?? 0
        last = uptime
        let measured = !baseline && seconds > 0.05 && seconds <= 30

        var rows: [Key: TrafficRow] = [:]
        for row in block.rows {
            let key = Key(pid: row.pid, name: row.name)
            // The same process twice in one sample: the larger counters include the smaller.
            if let old = rows[key], old.bytesIn >= row.bytesIn, old.bytesOut >= row.bytesOut { continue }
            rows[key] = row
        }
        for (key, row) in rows {
            let identity = lookup.identity(key.pid)
            var entry: Entry
            var replaced = false
            if let known = entries[key], known.identity == nil || identity == nil || known.identity == identity {
                entry = known
                entry.identity = known.identity ?? identity
            } else {
                // A process that replaced its program (exec) goes on under a new name with the same counters.
                let renamed = entries.first { $0.key.pid == key.pid && rows[$0.key] == nil && identity != nil && $0.value.identity?.started == identity?.started }
                let previous = entries[key] ?? renamed?.value
                if let previous { retire(previous); entries[key] = nil; replaced = true }
                if let renamed { entries[renamed.key] = nil }
                entry = Entry(identity: identity, owner: lookup.owner(key.pid, key.name, identity),
                              lastIn: previous?.lastIn ?? 0, lastOut: previous?.lastOut ?? 0)
                entry.present = false
            }
            if baseline { entry.movedIn = 0; entry.movedOut = 0 } else {
                // Counters that went down belong to a new process or to connections nettop forgot in between;
                // otherwise the drop is unexplained and only becomes the new starting point.
                let restarted = replaced || !entry.present
                entry.movedIn = row.bytesIn >= entry.lastIn ? row.bytesIn - entry.lastIn : restarted ? row.bytesIn : 0
                entry.movedOut = row.bytesOut >= entry.lastOut ? row.bytesOut - entry.lastOut : restarted ? row.bytesOut : 0
            }
            entry.bytesIn &+= entry.movedIn; entry.bytesOut &+= entry.movedOut
            entry.lastIn = row.bytesIn; entry.lastOut = row.bytesOut
            entry.present = true
            entries[key] = entry
        }
        for (key, entry) in entries where rows[key] == nil {
            let gone = entry.identity.map { lookup.identity(key.pid) != $0 } ?? !lookup.exists(key.pid)
            if gone { retire(entry); entries[key] = nil; continue }
            entries[key]?.present = false; entries[key]?.movedIn = 0; entries[key]?.movedOut = 0
            // A new nettop run never saw this process: whatever it reports later is new.
            if baseline { entries[key]?.lastIn = 0; entries[key]?.lastOut = 0 }
        }

        var programs = ended
        for (key, entry) in entries {
            let owner = entry.owner
            var program = programs[owner.id] ?? TrafficProgram(id: owner.id, name: owner.name, app: owner.app)
            if program.app == nil { program.app = owner.app }
            program.processes.append(TrafficProcess(id: "\(key.pid).\(key.name)", pid: key.pid, label: owner.label, folder: owner.folder,
                inRate: measured ? Double(entry.movedIn) / seconds : nil, outRate: measured ? Double(entry.movedOut) / seconds : nil,
                bytesIn: entry.bytesIn, bytesOut: entry.bytesOut))
            programs[owner.id] = program
        }
        return TrafficSnapshot(sampled: date, programs: programs.values.map { program in
            var program = program
            program.processes.sort { ($0.bytesIn &+ $0.bytesOut, $1.pid) > ($1.bytesIn &+ $1.bytesOut, $0.pid) }
            return program
        }.sorted { $0.id < $1.id }, measured: measured, skipped: block.skipped)
    }

    private mutating func retire(_ entry: Entry) {
        // A process that moved nothing leaves no trace.
        guard entry.bytesIn > 0 || entry.bytesOut > 0 else { return }
        var program = ended[entry.owner.id] ?? TrafficProgram(id: entry.owner.id, name: entry.owner.name, app: entry.owner.app)
        program.endedCount += 1
        program.endedIn &+= entry.bytesIn; program.endedOut &+= entry.bytesOut
        ended[entry.owner.id] = program
    }
}
