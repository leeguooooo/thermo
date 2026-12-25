import CleanKit
import Foundation

/// Uses the same collection and grouping as the app; read-only and has no stop actions.
struct MemoryCommand {
    let app: App
    struct Report: Encodable {
        let system: MemoryBreakdown?
        /// Who to act on first and how, from the slowdown diagnosis.
        let verdict: String
        let culprits: [SlowdownCulprit]
        let inventory: MemoryInventory
        /// Programs that keep growing; `leak` is set when the growth also looks like a leak.
        let suspects: [MemorySuspect]
        /// Processes of root and other users, which `inventory` cannot read; sizes as `top` rounds them.
        let systemProcesses: SystemMemory
    }
    func run(_ rest: [String]) throws {
        guard rest.isEmpty else { throw CLIError("usage: thermo memory [--json]") }
        let system = SystemMemory.recent()
        let diagnosis = SlowdownDiagnosis.live(SlowdownSampler().sample(window: 1), systemMemory: { system })
        let inventory = MemoryInventory.collect()
        // The app records program footprints; the same readings decide growth and leaks here.
        let history = ProgramMemoryHistory().records(since: Date().addingTimeInterval(-PulseHistory.keep))
        let report = Report(system: MemoryBreakdown.read(), verdict: diagnosis.headline, culprits: diagnosis.culprits.filter { $0.freesKB >= 64 * 1024 || $0.kind == .systemDaemon },
                            inventory: inventory, suspects: MemorySuspects.find(programs: inventory.programs.map(\.historyEntry), history: history),
                            systemProcesses: system)
        if app.args.has("json") {
            print(Export.json(report))
            return
        }
        // The answer first: who to act on and how; the table is the evidence.
        print(app.style.bold(report.verdict))
        for c in report.culprits {
            print("  " + app.style.bold(c.name) + (c.freesKB >= 64 * 1024 ? app.style.dim("  " + tr("frees ~%1$@", MemoryFormat.string(kibibytes: c.freesKB))) : ""))
            if c.kind == .systemDaemon { print("    " + c.evidence) }
            print("    " + app.style.yellow(c.guidance))
            if let cmd = c.command { print("    " + app.style.cyan("→ " + cmd)) }
        }
        print("")
        print(report.system?.summary ?? tr("Memory pressure could not be read. Refresh before taking action."))
        print(tr("Memory footprint") + " / " + tr("Resident memory"))
        for program in report.inventory.programs.prefix(20) {
            let estimated = program.memoryMetric == .residentEstimate
            let footprint = program.memoryMetric == .unavailable || program.memoryMetric == .mixed ? "—" : (estimated ? "≈ " : "") + MemoryFormat.string(kibibytes: program.memoryKB)
            print("\(program.name) ×\(program.processCount)  \(footprint) / \(program.residentKB.map { MemoryFormat.string(kibibytes: $0) } ?? "—")")
            for context in program.contexts {
                let service = !(context.parts ?? []).isEmpty && (context.parts ?? []).allSatisfy { $0.restartableService == true }
                print("  \(context.project ?? context.app ?? tr("Unknown project")) · PID \(context.pids.map(String.init).joined(separator: ", "))"
                      + (service ? " · " + tr("system service, macOS restarts it on demand") + (context.pids.count == 1 ? app.style.cyan("  → thermo pulse end \(context.pids[0])") : "") : ""))
            }
            if let resident = program.residentKB,
               MemoryGap.outOfRAMKB(footprintKB: program.memoryKB, residentKB: resident, metric: program.memoryMetric) != nil {
                print("  " + app.style.dim(MemoryGap.text(footprintKB: program.memoryKB, residentKB: resident)))
            }
            if let leak = report.suspects.first(where: { $0.id == program.id })?.leakText { print("  " + app.style.yellow(leak)) }
        }
        if !system.available { print(app.style.yellow(SystemMemory.unavailableText)) }
        else if !system.listed.isEmpty {
            print(tr("Processes of root and other users (Thermo does not end them)"))
            for p in system.listed.prefix(10) { print("  \(p.name) · PID \(p.pid) · \(p.user) · \(p.sizes)") }
        }
        print(tr("Memory footprint is Activity Monitor's Memory column: what a program is charged for, compressed memory included, some of which may be in swap. Adding programs up gives neither the used memory above nor the swap size; resident memory counts shared pages and cannot be subtracted from footprint to get swap. A footprint far above resident memory still means most of it has been compressed or moved to swap."))
        if !report.inventory.available { throw CLIError("process inventory unavailable") }
    }
}
