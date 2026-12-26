import CleanKit
import Darwin
import XCTest
import ThermoKit

final class MenuLiveSamplerTests: XCTestCase {
    private func ticks(busy: UInt32, idle: UInt32) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: Int(CPU_STATE_MAX))
        result[Int(CPU_STATE_USER)] = busy
        result[Int(CPU_STATE_IDLE)] = idle
        return result
    }
    func testOnlySelectedResourcesAreReadAndStoppingClearsBaselines() {
        let s = MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var cpuReads = 0, memoryReads = 0, networkReads = 0
        s.readCPU = { cpuReads += 1; return [10, 0, 0, 10] }
        s.readMemory = { memoryReads += 1; return 100 }
        s.readNetwork = { networkReads += 1; return ["en0": .init(received: 100, sent: 100)] }
        _ = s.sample(metrics: [.cpuUsage, .memory, .download, .upload], now: 1)
        _ = s.sample(metrics: [.fan, .power], now: 2)
        XCTAssertEqual(cpuReads, 1); XCTAssertEqual(memoryReads, 1); XCTAssertEqual(networkReads, 1)
        let restarted = s.sample(metrics: [.cpuUsage, .upload], now: 3)
        XCTAssertNil(restarted.cpu); XCTAssertNil(restarted.upload)
        XCTAssertEqual(networkReads, 2) // download + upload share a single read
    }

    func testCPUShowsBusyShareAndRejectsResetOrWrap() {
        let s = MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var ticks = self.ticks(busy: 100, idle: 100)
        s.readCPU = { ticks }
        XCTAssertNil(s.sample(metrics: [.cpuUsage], now: 1).cpu)
        ticks = self.ticks(busy: 130, idle: 110)
        XCTAssertEqual(s.sample(metrics: [.cpuUsage], now: 2).cpu, 75)
        ticks = self.ticks(busy: 1, idle: 1)
        XCTAssertNil(s.sample(metrics: [.cpuUsage], now: 3).cpu)
        ticks = self.ticks(busy: .max, idle: .max)
        _ = s.sample(metrics: [.cpuUsage], now: 4)
        ticks = self.ticks(busy: 2, idle: 2)
        XCTAssertNil(s.sample(metrics: [.cpuUsage], now: 5).cpu)
    }

    func testWakeAndLongGapRequireFreshBaselines() {
        let s = MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var counter: UInt64 = 100
        var tick: UInt32 = 100
        s.readCPU = { [tick, 0, 0, tick] }
        s.readNetwork = { ["en0": .init(received: counter, sent: counter)] }
        _ = s.sample(metrics: [.cpuUsage, .download], now: 1)
        counter += 10; tick += 10
        s.reset()
        let afterWake = s.sample(metrics: [.cpuUsage, .download], now: 2)
        XCTAssertNil(afterWake.cpu); XCTAssertNil(afterWake.download)
        counter += 10; tick += 10
        let gap = s.sample(metrics: [.cpuUsage, .download], now: 40)
        XCTAssertNil(gap.cpu); XCTAssertNil(gap.download)
    }

    func testNetworkRatesRejectInterfaceChangeResetAndWrap() {
        let s = MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var name = "en0:1", rx: UInt64 = 100, tx: UInt64 = 200
        s.readNetwork = { [name: .init(received: rx, sent: tx)] }
        XCTAssertNil(s.sample(metrics: [.download, .upload], now: 1).download)
        rx = 300; tx = 600
        let rate = s.sample(metrics: [.download, .upload], now: 3)
        XCTAssertEqual(rate.download, 100); XCTAssertEqual(rate.upload, 200)
        name = "en0:2"; rx = 400; tx = 800
        XCTAssertNil(s.sample(metrics: [.download], now: 4).download)
        rx = 1
        XCTAssertNil(s.sample(metrics: [.download], now: 5).download)
        rx = .max; tx = .max
        _ = s.sample(metrics: [.download], now: 6)
        rx = 0; tx = 0
        XCTAssertNil(s.sample(metrics: [.download], now: 7).download)
    }

    /// The low 32 bits agree with getifaddrs; the counters themselves go on past 4 GiB.
    func testInterfaceBytesAre64BitAndMatchTheSystemsLowBits() throws {
        XCTAssertNil(MenuLiveSampler.linkBytes(index: 0))
        var list: UnsafeMutablePointer<ifaddrs>?
        XCTAssertEqual(getifaddrs(&list), 0)
        defer { freeifaddrs(list) }
        var checked = 0
        for entry in sequence(first: try XCTUnwrap(list), next: { $0.pointee.ifa_next }) {
            guard entry.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = entry.pointee.ifa_data else { continue }
            let low = data.assumingMemoryBound(to: if_data.self).pointee
            let name = String(cString: entry.pointee.ifa_name)
            guard let full = MenuLiveSampler.linkBytes(index: if_nametoindex(entry.pointee.ifa_name)) else { continue }
            // Traffic goes on between the two reads, and macOS rounds the 32-bit values to 1 KiB.
            for (wide, narrow) in [(full.received, low.ifi_ibytes), (full.sent, low.ifi_obytes)] {
                let ahead = UInt32(truncatingIfNeeded: wide) &- narrow
                XCTAssertTrue(ahead < 64 << 20 || ahead > .max - 1024, "\(name): \(wide) and \(narrow)")
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0)
    }

    func testSpeedSurvivesCrossing4GiB() {
        let s = MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var bytes: UInt64 = 1 << 32 - 1000
        s.readNetwork = { ["en0": .init(received: bytes, sent: 0)] }
        _ = s.sample(metrics: [.download], now: 1)
        bytes += 2000
        XCTAssertEqual(s.sample(metrics: [.download], now: 3).download, 1000)
    }

    func testFailedAndEmptyReadsDoNotBecomeZeroOrReuseOldBaseline() {
        let s = MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var counters: [String: MenuLiveSampler.Network]? = ["en0": .init(received: 1, sent: 1)]
        var ticks: [UInt32]? = [1, 0, 0, 1]
        s.readNetwork = { counters }; s.readCPU = { ticks }; s.readMemory = { nil }
        _ = s.sample(metrics: [.cpuUsage, .download], now: 1)
        counters = nil; ticks = nil
        let failed = s.sample(metrics: [.cpuUsage, .download, .memory], now: 2)
        XCTAssertNil(failed.cpu); XCTAssertNil(failed.download); XCTAssertNil(failed.memory)
        counters = ["en0": .init(received: 20, sent: 20)]; ticks = [20, 0, 0, 20]
        let recovered = s.sample(metrics: [.cpuUsage, .download], now: 3)
        XCTAssertNil(recovered.cpu); XCTAssertNil(recovered.download)
        counters = [:]
        XCTAssertNil(s.sample(metrics: [.download], now: 4).download)
    }
    func testIndependentConsumersKeepSeparateBaselinesWhenOneResetsOrChangesMetrics() {
        let menu=MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        let panel=MenuLiveSampler(readCPU:QuickLoad.cpuTicks,cpuPercent:QuickLoad.cpuPercent)
        var tick:UInt32=100,network:UInt64=100
        for sampler in [menu,panel]{sampler.readCPU={ self.ticks(busy:tick,idle:tick) };sampler.readNetwork={ ["en0":.init(received:network,sent:network)] }}
        _=menu.sample(metrics:[.cpuUsage,.download],now:1)
        _=panel.sample(metrics:[.cpuUsage,.download],now:1)
        menu.reset();_=menu.sample(metrics:[.fan],now:2)
        tick+=20;network+=200
        let preserved=panel.sample(metrics:[.cpuUsage,.download],now:3)
        XCTAssertEqual(preserved.cpu,50);XCTAssertEqual(preserved.download,100)
        let firstAgain=menu.sample(metrics:[.cpuUsage,.download],now:3)
        XCTAssertNil(firstAgain.cpu);XCTAssertNil(firstAgain.download)
    }

}
