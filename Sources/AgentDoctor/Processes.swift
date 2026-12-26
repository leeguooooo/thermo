import Foundation
import AgentCore
import ThermoL10n

struct ProcessRow: Equatable {
    var pid: Int32
    var ppid: Int32
    var cpu: Double
    var rssKB: Int
    var elapsed: TimeInterval
    var args: String
}

enum Processes {
    /// Parses `ps -axo pid=,ppid=,pcpu=,rss=,etime=,args=`.
    static func parse(_ text: String) -> [ProcessRow] {
        text.split(separator: "\n").compactMap { line in
            var rest = Substring(line)
            var fields: [Substring] = []
            for _ in 0..<5 {
                rest = rest.drop { $0 == " " }
                guard let end = rest.firstIndex(of: " ") else { return nil }
                fields.append(rest[..<end])
                rest = rest[end...]
            }
            guard let pid = Int32(fields[0]), let ppid = Int32(fields[1]) else { return nil }
            return ProcessRow(pid: pid, ppid: ppid, cpu: Double(fields[2]) ?? 0, rssKB: Int(fields[3]) ?? 0,
                              elapsed: elapsed(String(fields[4])), args: rest.trimmingCharacters(in: .whitespaces))
        }
    }

    /// `[[dd-]hh:]mm:ss`
    static func elapsed(_ s: String) -> TimeInterval {
        var days = 0.0
        var clock = Substring(s)
        if let dash = s.firstIndex(of: "-") { days = Double(s[..<dash]) ?? 0; clock = s[s.index(after: dash)...] }
        let parts = clock.split(separator: ":").compactMap { Double($0) }
        let secs = parts.reversed().enumerated().reduce(0.0) { $0 + $1.element * pow(60, Double($1.offset)) }
        return days * 86400 + secs
    }

    static let interpreters: Set<String> = ["node", "python", "python3", "bun", "deno", "ruby", "uv", "uvx", "npx", "npm", "java", "cs-python"]
    static let markers = ["/.claude/", "/.codex/", "/.agents/", "/.cursor/", "/.gemini/", "claude", "codex", "mcp", "statusbar", "anthropic", "openai"]

    static func isAgentRelated(_ args: String, serverCommands: Set<String>) -> Bool {
        let l = args.lowercased()
        if markers.contains(where: { l.contains($0) }) { return true }
        let first = Shell.words(args).first ?? ""
        return serverCommands.contains(first) || serverCommands.contains((first as NSString).lastPathComponent)
    }

    /// A stable name for "the same program": interpreter + script, or binary + subcommand.
    static func groupName(_ args: String, executable: String?) -> String {
        let words = Shell.words(args)
        let exePath = executable ?? words.first ?? args
        // Claude Code runs from a versioned binary (…/versions/2.1.295); argv[0] still says claude.
        if ((words.first ?? "") as NSString).lastPathComponent == "claude" { return "claude" }
        var base = (exePath as NSString).lastPathComponent
        // Bundled apps: name by the bundle, not the generic helper binary.
        if let r = exePath.range(of: ".app/Contents/") {
            let bundle = (String(exePath[..<r.lowerBound]) as NSString).lastPathComponent
            if bundle != base { base = bundle + " › " + base }
        }
        let rest = words.dropFirst()
        if interpreters.contains((exePath as NSString).lastPathComponent.lowercased()),
           let script = rest.first(where: { !$0.hasPrefix("-") && ($0.contains("/") || $0.hasSuffix(".js") || $0.hasSuffix(".mjs") || $0.hasSuffix(".py")) }) {
            let comps = script.split(separator: "/").suffix(3).joined(separator: "/")
            return (exePath as NSString).lastPathComponent.lowercased() + " " + comps
        }
        if let sub = rest.first, !sub.hasPrefix("-"), !sub.contains("/"), sub.count <= 24 {
            return base + " " + sub
        }
        return base
    }
}

extension ConfigChecks {
    mutating func checkProcesses() -> (groups: [ProcessGroup], sessions: Int) {
        guard let ps = env.run("/bin/ps", ["-axo", "pid=,ppid=,pcpu=,rss=,etime=,args="]) else {
            item(.processes, agent: "system", id: "process-list", name: tr("Process list"), detail: tr("Status unavailable"), source: nil)
            defer { currentItem = nil }
            add(Finding(.warning, .processes, agent: "system", subject: "process-list",
                        tr("Could not read running processes; this part of the check is incomplete.")))
            return ([], 0)
        }
        let me = getpid()
        var serverCommands = Set<String>()
        for s in servers where !s.disabled {
            guard let c = s.command else { continue }
            serverCommands.insert(env.expand(c))
            serverCommands.insert((c as NSString).lastPathComponent)
        }
        serverCommands.subtract(Processes.interpreters)

        let rows = Processes.parse(ps).filter { $0.pid != me && Processes.isAgentRelated($0.args, serverCommands: serverCommands) }
        if rows.isEmpty { return ([], 0) }
        let launchd = env.run("/bin/launchctl", ["print", "gui/\(env.uid)"])
        let ownershipKnown = launchd?.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "services = {" } == true
        let launchdPids = launchd.map(Launchd.servicePids) ?? [:]
        if !ownershipKnown {
            item(.processes, agent: "system", id: "process-ownership", name: tr("Process ownership"), detail: tr("Status unavailable"), source: nil)
            add(Finding(.warning, .processes, agent: "system", subject: "process-ownership",
                        tr("Could not read launchd process ownership. Leftover-process fixes are unavailable until this check succeeds.")))
            currentItem = nil
        }

        struct Member { var row: ProcessRow; var exe: String?; var detached: Bool; var stale: Bool }
        var groups: [String: [Member]] = [:]
        var sessions = 0
        for row in rows {
            guard !env.cancelled() else { return ([], 0) }
            // proc_pidpath fails once the binary is deleted; argv[0] still names it.
            let argv0 = Shell.words(row.args).first
            let exe = env.executablePath(row.pid) ?? (argv0?.hasPrefix("/") == true ? argv0 : nil)
            let name = Processes.groupName(row.args, executable: exe)
            if name == "claude" { sessions += 1 }
            let detached = ownershipKnown && row.ppid == 1 && launchdPids[row.pid] == nil && !(exe ?? "").contains(".app/Contents/MacOS/")
            let stale = exe.map { $0.hasPrefix("/") && !env.exists($0) } ?? false
            groups[name, default: []].append(Member(row: row, exe: exe, detached: detached, stale: stale))
        }

        var summary: [ProcessGroup] = []
        for (name, members) in groups.sorted(by: { $0.value.reduce(0) { $0 + $1.row.rssKB } > $1.value.reduce(0) { $0 + $1.row.rssKB } }) {
            guard !env.cancelled() else { return ([], 0) }
            let rss = Double(members.reduce(0) { $0 + $1.row.rssKB }) / 1024
            let cpu = members.reduce(0) { $0 + $1.row.cpu }
            let detached = members.filter(\.detached)
            let detail = tr("%1$@× · %2$@ resident (RSS) · %3$@%% CPU", String(members.count), Self.mb(Int(rss * 1024)), String(Int(cpu)))
                + (detached.isEmpty ? "" : " · " + tr("%1$@ detached", String(detached.count)))
            item(.processes, agent: "system", id: name, name: name, detail: detail, source: nil)
            defer { currentItem = nil }
            summary.append(ProcessGroup(name: name, count: members.count, detached: detached.count, cpu: cpu, rssMB: rss,
                                        oldest: members.map(\.row.elapsed).max() ?? 0))
            // Never offer to end an agent session itself; only leftovers.
            let agentSession = members.contains { member in
                let argv0 = (Shell.words(member.row.args).first ?? "") as NSString
                let executable = (member.exe ?? "") as NSString
                return ProcessTable.agentNames.contains(argv0.lastPathComponent.lowercased())
                    || ProcessTable.agentNames.contains(executable.lastPathComponent.lowercased())
            }
            let killable = ownershipKnown && !agentSession
            func end(_ ms: [Member]) -> [Step] { ms.map { .kill(pid: $0.row.pid, args: $0.row.args) } }

            let stale = members.filter(\.stale)
            if !stale.isEmpty {
                add(Finding(.warning, .processes, agent: "system", subject: name,
                            tr("%1$@ process(es) still running a binary that was deleted or upgraded (%2$@); they hold %3$@ and will never pick up fixes",
                               String(stale.count), env.short(stale[0].exe ?? "?"), Self.mb(stale.reduce(0) { $0 + $1.row.rssKB })),
                            fix: tr("end them; the agent starts a fresh copy when it needs one")))
            }
            let loose = detached.filter { !$0.stale }
            var leaked = loose.isEmpty
            if !loose.isEmpty {
                let oldest = loose.map(\.row.elapsed).max() ?? 0
                let many = loose.count >= 3 || oldest > 86400
                leaked = many
                add(Finding(many ? .warning : .info, .processes, agent: "system", subject: name,
                            many ? tr(loose.count == 1 ? "%1$@ detached process (parent exited; not managed by launchd), started %2$@, %3$@ — likely leaked by a session that ended" : "%1$@ detached processes (parent exited; not managed by launchd), oldest started %2$@, %3$@ total — likely leaked by sessions that ended",
                                      String(loose.count), Self.ago(oldest), Self.mb(loose.reduce(0) { $0 + $1.row.rssKB }))
                                 : tr(loose.count == 1 ? "%1$@ detached process (parent exited; not managed by launchd), started %2$@, %3$@" : "%1$@ detached processes (parent exited; not managed by launchd), oldest started %2$@, %3$@ total",
                                      String(loose.count), Self.ago(oldest), Self.mb(loose.reduce(0) { $0 + $1.row.rssKB })),
                            // No end button for the agent's own programs (killable is false): say so instead of suggesting it.
                            fix: killable ? tr("end them if no agent is using them")
                                : tr("Thermo does not end an agent's own programs. Quit them from the agent, or in Activity Monitor once no session uses them")))
            }
            func pids(_ ms: [Member]) -> String {
                ms.prefix(12).map { String($0.row.pid) }.joined(separator: ", ") + (ms.count > 12 ? ", …" : "")
            }
            // Leftovers whose parent is gone: nothing is using them.
            let orphans = members.filter(\.detached)
            if killable, !orphans.isEmpty {
                offer(.fix, orphans.count == 1 ? tr("End leftover process") : tr("End %1$@ leftover processes", String(orphans.count)),
                      tr("Sends SIGTERM to %1$@ (pid %2$@). The process that started them has exited; an agent that needs one again starts a fresh copy. Each pid is checked again first, so a reused pid is never hit.",
                         name, pids(orphans)),
                      end(orphans), destructive: !leaked, bulk: leaked)
            }
            // Outdated copies still attached to a live session: ending them cuts that session off from the server.
            let attachedStale = stale.filter { !$0.detached }
            if killable, !attachedStale.isEmpty {
                let parents = Set(attachedStale.map { String($0.row.ppid) }).sorted().joined(separator: ", ")
                offer(.fix, tr("End outdated copies"),
                      tr("Sends SIGTERM to %1$@ (pid %2$@). They are still connected to running sessions (parent pid %3$@), which lose this server until you reconnect it with /mcp or restart them.",
                         name, pids(attachedStale), parents),
                      end(attachedStale), destructive: true, bulk: false)
            }
            for m in members where m.row.cpu >= 90 && !agentSession {
                add(Finding(.warning, .processes, agent: "system", subject: name,
                            tr("PID %1$@ is using %2$@%% CPU — a busy loop in a helper heats the Mac and drains battery", String(m.row.pid), String(Int(m.row.cpu))),
                            fix: tr("sample %1$@ 5   # see what it is doing; end it if it is stuck", String(m.row.pid))))
                if killable {
                    // Busy is not broken: a live session may be waiting for it, so never part of "Fix all".
                    offer(.fix, tr("End PID %1$@", String(m.row.pid)), tr("Sends SIGTERM to PID %1$@.", String(m.row.pid)), end([m]), destructive: true, bulk: false)
                }
            }
            // One stdio MCP server per session adds up.
            if members.count >= 10, name != "claude", !name.hasPrefix("codex"), members.contains(where: { Processes.isMCP($0.row.args, serverCommands: serverCommands) }) {
                add(Finding(rss >= 2048 ? .warning : .info, .processes, agent: "system", subject: name,
                            tr("%1$@ copies running (each agent session starts its own), %2$@ total", String(members.count), Self.mb(Int(rss * 1024))),
                            fix: sessions > 0 ? tr("%1$@ Claude sessions are open; closing idle ones frees their servers. A server that supports HTTP can be shared instead.", String(sessions)) : nil))
            }
        }
        summary.sort { $0.rssMB > $1.rssMB }
        return (summary, sessions)
    }

    static func mb(_ kb: Int) -> String {
        if kb >= 1024 * 1024 { return String(format: "%.1f GB", Double(kb) / 1_048_576) }
        // A process under a megabyte reads as "0 MB" otherwise, which looks like a missing reading.
        return kb < 1024 ? "<1 MB" : "\(kb / 1024) MB"
    }
}

extension Processes {
    static func isMCP(_ args: String, serverCommands: Set<String>) -> Bool {
        if args.lowercased().contains("mcp") { return true }
        let first = Shell.words(args).first ?? ""
        return serverCommands.contains(first) || serverCommands.contains((first as NSString).lastPathComponent)
    }
}
