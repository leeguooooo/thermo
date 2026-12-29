import AgentCore
import Darwin
import Foundation

/// The bundled CLI only resumes processes. Each heartbeat replaces the full set
/// of leases. A hung UI, crashed app or broken IPC must fail towards running.
package final class ClaudeWakeGuard {
    private var child: Process?
    private var fd: Int32 = -1
    private let executable: URL
    package init(executable: URL) { self.executable = executable }
    deinit { closeChannel() }

    package static func resume(_ id: ProcessIdentity) -> Bool {
        guard id.pid > 1, id.uid == getuid(), id.uid != 0, id.executable.hasSuffix("/claude"),
              ProcessTable.identity(id.pid) == id else { return false }
        return kill(id.pid, SIGCONT) == 0
    }

    private func connect() -> Bool {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { return false }
        let input = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { try? input.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--claude-wake-guard"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { close(pair[0]); return false }
        fd = pair[0]
        child = process
        return true
    }

    package func closeChannel() {
        if fd >= 0 {
            var end: UInt8 = 0
            _ = send(fd, &end, 1, MSG_DONTWAIT)
            close(fd)
            fd = -1
        }
        child = nil
    }

    private static func readable(_ socket: Int32, timeout: Int32) -> Bool {
        var p = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, timeout) == 1 && (p.revents & Int16(POLLIN)) != 0
    }

    package func arm(_ ids: [ProcessIdentity]) -> Bool {
        if ids.isEmpty { closeChannel(); return true }
        guard (fd >= 0 || connect()), child?.isRunning == true,
              let data = try? PropertyListEncoder().encode(ids), data.count < 32768,
              data.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }) == data.count,
              Self.readable(fd, timeout: 1500) else { return false }
        var ack: UInt8 = 0
        return recv(fd, &ack, 1, MSG_DONTWAIT) == 1 && ack == 1
    }

    package static func run() {
        let parent = getppid()
        guard parent > 1, getuid() != 0 else { return }
        var leases: [ProcessIdentity] = []
        defer { for id in leases { _ = resume(id) } }
        var bytes = [UInt8](repeating: 0, count: 32768)
        while readable(STDIN_FILENO, timeout: 10000), getppid() == parent {
            let n = recv(STDIN_FILENO, &bytes, 32768, MSG_DONTWAIT)
            guard n > 1, n < 32768,
                  let next = try? PropertyListDecoder().decode([ProcessIdentity].self, from: Data(bytes.prefix(n))) else { return }
            leases = next
            var ack: UInt8 = 1
            guard send(STDIN_FILENO, &ack, 1, MSG_DONTWAIT) == 1 else { return }
        }
    }
}
