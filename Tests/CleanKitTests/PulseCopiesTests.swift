import XCTest
@testable import CleanKit

final class PulseCopiesTests: XCTestCase {
    func testEveryRowNamesTheOtherFoldersOfItsProgramBiggestFirst() {
        let procs = (1...300).map { i in
            MachinePulse.Candidate(pid: pid_t(1_000 + i), uid: getuid(), name: i % 3 == 0 ? "node" : "vim", cpu: 0, memoryKB: i * 10,
                                   details: ProcessDetails(executable: i % 3 == 0 ? "/opt/bin/node" : "/opt/bin/vim", argv: [i % 3 == 0 ? "node" : "vim"], cwd: "/w/\(i)"))
        }
        let rows = MachinePulse.group(procs, byMemory: false, me: 1, limit: nil)
        XCTAssertEqual(rows.count, 300)
        for row in rows {
            let others = rows.filter { $0.name == row.name && $0.id != row.id }.sorted { $0.memoryKB > $1.memoryKB }
            XCTAssertEqual(row.elsewhere?.projects, others.compactMap(\.project))
            XCTAssertEqual(row.elsewhere?.processes, others.count)
            XCTAssertEqual(row.elsewhere?.memoryKB, others.reduce(0) { $0 + $1.memoryKB })
        }
    }
}
