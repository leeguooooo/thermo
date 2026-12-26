import AgentCore
import Darwin
import Foundation

/// Every listening TCP socket and bound UDP socket of this user's processes, from one `lsof` run.
/// `ProcessListeners` answers the same question for one process; addresses are read by the same rules.
public struct ListeningSockets: Sendable, Equatable {
    public enum Transport: String, Sendable, Hashable, CaseIterable { case tcp = "TCP", udp = "UDP" }
    public struct Socket: Sendable, Hashable {
        public var pid: Int32
        public var transport: Transport
        public var endpoint: ProcessListeners.Endpoint
        public init(pid: Int32, transport: Transport, endpoint: ProcessListeners.Endpoint) {
            self.pid = pid; self.transport = transport; self.endpoint = endpoint
        }
    }
    public var sockets: [Socket]
    /// False when the query itself failed; an empty list then means nothing.
    public var available: Bool
    /// False when output was cut short or a record could not be read.
    public var complete: Bool

    public init(sockets: [Socket], available: Bool = true, complete: Bool = true) {
        self.sockets = sockets; self.available = available; self.complete = available && complete
    }

    public static func capture(cancelled: () -> Bool = { false }) -> ListeningSockets {
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("LSOF") { environment.removeValue(forKey: key) }
        environment["LC_ALL"] = "C"
        return parse(CommandRunner.run("/usr/sbin/lsof",
            arguments: ["-nP", "-a", "-u", String(getuid()), "-iTCP", "-iUDP", "-sTCP:LISTEN", "-F0pftPn"],
            environment: environment, timeout: 10, outputLimit: 4_194_304, input: .nullDevice, separateError: true, cancelled: cancelled))
    }

    /// A damaged record is left out and reported through `complete`; it never becomes a guess.
    public static func parse(_ result: CommandRunner.Result) -> ListeningSockets {
        let finished = !result.timedOut && !result.cancelled && !result.truncated
        // lsof answers 1 when nothing matched.
        guard result.status == 0 || result.status == 1 || !finished else { return .init(sockets: [], available: false) }
        if result.output.isEmpty { return .init(sockets: [], available: finished) }
        var complete = finished
        var fields = result.output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        // The text after the last NUL is a bare newline, or a field that was cut off.
        if let last = fields.popLast(), !last.allSatisfy(\.isNewline) { complete = false }
        var pid: Int32?, inFile = false, family: String?, transport: String?, name: String?
        var seen = Set<Socket>(), sockets: [Socket] = []
        func finish() {
            defer { inFile = false; family = nil; transport = nil; name = nil }
            guard inFile else { return }
            guard let pid, let family, let name, let kind = transport.flatMap(Transport.init(rawValue:)) else { complete = false; return }
            // A UDP socket with a peer, or one not bound to a port, is a client rather than an open port.
            if kind == .udp, name.contains("->") || name == "*:*" { return }
            guard let endpoint = ProcessListeners.endpoint(name, family: family) else { complete = false; return }
            let socket = Socket(pid: pid, transport: kind, endpoint: endpoint)
            if seen.insert(socket).inserted { sockets.append(socket) }
        }
        for raw in fields {
            let field = raw.drop(while: \.isNewline)
            guard let key = field.first else { continue }
            let value = String(field.dropFirst())
            switch key {
            case "p":
                finish()
                pid = value.allSatisfy({ $0.isASCII && $0.isNumber }) ? Int32(value).flatMap { $0 > 0 ? $0 : nil } : nil
                if pid == nil { complete = false }
            case "f": finish(); inFile = true
            case "t": family = value
            case "P": transport = value
            case "n": name = value
            default: complete = false
            }
        }
        finish()
        return .init(sockets: sockets, complete: complete)
    }
}
