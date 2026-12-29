import AgentCore
import Darwin
import Foundation

/// Only a foreground Claude started directly by the local Rex server is eligible.
/// Stopping a shell's job could hand the terminal back to its shell.
package final class ClaudeNap {
    package struct Entry: Equatable, Identifiable, Sendable {
        package var id: String { session + ":" + pane.block }
        package let pane: RexClaude
        package let process: ProcessIdentity
        package let session: String
        package let title: String
        package let since: Date
    }

    struct Registration: Decodable {
        let pid: Int32
        let sessionId, kind, entrypoint, status: String
        let statusUpdatedAt, startedAt: Double
        let promptedAt: Double?
        let name, cwd: String?

        var messagingSocketPath: String? = nil
        var cronRuns: [Cron]? = nil
        struct Cron: Decodable {}

        func matches(_ id: ProcessIdentity) -> Bool {
            pid == id.pid && kind == "interactive" && entrypoint == "cli" &&
            UUID(uuidString: sessionId) != nil && abs(startedAt / 1000 - id.started.timeIntervalSince1970) < 15
        }

        func idle(_ id: ProcessIdentity, at now: Date) -> Bool {
            matches(id) && status == "idle" && cronRuns?.isEmpty != false &&
            statusUpdatedAt >= startedAt && now.timeIntervalSince1970 - max(statusUpdatedAt, promptedAt ?? 0) / 1000 >= 1800
        }

        static func read(_ pid: Int32) -> Self? {
            let url = URL(fileURLWithPath: AgentHome().claudeSessions).appendingPathComponent("\(pid).json")
            guard let data = try? Data(contentsOf: url), data.count < 65536 else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }

    static func direct(_ id: ProcessIdentity, server: Int32, stopped: Bool) -> Bool {
        var b = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard id.pid > 1, id.uid == getuid(), id.uid != 0, id.executable.hasSuffix("/claude"),
              proc_pidinfo(id.pid, PROC_PIDTBSDINFO, 0, &b, size) == size,
              b.pbi_ppid == server, b.pbi_pgid == id.pid, b.e_tpgid == id.pid,
              b.pbi_status == 4 ? stopped : (!stopped && [2, 3].contains(b.pbi_status)),
              ProcessTable.identity(id.pid) == id else { return false }
        return true
    }

    static func passive(_ argv: [String]) -> Bool {
        guard let first = argv.first else { return false }
        let name = (first as NSString).lastPathComponent
        if name == "sh" && argv.contains("fsmonitor--daemon") && argv.contains(where: { $0.contains("watcher=$!") }) { return true }
        return name.hasSuffix("-mcp") || argv.dropFirst().contains("mcp") || argv.dropFirst().contains("--mcp")
    }

    static func stillHidden(_ entry: Entry, in view: RexClaude.View) -> Bool {
        guard let now = view.blocks[entry.pane.block] else { return false }
        return !now.visible && now.window == entry.pane.window && (now.pid == 0 || now.pid == entry.process.pid)
    }

    private let policy: ClaudeNapPolicy
    private var waiting = Set<String>()
    private var nextCleanup = Date.distantPast
    private let watchdog: ClaudeWakeGuard
    private let rex: (Bool) -> RexClaude.View?
    private let registration: (Int32) -> Registration?
    private let protected: (String) -> Bool
    private var held: [String: Entry] = [:]
    private var previous: [Int32: ProcessUsage] = [:]
    private var cooldown: [String: Date] = [:]
    package private(set) var unavailable = false
    private var nextScan = Date.distantPast
    private var lastScan = Date.distantPast
    private var lastBeat = Date.distantPast

    package convenience init(helper: URL) {
        self.init(helper: helper, rex: { RexClaude.read(scan: $0) }, registration: Registration.read,
                  protected: { _ in false })
    }

    init(helper: URL, rex: @escaping (Bool) -> RexClaude.View?,
         registration: @escaping (Int32) -> Registration?, protected: @escaping (String) -> Bool, policy: ClaudeNapPolicy = ClaudeNapPolicy()) {
        self.policy = policy
        watchdog = ClaudeWakeGuard(executable: helper)
        self.rex = rex
        self.registration = registration
        self.protected = protected
    }
    package var sleeping: [Entry] { held.values.sorted { $0.process.pid < $1.process.pid } }

    package func wake(_ entry: Entry) {
        guard held[entry.id] == entry else { return }
        if !ClaudeWakeGuard.resume(entry.process), ProcessTable.started(entry.process.pid) == entry.process.started { return }
        policy.release(entry.session, entry.process, cooldown: true)
        held[entry.id] = nil
        cooldown[entry.session] = Date().addingTimeInterval(1800)
    }

    package func reset() {
        for item in sleeping { wake(item) }
        watchdog.closeChannel()
        previous.removeAll()
        nextScan = .distantPast
    }

    private func shouldSleep(_ pid: Int32, in rows: [ProcessUsage], elapsed: Double) -> Bool {
        guard elapsed >= 15, elapsed <= 75, let row = rows.first(where: { $0.pid == pid }),
              let before = previous[pid], row.started != nil, before.started == row.started,
              row.cpuAvailable, before.cpuAvailable, row.cpuNanos >= before.cpuNanos,
              Double(row.cpuNanos - before.cpuNanos) / elapsed < 50_000_000 else { return false }
        for child in rows where child.ppid == pid {
            guard let old = previous[child.pid], old.started == child.started, child.started != nil,
                  child.cpuAvailable, old.cpuAvailable, child.cpuNanos >= old.cpuNanos,
                  child.cpuNanos - old.cpuNanos < 100_000_000,
                  Self.passive(ProcessTable.details(child.pid).argv) else { return false }
        }
        return true
    }

    private func canPause(_ r: Registration, _ id: ProcessIdentity, _ now: Date, _ listening: Set<String>) -> Bool {
        guard !protected(r.sessionId), !listening.contains(r.sessionId.lowercased()),
              !waiting.contains(r.sessionId.lowercased()), r.idle(id, at: now),
              !policy.awake(r.sessionId, id, at: now), let path = r.messagingSocketPath,
              path == "/tmp/cc-socks/\(id.pid).sock" || path == "/private/tmp/cc-socks/\(id.pid).sock"
        else { return false }
        return ClaudeInbox.state(pid: id.pid, path: path) == .clear
    }

    private func putAway() -> Set<String>? {
        ClaudeInbox.listening(root: ClaudeInbox.root)
    }

    /// Called on one serial queue. The fast pass only reads Rex while panes sleep.
    package func tick(now: Date = Date(), allowed: () -> Bool) {
        if now >= nextCleanup {
            nextCleanup = now.addingTimeInterval(60)
            policy.prune(now: now)
        }
        guard allowed() else { unavailable = false; reset(); return }
        if !held.isEmpty && now.timeIntervalSince(lastBeat) > 6 { reset(); return }
        lastBeat = now
        let scan = now >= nextScan
        guard scan || !held.isEmpty else { return }
        if scan {
            guard let ids = ClaudeInbox.waiting(root: ClaudeInbox.root, now: now) else {
                reset()
                nextScan = now.addingTimeInterval(30)
                return
            }
            waiting = ids
            nextScan = now.addingTimeInterval(30)
        }
        guard let listening = putAway() else { reset(); nextScan = now.addingTimeInterval(30); return }
        // Handle traffic before Rex I/O. A queued connection does not change Claude's registration.
        for item in sleeping {
            guard let r = registration(item.process.pid), r.sessionId == item.session,
                  canPause(r, item.process, now, listening) else { wake(item); continue }
        }
        guard let view = rex(scan), allowed() else {
            unavailable = true
            reset()
            nextScan = now.addingTimeInterval(30)
            return
        }
        unavailable = false
        for item in sleeping {
            let id = item.process
            guard (!scan || view.blocks[item.pane.block]?.pid == id.pid),
                  Self.stillHidden(item, in: view), Self.direct(id, server: view.server, stopped: true) else { wake(item); continue }
        }
        if !watchdog.arm(sleeping.map(\.process)) { reset(); return }
        guard scan else { return }
        cooldown = cooldown.filter { $0.value > now }
        guard view.blocks.values.contains(where: { $0.pid > 1 && !$0.visible }) else {
            previous.removeAll()
            return
        }
        let rows = ProcessTable.usage()
        defer {
            previous = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            lastScan = now
        }
        var candidates: [Entry] = []
        for pane in view.blocks.values where !pane.visible && pane.pid > 1 {
            let pid = pane.pid
            guard !held.values.contains(where: { $0.process.pid == pid }),
                  let r = registration(pid), cooldown[r.sessionId] == nil,
                  let id = ProcessTable.identity(pid), canPause(r, id, now, listening),
                  Self.direct(id, server: view.server, stopped: false),
                  shouldSleep(pid, in: rows, elapsed: now.timeIntervalSince(lastScan)) else { continue }
            let title = r.name ?? r.cwd.map { ($0 as NSString).lastPathComponent } ?? "Claude"
            candidates.append(Entry(pane: pane, process: id, session: r.sessionId, title: title, since: now))
        }
        guard !candidates.isEmpty else { return }
        // Obtain the watchdog's acknowledgement before sending any stop signal.
        guard watchdog.arm((sleeping + candidates).map(\.process)),
              let check = rex(true), check.server == view.server, allowed() else { reset(); return }
        let recent = ProcessTable.usage()
        guard !recent.isEmpty, let latest = putAway() else { reset(); return }
        for item in candidates {
            let id = item.process
            guard check.blocks[item.pane.block] == item.pane,
                  shouldSleep(id.pid, in: recent, elapsed: now.timeIntervalSince(lastScan)),
                  let status = registration(id.pid), status.sessionId == item.session,
                  canPause(status, id, now, latest),
                  allowed(), Self.direct(id, server: check.server, stopped: false) else { continue }
            guard policy.claim(item.session, id) else { continue }
            guard allowed(), Self.direct(id, server: check.server, stopped: false), kill(id.pid, SIGSTOP) == 0 else {
                policy.release(item.session, id, cooldown: false)
                continue
            }
            held[item.id] = item
            // Close the check-to-stop race with a second inbox and cooldown read.
            if !canPause(status, id, now, latest) { wake(item) }
        }
        if !watchdog.arm(sleeping.map(\.process)) { reset() }
    }
}
