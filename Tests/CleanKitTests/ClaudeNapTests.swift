import AgentCore
@testable import CleanKit
import XCTest

final class ClaudeNapTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let session = UUID().uuidString
    var identity: ProcessIdentity {
        .init(pid: 12345, uid: getuid(), started: start, executable: "/fixture/claude")
    }

    func row(status: String = "idle", kind: String = "interactive", prompted: Double? = nil) -> ClaudeNap.Registration {
        let ms = start.timeIntervalSince1970 * 1000
        return .init(pid: identity.pid, sessionId: session, kind: kind, entrypoint: "cli",
                     status: status, statusUpdatedAt: ms, startedAt: ms, promptedAt: prompted, name: nil, cwd: nil)
    }

    func testOnlyIdleInteractiveSessionsWithMatchingStartTime() {
        let now = start.addingTimeInterval(1800)
        XCTAssertTrue(row().idle(identity, at: now))
        XCTAssertFalse(row().idle(identity, at: now.addingTimeInterval(-1)))
        for status in ["busy", "shell", "waiting", "unknown"] {
            XCTAssertFalse(row(status: status).idle(identity, at: now))
        }
        XCTAssertFalse(row(kind: "background").idle(identity, at: now))
        XCTAssertFalse(row(prompted: now.timeIntervalSince1970 * 1000).idle(identity, at: now))
        var recycled = identity
        recycled.started = now
        XCTAssertFalse(row().idle(recycled, at: now))
    }

    func testSwitchMoveAndMissingPaneAllWake() {
        func pane(_ visible: Bool, _ window: String = "A", _ pid: Int32 = 12345) -> RexClaude {
            .init(block: "pane", window: window, label: "fixture", visible: visible, pid: pid)
        }
        let entry = ClaudeNap.Entry(pane: pane(false), process: identity, session: session, title: "test", since: start)
        func hidden(_ p: RexClaude?) -> Bool {
            ClaudeNap.stillHidden(entry, in: .init(server: 100, blocks: p.map { [$0.block: $0] } ?? [:]))
        }
        XCTAssertTrue(hidden(pane(false)))
        XCTAssertFalse(hidden(pane(true)))
        XCTAssertFalse(hidden(pane(false, "B")))
        XCTAssertFalse(hidden(pane(false, "A", 9999)))
        XCTAssertFalse(hidden(nil))
    }

    func testUnknownWorkersKeepSessionAwake() {
        XCTAssertFalse(ClaudeNap.passive([]))
        XCTAssertFalse(ClaudeNap.passive(["/bin/sh","-c","make test"]))
        XCTAssertFalse(ClaudeNap.passive(["claude", "--print"]))
        XCTAssertTrue(ClaudeNap.passive(["/bin/iphone-use-mcp"]))
        XCTAssertTrue(ClaudeNap.passive(["node", "codegraph", "serve", "--mcp"]))
    }
}
