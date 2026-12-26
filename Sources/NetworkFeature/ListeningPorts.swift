import AgentCore
import AgentDoctor
import CleanKit
import Foundation

/// One port held open by one process; IPv4 and IPv6 addresses of the same port are one row.
struct ListeningPort: Identifiable, Equatable, Sendable {
    var transport: ListeningSockets.Transport
    var port: UInt16
    var endpoints: [ProcessListeners.Endpoint]
    var process: SlowdownProcess
    /// Read with the port; ending the process needs exactly this one to be alive still.
    var identity: ProcessIdentity
    var name: String
    var folder: String?
    /// The user's own command-line program: not a system process, an app, an AI agent session or Thermo.
    var endable: Bool

    var id: String { "\(transport.rawValue):\(port):\(identity.pid):\(identity.started.timeIntervalSince1970)" }
    var app: String? { process.app }
    var reachableFromNetwork: Bool { endpoints.contains { $0.addressKind != .loopback } }

    /// The name or address this Mac reaches the port by.
    var localHost: String? {
        if endpoints.contains(where: { $0.addressKind != .specifiedAddress }) { return "localhost" }
        // A link-local address only works with its interface, which a URL cannot carry.
        guard let endpoint = endpoints.first(where: { !$0.address.contains("%") }) else { return nil }
        return endpoint.family == "IPv6" ? "[\(endpoint.address)]" : endpoint.address
    }
    var address: String? { localHost.map { "\($0):\(port)" } }
    var url: URL? { transport == .tcp ? address.flatMap { URL(string: "http://" + $0) } : nil }

    /// "3000" and ":3000" find ports starting with 3000, or that PID; other text looks in the program and its folder.
    func matches(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        let digits = text.hasPrefix(":") ? String(text.dropFirst()) : text
        if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return String(port).hasPrefix(digits) || (digits == text && String(identity.pid) == digits)
        }
        return [name, process.name, folder ?? "", transport.rawValue].contains { $0.localizedCaseInsensitiveContains(text) }
    }
}

struct PortReading: Equatable, Sendable {
    var ports: [ListeningPort]
    var sampled: Date
    /// False when part of the answer was missing or unreadable.
    var complete: Bool

    /// Nil when the ports could not be read at all.
    static func capture(cancelled: () -> Bool = { false }) -> PortReading? {
        let asked = Date()
        return make(ListeningSockets.capture(cancelled: cancelled), asked: asked,
                    identity: ProcessTable.identity, details: ProcessTable.details)
    }

    /// `asked` is when the list was requested. A process that started later cannot be the one that was listed:
    /// its PID was reused, so its row is left out.
    static func make(_ sockets: ListeningSockets, asked: Date, sampled: Date = Date(),
                     identity: (Int32) -> ProcessIdentity?, details: (Int32) -> ProcessDetails) -> PortReading? {
        guard sockets.available else { return nil }
        var ports: [ListeningPort] = []
        for (pid, held) in Dictionary(grouping: sockets.sockets, by: \.pid) {
            guard let before = identity(pid), before.started <= asked else { continue }
            let info = details(pid)
            guard identity(pid) == before else { continue }
            let process = SlowdownProcess(pid: pid, ppid: 1, uid: before.uid, name: (before.executable as NSString).lastPathComponent,
                                          executable: before.executable, argv: info.argv, cwd: info.cwd, started: before.started)
            let name = SlowdownDiagnosis.friendlyName(process), endable = SlowdownFix.endable(process)
            let folder = ProjectFolder.shown(info.cwd, executable: before.executable)
            struct Slot: Hashable { var transport: ListeningSockets.Transport; var port: UInt16 }
            for (slot, same) in Dictionary(grouping: held, by: { Slot(transport: $0.transport, port: $0.endpoint.port) }) {
                ports.append(ListeningPort(transport: slot.transport, port: slot.port,
                    endpoints: same.map(\.endpoint).sorted { ($0.family, $0.address) < ($1.family, $1.address) },
                    process: process, identity: before, name: name, folder: folder, endable: endable))
            }
        }
        ports.sort { ($0.port, $0.transport.rawValue, $0.identity.pid) < ($1.port, $1.transport.rawValue, $1.identity.pid) }
        return PortReading(ports: ports, sampled: sampled, complete: sockets.complete)
    }
}
