import AgentCore
import CleanKit
import Foundation

/// `thermo pulse why` and `thermo pulse end`: the 1–3 real culprits behind a slowdown, and ending
/// a stuck or runaway process (SIGTERM, then SIGKILL) with the effect measured afterwards.
extension PulseCommand {
    func why(_ rest: [String]) throws {
        guard rest.isEmpty else { throw CLIError("usage: thermo pulse why [--for SEC] [--json]") }
        let window = min(30, try app.args.double("for") ?? 3)
        let processes = SlowdownSampler().sample(window: window)
        let report = SlowdownDiagnosis.live(processes)
        if app.args.has("json") { print(Export.json(report)); return }
        let style = app.style
        print(style.bold(report.headline))
        if report.culprits.isEmpty { return }
        for (i, c) in report.culprits.enumerated() { printCulprit(c, index: i + 1) }
        if !report.also.isEmpty {
            print("")
            print(style.dim(tr("Also noticed:")))
            for c in report.also { print(style.dim("  · \(c.name) — \(MemoryFormat.string(kibibytes: c.memoryKB)) · \(c.evidence)")) }
        }
        print("")
        print(style.dim(tr("CPU is measured over %1$@ s; \"for N min\" comes from the process's own CPU time when Thermo has not watched it longer.", String(format: "%g", window))))
    }

    private func printCulprit(_ c: SlowdownCulprit, index: Int) {
        let style = app.style
        let effect = c.freesKB >= 64 * 1024 ? tr("frees ~%1$@", MemoryFormat.string(kibibytes: c.freesKB)) : ""
        let cpu = c.cpu >= 5 ? String(format: " · %.0f%% CPU", c.cpu) : ""
        print("")
        print(style.bold("\(index). \(c.name)") + style.dim("  " + [effect, cpu.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "· "))].filter { !$0.isEmpty }.joined(separator: " · ")))
        var origin: [String] = c.kind == .agentSessions || c.kind == .heavyApp ? [] : ["PID " + c.pids.prefix(1).map(String.init).joined()]
        if let l = c.launcher { origin.append(c.kind == .orphan ? l : tr("started by %1$@", l)) }
        if let p = c.project, !(c.launcher ?? "").contains(p) { origin.append(p) }
        if !origin.isEmpty { print(style.dim("   " + origin.joined(separator: " · "))) }
        print("   " + c.evidence)
        print("   " + style.yellow(c.guidance))
        for s in c.sessions?.prefix(10) ?? [] { print(style.dim("     " + s)) }
        if let cmd = c.command { print("   " + style.cyan("→ " + cmd)) }
    }

    /// `thermo pulse end PID` on an on-demand system XPC service: SIGTERM, SIGKILL if it is ignored,
    /// then report whether macOS has started a new copy.
    func restartService(_ p: SlowdownProcess) throws {
        guard let identity = ProcessTable.identity(p.pid) else { throw CLIError("PID \(p.pid) is not running") }
        if app.args.has("dry-run") {
            struct Plan: Encodable { let dryRun = true; let action = "restart-service"; let processes: [SlowdownProcess]; let steps: [String] }
            print(Export.json(Plan(processes: [p], steps: ["recheck PID identity, owner and parent (launchd)", "SIGTERM", "wait 3 s", "SIGKILL if still running",
                                                           "confirm it exited", "look for the copy macOS started again"])))
            return
        }
        actionOutput(app.style.bold(tr("About to restart %1$@", SlowdownDiagnosis.friendlyName(p)))
                     + app.style.dim(String(format: "  PID %d · %@ · ", p.pid, Self.size(p.footprintKB)) + Self.duration(p.elapsed)))
        actionOutput(app.style.dim("  " + (p.executable ?? "")))
        actionOutput("  " + tr("This is a system service that macOS starts on demand. It is asked to stop (SIGTERM); if it is still running after 3 seconds it is forced (SIGKILL). macOS starts it again the next time it is needed, and the memory it piled up is given back."))
        actionOutput("  " + app.style.yellow(tr("Whatever is using it at this moment is interrupted.")))
        guard try confirm() else { return }
        let result = SystemService.restart(identity, memoryKB: p.footprintKB)
        actionOutput((result.done ? app.style.green("✓ ") : app.style.red("✗ ")) + result.summary)
        if app.args.has("json") { print(Export.json(result)) }
        if !result.done { throw CLIError("the service was not restarted", exitCode: 3) }
    }

    func end(_ rest: [String]) throws {
        guard !rest.isEmpty, rest.allSatisfy({ Int32($0).map { $0 > 1 } ?? false }) else {
            throw CLIError("usage: thermo pulse end PID [--dry-run] [--yes] [--json]")
        }
        let pids = rest.compactMap { Int32($0) }
        let processes = SlowdownSampler().sample(window: 1)
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var targets: [(SlowdownProcess, ProcessIdentity?)] = []
        for pid in pids {
            guard let p = byPID[pid] else { throw CLIError("PID \(pid) is not running") }
            // The one system process acted on: an on-demand XPC service, restarted by itself.
            if SystemService.restartable(p) {
                guard pids.count == 1 else { throw CLIError("PID \(pid) is a system service; restart it by itself: thermo pulse end \(pid)") }
                try restartService(p)
                return
            }
            guard SlowdownFix.endable(p) else {
                // Root daemons known to come back by themselves: say how the person can restart one.
                if p.uid == 0, let command = SystemDaemon.command(.init(pid: p.pid, uid: p.uid, name: p.name, executable: p.executable, footprintKB: 0)) {
                    throw CLIError(MachinePulse.sentences(SlowdownFix.refusal(p).summary, tr("To restart it yourself: %1$@", command)))
                }
                throw CLIError(SlowdownFix.refusal(p).summary)
            }
            targets.append((p, ProcessTable.identity(pid)))
        }
        if app.args.has("dry-run") {
            struct Plan: Encodable { let dryRun = true; let action = "end"; let processes: [SlowdownProcess]; let steps: [String] }
            print(Export.json(Plan(processes: targets.map(\.0), steps: ["recheck PID identity", "SIGTERM", "wait 5 s", "SIGKILL if still running", "re-measure swap and load"])))
            return
        }
        for (p, _) in targets {
            actionOutput(app.style.bold(tr("About to end %1$@", SlowdownDiagnosis.friendlyName(p)))
                         + app.style.dim(String(format: "  PID %d · %.0f%% CPU · %@ · ", p.pid, p.cpu, Self.size(p.footprintKB)) + Self.duration(p.elapsed)))
            actionOutput(app.style.dim("  " + p.argv.joined(separator: " ").prefix(160)))
        }
        actionOutput("  kill -TERM, then -KILL after 5 s if it does not stop")
        guard try confirm() else { return }
        var results: [SlowdownFix.Result] = []
        for (p, identity) in targets {
            let r = SlowdownFix.end(p, identity: identity)
            results.append(r)
            actionOutput((r.outcome == .stopped || r.outcome == .killed ? app.style.green("✓ ") : app.style.red("✗ ")) + r.summary)
        }
        if let first = results.first, let swapBefore = first.swapBefore, let last = results.last, let swapAfter = last.swapAfter, let loadAfter = last.loadAfter {
            actionOutput(app.style.dim(tr("Swap used: %1$@ → %2$@. One-minute load: %3$@ → %4$@ (load averages take a minute or two to follow).",
                                          MemoryFormat.string(bytes: UInt64(swapBefore)), MemoryFormat.string(bytes: UInt64(swapAfter)),
                                          String(format: "%.1f", first.loadBefore), String(format: "%.1f", loadAfter))))
        }
        if app.args.has("json") { print(Export.json(results)) }
        if results.contains(where: { $0.outcome != .stopped && $0.outcome != .killed }) { throw CLIError("not every process was ended", exitCode: 3) }
    }
}
