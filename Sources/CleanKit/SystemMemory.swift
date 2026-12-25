import AgentCore
import Darwin
import Foundation

/// One process of another user (root, `_windowserver`, …) with the memory macOS charges it for.
public struct SystemMemoryProcess: Codable, Sendable, Equatable, Identifiable {
    public var id: Int32 { pid }
    public var pid: Int32
    public var uid: UInt32
    public var name: String
    public var executable: String?
    /// The footprint as `top` prints it, so rounded to two to four digits.
    public var footprintKB: Int
    /// The part of the footprint that is compressed, in RAM or in swap.
    public var compressedKB: Int?

    public init(pid: Int32, uid: UInt32, name: String, executable: String? = nil, footprintKB: Int, compressedKB: Int? = nil) {
        self.pid = pid; self.uid = uid; self.name = name; self.executable = executable
        self.footprintKB = footprintKB; self.compressedKB = compressedKB
    }

    public var user: String {
        if uid == 0 { return "root" }
        return getpwuid(uid).flatMap { $0.pointee.pw_name }.map { String(cString: $0) } ?? String(uid)
    }

    /// Part of macOS, as opposed to software installed on this Mac or another account's program.
    public var isMacOS: Bool {
        guard uid < 500, let executable else { return false }
        return ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/Library/Apple/"].contains { executable.hasPrefix($0) }
    }

    public var sizes: String {
        let size = MemoryFormat.string(kibibytes: footprintKB)
        // `top` counts the two separately; for a virtual machine the compressed figure can exceed the footprint.
        return compressedKB.map { $0 >= 1024 && $0 <= footprintKB ? tr("%1$@, %2$@ of it compressed or in swap", size, MemoryFormat.string(kibibytes: $0)) : size } ?? size
    }
}

/// Memory of the processes this user may not read. The kernel refuses `proc_pid_rusage` for them, so a
/// leaking root daemon was missing from every list (issue #141). `/usr/bin/top` ships setuid root and
/// prints the same footprint without a password or the privileged helper. Read-only.
public struct SystemMemory: Codable, Sendable, Equatable {
    public var sampled: Date
    /// False when `top` could not be read: lists made from this are missing every other user's process.
    public var available: Bool
    /// Biggest first.
    public var processes: [SystemMemoryProcess]

    public init(sampled: Date = Date(), available: Bool = true, processes: [SystemMemoryProcess]) {
        self.sampled = sampled; self.available = available
        self.processes = processes.sorted { $0.footprintKB == $1.footprintKB ? $0.pid < $1.pid : $0.footprintKB > $1.footprintKB }
    }

    /// Below this a system process is not worth a row.
    public static let listFloorKB = 200 * 1024
    public var listed: [SystemMemoryProcess] { processes.filter { $0.footprintKB >= Self.listFloorKB } }

    public static var unavailableText: String {
        tr("Processes of root and other users could not be read and are not counted here.")
    }

    public static let arguments = ["-l", "1", "-F", "-R", "-o", "mem", "-stats", "pid,uid,mem,cmprs,command"]

    public static func read(user: uid_t = getuid(), cancelled: () -> Bool = { false },
                            run: (([String]) -> CommandRunner.Result)? = nil,
                            path: (Int32) -> String? = ProcessTable.pidPath) -> SystemMemory {
        let result = run?(arguments)
            ?? CommandRunner.run("/usr/bin/top", arguments: arguments, timeout: 15, captureError: false, cancelled: cancelled)
        guard result.status == 0, !result.timedOut, !result.cancelled, !result.truncated,
              let rows = parse(result.output, excluding: user, path: path) else {
            return SystemMemory(available: false, processes: [])
        }
        return SystemMemory(processes: rows)
    }

    /// Nil when the table is missing or holds no root process, so a changed format is not taken for "nothing there".
    static func parse(_ output: String, excluding user: uid_t, path: (Int32) -> String? = { _ in nil }) -> [SystemMemoryProcess]? {
        let lines = output.split(separator: "\n")
        guard let header = lines.firstIndex(where: {
            $0.split(separator: " ").map(String.init) == ["PID", "UID", "MEM", "CMPRS", "COMMAND"]
        }) else { return nil }
        var sawRoot = false
        var out: [SystemMemoryProcess] = []
        for line in lines[(header + 1)...] {
            let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true).map(String.init)
            guard f.count == 5, let pid = Int32(f[0]), let uid = UInt32(f[1]), let footprint = kibibytes(f[2]) else { continue }
            if uid == 0 { sawRoot = true }
            // kernel_task (PID 0) is macOS itself, not a process anyone can act on.
            guard uid != user, pid > 0 else { continue }
            let executable = path(pid)
            // `top` cuts names at 16 characters.
            let name = executable.map { ($0 as NSString).lastPathComponent } ?? f[4].trimmingCharacters(in: .whitespaces)
            out.append(SystemMemoryProcess(pid: pid, uid: uid, name: name, executable: executable,
                                           footprintKB: footprint, compressedKB: kibibytes(f[3])))
        }
        return sawRoot ? out : nil
    }

    /// "8736M", "10G", "1072K", "0B"; a trailing + or - marks a change since the previous sample.
    static func kibibytes(_ text: String) -> Int? {
        var t = Substring(text)
        while let last = t.last, last == "+" || last == "-" { t = t.dropLast() }
        guard let unit = t.last, let value = Double(t.dropLast()), value.isFinite, value >= 0, value < 1e12 else { return nil }
        switch unit {
        case "B": return Int(value / 1024)
        case "K": return Int(value)
        case "M": return Int(value * 1024)
        case "G": return Int(value * 1_048_576)
        case "T": return Int(value * 1_073_741_824)
        default: return nil
        }
    }

    /// The process `target` names: a PID, an exact name, or part of one (the biggest wins).
    public func find(_ target: String) -> SystemMemoryProcess? {
        if let pid = Int32(target) { return processes.first { $0.pid == pid } }
        let lower = target.lowercased()
        return processes.first { $0.name.lowercased() == lower } ?? processes.first { $0.name.lowercased().contains(lower) }
    }

    // MARK: Reuse

    nonisolated(unsafe) private static var last: SystemMemory?
    private static let lock = NSLock()

    /// `top` walks every process (about a second of CPU with 1,000 of them), so a reading is reused for
    /// four minutes, or until one of the big processes in it has gone.
    public static func recent(maxAge: TimeInterval = 240, now: Date = Date(), cancelled: () -> Bool = { false }) -> SystemMemory {
        lock.lock(); defer { lock.unlock() }
        if let last, last.reusable(maxAge: maxAge, now: now, path: ProcessTable.pidPath) { return last }
        let fresh = read(cancelled: cancelled)
        if !cancelled() { last = fresh }
        return fresh
    }

    func reusable(maxAge: TimeInterval, now: Date, path: (Int32) -> String?) -> Bool {
        let age = now.timeIntervalSince(sampled)
        guard age >= 0, age < (available ? maxAge : min(maxAge, 60)) else { return false }
        return listed.allSatisfy { $0.executable == nil || path($0.pid) == $0.executable }
    }
}

/// What can be done about another user's process, usually a root daemon, that holds far too much. Thermo itself never signals one.
public enum SystemDaemon {
    /// Big for a background service: an eighth of RAM, at least 2 GB.
    public static func floorKB(memoryBytes: UInt64) -> Int { max(2 * 1_048_576, Int(memoryBytes / 1024 / 8)) }

    /// Daemons known to come back by themselves with their memory returned, by exact path. One entry
    /// so far: `fseventsd` was ended on a Mac where it held 26 GB; launchd started a new copy at about 7 MB
    /// and swap fell from 27.0 to 10.9 GB without a restart (issue #141). Add others only after the same check.
    static let restartable: Set<String> = [
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd",
    ]

    /// Its memory is mostly other programs' windows, so its size alone does not make it the cause.
    static let neverNamed: Set<String> = ["launchd", "WindowServer"]

    public static func canRestart(_ p: SystemMemoryProcess) -> Bool {
        p.uid == 0 && p.executable.map(restartable.contains) == true
    }

    /// For the person to run; Thermo only shows it.
    public static func command(_ p: SystemMemoryProcess) -> String? {
        canRestart(p) ? "sudo killall \((p.executable! as NSString).lastPathComponent)" : nil
    }

    /// The first sentence stands alone: rows show only that one.
    public static func guidance(_ p: SystemMemoryProcess) -> String {
        canRestart(p)
            ? MachinePulse.sentences(tr("Restart it from Terminal as an administrator: macOS starts it again and the memory comes back, without restarting the Mac."),
                                     tr("Thermo does not do this for you. Programs that watch folders for changes (sync, build tools, Spotlight) may miss changes made during the restart; reopen one that stops noticing them."))
            : p.isMacOS
            ? MachinePulse.sentences(tr("Restart the Mac to get this memory back."),
                                     tr("Thermo does not end system processes, and ending this one by hand can log you out or interrupt macOS."))
            : MachinePulse.sentences(tr("Quit or restart it from the software or the account it belongs to."),
                                     tr("It is not part of macOS, and Thermo does not end processes of other users."))
    }

    static func oversized(_ memory: SystemMemory, memoryBytes: UInt64) -> [SystemMemoryProcess] {
        memory.processes.filter { $0.footprintKB >= floorKB(memoryBytes: memoryBytes) && !neverNamed.contains($0.name) }
    }
}
