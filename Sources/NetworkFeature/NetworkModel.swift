import AgentCore
import CleanKit
import Foundation
import NativeFeatureAPI
import ThermoL10n
import ThermoUI

/// Keeps the ledger off the main actor. A sample from a run that was stopped meanwhile is refused.
private final class TrafficBook: @unchecked Sendable {
    private let lock = NSLock()
    private let lookup: TrafficLookup
    private var ledger = TrafficLedger()
    private var run: UUID?
    init(lookup: TrafficLookup) { self.lookup = lookup }

    func begin() -> UUID {
        lock.lock(); defer { lock.unlock() }
        let value = UUID()
        run = value; ledger.rebase()
        return value
    }
    func end(clear: Bool) {
        lock.lock(); defer { lock.unlock() }
        run = nil
        if clear { ledger = TrafficLedger() }
    }
    func accepts(_ value: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return run == value }
    func apply(_ block: TrafficBlock, at uptime: UInt64, run value: UUID) -> TrafficSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard run == value else { return nil }
        return ledger.apply(block, at: uptime, lookup: lookup)
    }
}

@MainActor final class NetworkModel: ObservableObject {
    typealias EndProcess = @Sendable (SlowdownProcess, ProcessIdentity) -> SlowdownFix.Result

    @Published private(set) var traffic: TrafficSnapshot?
    @Published private(set) var trafficFailed = false
    @Published private(set) var ports: PortReading?
    @Published private(set) var portsFailed = false
    @Published private(set) var readingPorts = false
    /// Processes that were asked to stop and have not answered yet.
    @Published private(set) var ending: Set<Int32> = []
    @Published var notice: String?

    let work = FeatureTasks()
    private let source: any TrafficSampling
    private let book: TrafficBook
    private let readPorts: @Sendable () -> PortReading?
    private let endProcess: EndProcess
    private let portInterval: TimeInterval
    private var pageLeases = SamplingLeases()
    private var portLeases = SamplingLeases()
    private var run: UUID?
    private var portTimer: Timer?
    private var portsStale = false

    init(enabled: @escaping () -> Bool = { true }, source: any TrafficSampling = NettopSource(), lookup: TrafficLookup = .live,
         portInterval: TimeInterval = 5,
         readPorts: @escaping @Sendable () -> PortReading? = { PortReading.capture(cancelled: { Task.isCancelled }) },
         endProcess: @escaping EndProcess = { SlowdownFix.end($0, identity: $1) }) {
        self.source = source; book = TrafficBook(lookup: lookup); self.portInterval = portInterval
        self.readPorts = readPorts; self.endProcess = endProcess
        work.enabled = enabled
    }

    var samplingActive: Bool { run != nil || portTimer != nil }

    // MARK: Traffic

    func setVisible(_ active: Bool, owner: UUID) {
        pageLeases.set(owner, active: active)
        if active { startTraffic(); return }
        // Changing tabs replaces the page: its successor appears within the same turn.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.pageLeases.active else { return }
            self.stopTraffic()
        }
    }

    /// The page is gone, not just covered: the totals start again next time.
    func pageClosed() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.pageLeases.active else { return }
            self.stopTraffic()
            self.forget()
        }
    }

    func retryTraffic() {
        guard trafficFailed, pageLeases.active else { return }
        startTraffic()
    }

    private func startTraffic() {
        guard work.acceptsWork, run == nil else { return }
        trafficFailed = false
        let token = book.begin(), book = book
        run = token
        source.start { [weak self] event in
            switch event {
            case let .block(block, uptime):
                guard let snapshot = book.apply(block, at: uptime, run: token) else { return }
                DispatchQueue.main.async { self?.receive(snapshot, run: token) }
            case .failed:
                DispatchQueue.main.async { self?.failed(run: token) }
            }
        }
    }

    private func receive(_ snapshot: TrafficSnapshot, run token: UUID) {
        guard run == token, work.acceptsWork else { return }
        traffic = snapshot
    }

    private func failed(run token: UUID) {
        guard run == token else { return }
        run = nil
        book.end(clear: false)
        trafficFailed = true
    }

    private func stopTraffic() {
        guard run != nil else { return }
        run = nil
        book.end(clear: false)
        source.stop()
    }

    private func forget() {
        book.end(clear: true)
        traffic = nil; trafficFailed = false; ports = nil; portsFailed = false; notice = nil
    }

    // MARK: Ports

    func setPortsVisible(_ active: Bool, owner: UUID) {
        portLeases.set(owner, active: active)
        if portLeases.active { startPorts() } else { stopPorts() }
    }

    private func startPorts() {
        guard work.acceptsWork, portTimer == nil else { return }
        portTimer = Timer.scheduledTimer(withTimeInterval: portInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPorts() }
        }
        refreshPorts()
    }

    private func stopPorts() { portTimer?.invalidate(); portTimer = nil }

    func refreshPorts() {
        guard work.acceptsWork, portTimer != nil else { return }
        guard !readingPorts else { portsStale = true; return }
        readingPorts = true
        portsStale = false
        let read = readPorts
        work.run(priority: .utility, onSkipped: { [weak self] in self?.readingPorts = false }) { [weak self] in
            let reading = read()
            await self?.finishPorts(reading)
        }
    }

    private func finishPorts(_ reading: PortReading?) {
        readingPorts = false
        guard work.acceptsWork, pageLeases.active || portTimer != nil else { return }
        if let reading { ports = reading; portsFailed = false } else { portsFailed = true }
        if portsStale { refreshPorts() }
    }

    /// Only after the person confirmed this very process. `SlowdownFix.end` checks the identity and the rules
    /// again before each signal and writes the result to History.
    func end(_ port: ListeningPort) {
        guard work.acceptsWork else { notice = tr("This feature is switched off."); return }
        let pid = port.identity.pid
        guard port.endable, !ending.contains(pid) else { return }
        ending.insert(pid)
        notice = nil
        let end = endProcess, process = port.process, identity = port.identity, name = port.name
        work.run(priority: .userInitiated, onSkipped: { [weak self] in self?.ending.remove(pid) }) { [weak self] in
            let result = end(process, identity)
            await self?.ended(result, name: name)
        }
    }

    private func ended(_ result: SlowdownFix.Result, name: String) {
        ending.remove(result.pid)
        switch result.outcome {
        case .stopped: notice = tr("%1$@ (PID %2$@) has stopped.", name, String(result.pid))
        case .killed: notice = tr("%1$@ (PID %2$@) did not stop when asked and was forced to quit.", name, String(result.pid))
        case .stillRunning, .changed, .refused: notice = result.summary
        }
        refreshPorts()
    }

    // MARK: Lifetime

    func retireVisibility() {
        pageLeases = SamplingLeases(); portLeases = SamplingLeases()
        stopTraffic(); stopPorts()
    }

    func stopFeature() { retireVisibility(); work.stop() }

    func finishFeatureStop() async {
        await source.finish()
        await work.finish()
        forget()
        readingPorts = false; ending = []
    }
}
