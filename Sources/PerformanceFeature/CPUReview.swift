import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

struct CPUReview {
    let reading: ComputeActivity
    let mean: Double?
    let sustained: Bool
    let duration: Int

    /// Readings come every 2 s; a longer silence ends a busy streak and cuts the chart line.
    static let maximumInterval: TimeInterval = 6

    /// The busy streak reads the whole history; the mean covers `shown`, the range on the chart.
    init(_ reading: ComputeActivity, history: [ComputeModel.Point], shown: [ComputeModel.Point]? = nil) {
        self.reading = reading
        let samples = (shown ?? history).compactMap(\.cpu)
        mean = samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)
        var start = reading.sampled
        for sample in history.reversed() {
            guard let rate = sample.cpu, rate >= 85, start.timeIntervalSince(sample.time) <= Self.maximumInterval else { break }
            start = sample.time
        }
        duration = max(0, Int(reading.sampled.timeIntervalSince(start)))
        sustained = duration >= 30
    }

    var busy: Bool { (reading.cpu ?? 0) >= 85 }
    var color: Color { sustained ? Theme.danger : busy ? Theme.caution : Theme.good }
    var coreCount: String {
        guard let cpu = reading.cpu else { return "—" }
        return String(format: "%.1f / %d", cpu * Double(reading.cores) / 100, reading.cores)
    }
    var title: String {
        if sustained { return tr("CPU has been busy for %1$@ seconds", String(duration)) }
        return busy ? tr("High CPU in this sample") : tr("CPU has room for more work")
    }
    var explanation: String {
        var lines: [String] = []
        if let sim = reading.simulator, sim.cpu >= 100 {
            lines.append(tr("Simulator (launchd_sim %1$@): %2$@ processes using %3$@ logical CPUs.",
                            String(sim.launchPID), String(sim.processCount), String(format: "%.1f", sim.cpu / 100)))
            if let app = sim.installingApp { lines.append(tr("Installing %1$@.", app)) }
            if let owner = sim.installerOwner { lines.append(tr("Installer source: %1$@.", owner)) }
        }
        for job in reading.parallelTasks ?? [] {
            lines.append(tr("%1$@ (PID %2$@): %3$@ direct workers, descendants using %4$@ logical CPUs.",
                            job.name, String(job.pid), String(job.workers), String(format: "%.1f", job.cpu / 100)))
        }
        if lines.isEmpty, let top = reading.programs.max(by: { ($0.cpu ?? 0) < ($1.cpu ?? 0) }),
           let rate = top.cpu, rate >= 20 {
            lines.append(tr("%1$@ has the highest measured share of the Mac at %2$@%%.",
                            top.name, String(format: "%.1f", rate / Double(max(1, reading.cores)))))
        }
        lines.append(busy ? tr("Check running tasks before stopping anything. Stagger parallel work if possible.")
                          : tr("If the Mac still feels slow, check memory pressure and disk activity."))
        return lines.joined(separator: " ")
    }
}
