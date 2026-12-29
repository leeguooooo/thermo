import AgentCore
@testable import CleanKit
import Darwin
import XCTest

final class ClaudeNapPolicyTests: XCTestCase {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sid = UUID().uuidString
    let now = Date()
    var defaults: UserDefaults { UserDefaults(suiteName: sid)! }
    var policy: ClaudeNapPolicy { .init(directory: folder, defaults: defaults) }
    var process: ProcessIdentity { ProcessTable.identity(getpid())! }

    override func tearDown() {
        defaults.removePersistentDomain(forName: sid)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testUserWinsAndCooldownCannotBeOverridden() throws {
        try policy.updateRequest(for: sid, process: process, keep: true, until: nil)
        XCTAssertTrue(policy.awake(sid, process, at: now))
        policy.setChoice(.allow, for: sid)
        XCTAssertFalse(policy.awake(sid, process, at: now))
        policy.setChoice(.awake, for: sid)
        try policy.updateRequest(for: sid, process: process, keep: false, until: nil)
        XCTAssertTrue(policy.awake(sid, process, at: now))
        policy.setChoice(.follow, for: sid)
        XCTAssertFalse(policy.awake(sid, process, at: now))
        policy.release(sid, process, cooldown: true)
        policy.setChoice(.allow, for: sid)
        XCTAssertTrue(policy.awake(sid, process, at: now.addingTimeInterval(1790)))
        XCTAssertFalse(policy.awake(sid, process, at: now.addingTimeInterval(1810)))
    }

    func testRequestSurvivesNewStoreButNotExpiryOrReusedPID() throws {
        let expiry = now.addingTimeInterval(60)
        try policy.updateRequest(for: sid, process: process, keep: true, until: expiry)
        let restored = ClaudeNapPolicy(directory: folder, defaults: defaults)
        XCTAssertTrue(restored.awake(sid, process, at: now))
        var other = process
        other.started = other.started.addingTimeInterval(15)
        XCTAssertFalse(restored.awake(sid, other, at: now))
        XCTAssertFalse(restored.awake(sid, process, at: expiry))
        restored.prune(now: expiry)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try policy.updateRequest(for: sid, process: other, keep: true, until: nil)
        policy.prune(now: now)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testHandoverSubscriptionsAndPendingDeliveries() throws {
        XCTAssertEqual(ClaudeInbox.listening(root: folder), [])
        for name in ["lark", "idle-subs", "wake-queue"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let handover = folder.appendingPathComponent("lark/put-away.json")
        try Data(#"{"puts":[{"id":"ABC","opening":123}]}"#.utf8).write(to: handover)
        XCTAssertEqual(ClaudeInbox.listening(root: folder), ["abc"])
        try Data("invalid".utf8).write(to: handover)
        XCTAssertNil(ClaudeInbox.listening(root: folder))
        let sub = #"{"target":{"sessionId":"T"},"subscriber":{"sessionId":"S"},"state":"pending","expires":"2099-01-01T01:00:00.000Z"}"#
        try Data(sub.utf8).write(to: folder.appendingPathComponent("idle-subs/sub.json"))
        let queue = #"{"target":{"sessionId":"Q"},"pending":[{}],"inflight":[]}"#
        try Data(queue.utf8).write(to: folder.appendingPathComponent("wake-queue/q.json"))
        XCTAssertEqual(ClaudeInbox.waiting(root: folder, now: now), ["t","s","q"])
    }

    func testListenerDetectsAClosedSenderWithoutConsumingTheMessage() throws {
        let listener = socket(AF_UNIX, SOCK_STREAM, 0), client = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        XCTAssertGreaterThanOrEqual(client, 0)
        let path = "/tmp/tn-" + sid
        defer { close(listener); unlink(path) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let size = socklen_t(addr.sun_len)
        func withAddress(_ body: (UnsafePointer<sockaddr>) -> Int32) -> Int32 {
            withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body) }
        }
        XCTAssertEqual(withAddress { Darwin.bind(listener, $0, size) }, 0)
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertEqual(ClaudeInbox.state(pid: getpid(), path: path), .clear)
        XCTAssertEqual(ClaudeInbox.state(pid: getpid(), path: path + "x"), .unknown)
        guard withAddress({ Darwin.connect(client, $0, size) }) == 0 else { close(client); return XCTFail("connect") }
        var byte: UInt8 = 42
        XCTAssertEqual(write(client, &byte, 1), 1)
        close(client)
        XCTAssertEqual(ClaudeInbox.state(pid: getpid(), path: path), .pending)
        let accepted = accept(listener, nil, nil)
        defer { close(accepted) }
        XCTAssertEqual(ClaudeInbox.state(pid: getpid(), path: path), .pending)
        byte = 0
        XCTAssertEqual(read(accepted, &byte, 1), 1)
        XCTAssertEqual(byte, 42)
        XCTAssertEqual(ClaudeInbox.state(pid: getpid(), path: path), .clear)
    }
}
