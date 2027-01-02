// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import Foundation
import CoreWLAN
import Network
import Observation

/// What the Mac is doing, read straight from the system.
@available(macOS 26, *)
@Observable @MainActor
final class Vitals {
    struct Memory: Sendable, Equatable {
        var total = 0.0, apps = 0.0, wired = 0.0, compressed = 0.0, cached = 0.0
        var used: Double { apps + wired + compressed }
    }
    /// An app and its share. No path means everything that isn't an app.
    struct Hog: Sendable, Equatable, Identifiable { var name: String, path: String?, amount: Double; var id: String { path ?? "rest" } }
    enum Reach: Equatable { case checking, online(ms: Int), stuck, unplugged }
    struct Speed: Codable, Equatable { var mbps: Double, date: Date }

    static let span = 60                 // lines of network history
    static let beat = 2.0                // seconds each one covers
    static let gib = 1_073_741_824.0

    private(set) var diskTotal = 0.0
    private(set) var diskFree = 0.0
    private(set) var memory = Memory()
    private(set) var cores: [Double] = []
    private(set) var load = 0.0          // all cores, evened out over the last few seconds
    private(set) var heat = ProcessInfo.ThermalState.nominal
    /// Only worth a word when it isn't fine.
    var warmth: String? { switch heat { case .nominal: nil; case .fair: L("getting warm"); case .serious: L("hot and slowed down"); default: L("too hot, slowed down") } }
    private(set) var pressure = 1        // macOS's own verdict on memory: 1 fine, 2 tight, 4 full
    private(set) var down = 0.0
    private(set) var up = 0.0
    private(set) var downs = [Double](repeating: 0, count: span)
    private(set) var ups = [Double](repeating: 0, count: span)
    private(set) var beats = 0           // goes up each time a line of history is added
    private(set) var busiest: [Hog] = []
    private(set) var biggest: [Hog] = []
    private(set) var chattiest: [Hog] = []
    private(set) var signal: Int?        // Wi-Fi strength in dBm; nil on a cable
    private(set) var reach = Reach.checking
    var networkEnabled = true
    private(set) var testing = false
    private(set) var fresh = false       // the speed was measured since the deck opened
    private(set) var speed: Speed? = UserDefaults.standard.data(forKey: "thermo.lastSpeed").flatMap { try? JSONDecoder().decode(Speed.self, from: $0) }

    @ObservationIgnored private let queue = DispatchQueue(label: "dev.thermo.cards.vitals", qos: .utility)
    @ObservationIgnored private let reader = Reader()
    @ObservationIgnored private let trafficReader = Reader()
    @ObservationIgnored private let trafficQueue = DispatchQueue(label: "dev.thermo.cards.net", qos: .utility)
    private var readingTraffic = false
    private var epoch = UUID()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var historyMeter = TrafficMeter()
    @ObservationIgnored private var watching = false

    @ObservationIgnored private var path: NWPathMonitor?
    @ObservationIgnored private var plugged = true
    @ObservationIgnored private var asked = 0.0
    @ObservationIgnored private var asking = false

    private func startPath() {
        let path = NWPathMonitor()
        self.path = path
        path.pathUpdateHandler = { [weak self] p in
            let on = p.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.plugged = on; self?.asked = 0; if !on { self?.reach = .unplugged } } }
        }
        path.start(queue: queue)
    }

    /// Collect only while presented. Never queue another sample behind a stalled reader.
    func watch(_ on: Bool) {
        if on, !watching {
            asked = 0; fresh = false; reach = .checking
            if networkEnabled { startPath() }
            busiest = []; biggest = []; chattiest = []
            memory = Memory(); diskTotal = 0; cores = []
            load = 0; down = 0; up = 0; signal = nil
            historyMeter = TrafficMeter()
            downs = Array(repeating: 0, count: Self.span); ups = downs
        }
        epoch = UUID()
        watching = on
        timer?.invalidate(); timer = nil
        if on { pace(); read() } else {
            path?.cancel(); path = nil
            check?.cancel(); check = nil
            if let speedProcess, speedProcess.isRunning { speedProcess.terminate() }
        }
    }
    private var check: Task<Void, Never>?
    private var reading = false
    func stop() {
        watch(false)
    }


    // MARK: Is the internet there?

    func ready(_ suit: Suit) -> Bool {
        switch suit {
        case .storage: return diskTotal > 0
        case .memory: return memory.total > 0
        case .cpu: return !cores.isEmpty
        case .network: return networkEnabled
        default: return true
        }
    }

    private func knock() {
        let now = ProcessInfo.processInfo.systemUptime
        let wait: Double = if case .online = reach { 20 } else { 3 }
        guard networkEnabled, plugged, !asking, !testing, asked == 0 || now - asked > wait else { return }
        asking = true; asked = now
        var q = URLRequest(url: URL(string: "https://captive.apple.com/hotspot-detect.html")!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 4)
        q.httpShouldHandleCookies = false
        check = Task { @MainActor in
            let session = URLSession(configuration: .ephemeral)
            defer { asking = false; session.finishTasksAndInvalidate() }
            _ = try? await session.data(for: q)             // the first visit includes the handshake; time the second
            guard !Task.isCancelled else { return }
            let start = ProcessInfo.processInfo.systemUptime
            let page = (try? await session.data(for: q)).map { String(decoding: $0.0, as: UTF8.self) }
            guard !Task.isCancelled, plugged else { return }
            reach = page?.contains("Success") == true ? .online(ms: max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))) : .stuck
        }
    }

    /// macOS's own speed test, download only and kept short. It uses real data, so it only runs when asked.
    @ObservationIgnored private var speedProcess: Process?
    func testSpeed() {
        guard watching, networkEnabled, !testing, plugged, reach != .stuck else { return }
        testing = true; fresh = false
        let p = Process(), out = Pipe()
        speedProcess = p
        p.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality"); p.arguments = ["-u", "-M", "6", "-c"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { speedProcess = nil; testing = false; return }
        let generation = epoch
        DispatchQueue.global(qos: .utility).async { [weak self] in
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } }
            let d = out.fileHandleForReading.readDataToEndOfFile()
            let rate = ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["dl_throughput"] as? Double ?? 0
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.speedProcess = nil; self.testing = false; self.asked = 0
                guard generation == self.epoch, rate.isFinite, rate > 0 else { return }
                self.speed = Speed(mbps: rate / 1e6, date: Date()); self.fresh = true
                UserDefaults.standard.set(try? JSONEncoder().encode(self.speed), forKey: "thermo.lastSpeed")
            } }
        }
    }

    private func pace() {
        timer?.invalidate()
        let t = Timer(timeInterval: watching ? 1 : Self.beat, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.read() } }
        t.tolerance = watching ? 0.05 : 0.5
        RunLoop.main.add(t, forMode: .common); timer = t
    }

    private func read() {
        guard watching, !reading else { return }
        reading = true
        let generation = epoch, reader = reader
        queue.async { [weak self] in
            let sample = reader.sample()
            DispatchQueue.main.async {
                guard let self else { return }
                self.reading = false
                if self.watching, generation == self.epoch { self.took(sample) }
            }
        }
        guard networkEnabled, !readingTraffic else { return }
        readingTraffic = true
        let net = trafficReader
        trafficQueue.async { [weak self] in
            let apps = net.talkers(ProcessInfo.processInfo.systemUptime)
            let signal = CWWiFiClient.shared().interface().flatMap { $0.powerOn() && $0.rssiValue() != 0 ? $0.rssiValue() : nil }
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingTraffic = false
                guard self.watching, generation == self.epoch else { return }
                self.signal = signal
                self.chattiest = apps
            }
        }
    }

    private func took(_ s: Reader.Sample) {
        down = s.down; up = s.up
        if let rate = historyMeter.take(s.traffic, at: s.time, interval: Self.beat) {
            downs = downs.dropFirst() + [rate.down]
            ups = ups.dropFirst() + [rate.up]
            beats += 1
        }
        if !s.cores.isEmpty {
            cores = s.cores
            let now = s.cores.reduce(0, +) / Double(s.cores.count)
            load = load == 0 ? now : load * 0.7 + now * 0.3
        }
        memory = s.memory ?? Memory(); diskTotal = s.diskTotal; diskFree = s.diskFree
        pressure = s.pressure; heat = ProcessInfo.processInfo.thermalState
        if !s.busiest.isEmpty { busiest = s.busiest }
        biggest = s.biggest
        knock()
    }
}

/// Everything here runs on one background queue.
@available(macOS 26, *)
private final class Reader: @unchecked Sendable {
    struct Sample: Sendable {
        var time = 0.0, down = 0.0, up = 0.0
        var traffic: TrafficCounters?
        var cores: [Double] = [], memory: Vitals.Memory?, diskTotal = 0.0, diskFree = 0.0
        var pressure = 1
        var busiest: [Vitals.Hog] = [], biggest: [Vitals.Hog] = []
    }
    private var ticks: [(busy: UInt32, idle: UInt32)] = []
    private var net = TrafficMeter()
    private var spent: [pid_t: UInt64] = [:], spentAt = 0.0
    private var names: [pid_t: String?] = [:]
    private var shares: [String: Double] = [:], rest = 0.0
    private var talk: [pid_t: Double] = [:], talkAt = 0.0, chat: [String: Double] = [:]
    private let host = mach_host_self()
    private let tickToNano: Double = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return Double(t.numer) / Double(t.denom) }()

    func sample() -> Sample {
        var s = Sample(); s.time = ProcessInfo.processInfo.systemUptime
        s.traffic = traffic()
        if let rate = net.take(s.traffic, at: s.time) {
            s.down = rate.down; s.up = rate.up
        }
        s.cores = load()

        s.memory = memory()
        if let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            s.diskTotal = Double(v.volumeTotalCapacity ?? 0); s.diskFree = Double(v.volumeAvailableCapacityForImportantUsage ?? 0)
        }
        var level: Int32 = 1, size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { s.pressure = Int(level) }

        (s.busiest, s.biggest) = hogs(s.time, total: s.cores.isEmpty ? 0 : s.cores.reduce(0, +) / Double(s.cores.count))

        return s
    }

    // MARK: Processor

    private func load() -> [Double] {
        var n: natural_t = 0, info: processor_info_array_t?, size: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &n, &info, &size) == KERN_SUCCESS, let info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(size) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        let now = (0..<Int(n)).map { i -> (busy: UInt32, idle: UInt32) in
            func v(_ k: Int32) -> UInt32 { UInt32(bitPattern: info[i * Int(CPU_STATE_MAX) + Int(k)]) }
            return (v(CPU_STATE_USER) &+ v(CPU_STATE_SYSTEM) &+ v(CPU_STATE_NICE), v(CPU_STATE_IDLE))
        }
        defer { ticks = now }
        guard ticks.count == now.count else { return [] }
        return zip(ticks, now).map { a, b in
            let busy = Double(b.busy &- a.busy), idle = Double(b.idle &- a.idle)
            return busy + idle > 0 ? busy / (busy + idle) : 0
        }
    }

    // MARK: Memory

    private func memory() -> Vitals.Memory? {
        var v = vm_statistics64(), n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &v) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(host, HOST_VM_INFO64, $0, &n) } }
        guard ok == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        return .init(total: Double(ProcessInfo.processInfo.physicalMemory),
                     apps: max(0, Double(v.internal_page_count) - Double(v.purgeable_count)) * page,
                     wired: Double(v.wire_count) * page, compressed: Double(v.compressor_page_count) * page,
                     cached: (Double(v.external_page_count) + Double(v.purgeable_count)) * page)
    }

    // MARK: Network

    /// Bytes through the real network ports since the Mac started. Tunnels are left out: their traffic passes through a port too.
    private func traffic() -> TrafficCounters? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &buf, &size, nil, 0) == 0 else { return nil }
        var down: UInt64 = 0, up: UInt64 = 0, at = 0
        buf.withUnsafeBytes { raw in
            while at + MemoryLayout<if_msghdr>.size <= size {
                let h = raw.loadUnaligned(fromByteOffset: at, as: if_msghdr.self)
                guard h.ifm_msglen > 0 else { break }
                if Int32(h.ifm_type) == RTM_IFINFO2, at + MemoryLayout<if_msghdr2>.size <= size {
                    let m = raw.loadUnaligned(fromByteOffset: at, as: if_msghdr2.self)
                    var c = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &c) != nil {
                        let name = String(cString: c)
                        if name.hasPrefix("en") || name.hasPrefix("pdp_ip") { down &+= m.ifm_data.ifi_ibytes; up &+= m.ifm_data.ifi_obytes }
                    }
                }
                at += Int(h.ifm_msglen)
            }
        }
        return TrafficCounters(down: down, up: up)
    }

    // MARK: Which app

    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsible: Responsible? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: Responsible.self) }

    /// The app a process works for, as a path: helpers and web pages count towards the app that started them.
    private func app(_ pid: pid_t) -> String? {
        if let n = names[pid] { return n }
        func path(_ p: pid_t) -> String? {
            var b = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(p, &b, UInt32(b.count)) > 0 else { return nil }
            let s = String(cString: b)
            return s.range(of: ".app/").map { String(s[..<$0.lowerBound]) + ".app" }
        }
        let boss = Self.responsible?(pid) ?? pid
        let n = (boss > 0 ? path(boss) : nil) ?? path(pid)
        names[pid] = .some(n)
        return n
    }
    private func top(_ d: [String: Double], rest: Double = 0, over least: Double) -> [Vitals.Hog] {
        var all = d.map { Vitals.Hog(name: (($0.key as NSString).lastPathComponent as NSString).deletingPathExtension, path: $0.key, amount: $0.value) }
        all.append(.init(name: L("macOS and the rest"), path: nil, amount: rest))
        return Array(all.filter { $0.amount >= least }.sorted { $0.amount > $1.amount }.prefix(3))
    }

    /// Who is on the network. macOS's `nettop` counts bytes per process; two readings give a rate.
    func talkers(_ now: Double) -> [Vitals.Hog] {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nettop"); p.arguments = ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        var seen: [pid_t: Double] = [:], now1: [String: Double] = [:]
        let gap = now - talkAt
        for line in text.split(separator: "\n") {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 4, let a = Double(f[f.count - 3]), let b = Double(f[f.count - 2]), let dot = f[f.count - 4].lastIndex(of: "."), let pid = pid_t(f[f.count - 4][f[f.count - 4].index(after: dot)...]) else { continue }
            seen[pid] = a + b
            if let was = talk[pid], a + b >= was, gap > 0.2, gap < 5 { now1[app(pid) ?? "", default: 0] += (a + b - was) / gap }
        }
        names = names.filter { seen[$0.key] != nil }
        talk = seen; talkAt = now
        for k in Set(chat.keys).union(now1.keys) { chat[k] = (chat[k] ?? 0) * 0.6 + (now1[k] ?? 0) * 0.4 }
        chat = chat.filter { $0.value > 50 }
        return top(chat.filter { !$0.key.isEmpty }, rest: chat[""] ?? 0, over: 500)
    }

    private func hogs(_ now: Double, total: Double) -> ([Vitals.Hog], [Vitals.Hog]) {
        var pids = [pid_t](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        guard n > 0 else { return ([], []) }
        var time: [String: Double] = [:], room: [String: Double] = [:], seen: [pid_t: UInt64] = [:]
        let gap = now - spentAt, cores = Double(ProcessInfo.processInfo.processorCount)
        for pid in pids.prefix(n) where pid > 0 {
            var r = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &r) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
            guard ok == 0, let name = app(pid) else { continue }
            room[name, default: 0] += Double(r.ri_phys_footprint)
            let t = r.ri_user_time &+ r.ri_system_time; seen[pid] = t
            if let was = spent[pid], t >= was, gap > 0.2, gap < 5 { time[name, default: 0] += Double(t - was) * tickToNano / 1e9 / gap / cores }
        }
        spent = seen; spentAt = now
        names = names.filter { seen[$0.key] != nil }
        // One reading is jumpy; the list should not reshuffle every second.
        if gap > 5 { shares = [:] }
        let first = shares.isEmpty
        for k in Set(shares.keys).union(time.keys) { shares[k] = first ? time[k] ?? 0 : (shares[k] ?? 0) * 0.65 + (time[k] ?? 0) * 0.35 }
        shares = shares.filter { $0.value > 0.0005 }
        rest = first ? max(0, total - time.values.reduce(0, +)) : rest * 0.65 + max(0, total - time.values.reduce(0, +)) * 0.35
        return (time.isEmpty ? [] : top(shares, rest: rest, over: 0.005), top(room, over: 5e7))
    }
}
