import Darwin
import Foundation
import AgentCore

/// Never connect to, read from or consume the peer's socket. A completed
/// connect can queue on the listener even when the sender has already closed.
enum ClaudeInbox {
    enum State { case clear, pending, unknown }

    static func state(pid: Int32, path: String) -> State {
        guard pid > 1, !path.isEmpty else { return .unknown }
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size < 4_194_304 else { return .unknown }
        let capacity = Int(size) + stride * 32
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity / stride)
        let bytes = list.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0, Int(bytes) < list.count * stride, Int(bytes) % stride == 0 else { return .unknown }
        var listener = false
        for file in list.prefix(Int(bytes) / stride) where file.proc_fdtype == PROX_FDTYPE_SOCKET {
            var data = socket_fdinfo()
            let n = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &data, n) == n else { return .unknown }
            var s = data.psi
            guard s.soi_family == AF_UNIX, s.soi_type == SOCK_STREAM else { continue }
            let matches = withUnsafeBytes(of: &s.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) {
                $0.prefix(while: { $0 != 0 }).elementsEqual(path.utf8)
            }
            guard matches else { continue }
            if s.soi_qlen > 0 || s.soi_incqlen > 0 || s.soi_rcv.sbi_cc > 0 { return .pending }
            if Int32(s.soi_options) & SO_ACCEPTCONN != 0 && s.soi_qlimit > 0 { listener = true }
        }
        return listener ? .clear : .unknown
    }

    struct PutState: Decodable {
        struct Put: Decodable { let id: String }
        let puts: [Put]
    }
    struct Peer: Decodable { let sessionId: String? }
    struct Subscription: Decodable {
        let target, subscriber: Peer
        let state: String
        let expires: String
    }
    struct Queue: Decodable {
        struct Item: Decodable {}
        let target: Peer
        let pending, inflight: [Item]
    }

    /// Only read routing metadata. A subscription protects both ends of the wait.
    /// Check queues before the slower 30s scan, never per socket or per second.
    static func waiting(root: URL, now: Date) -> Set<String>? {
        var result = Set<String>()
        let decoder = JSONDecoder()
        let iso = ISO8601DateFormatter()
        iso.formatOptions.insert(.withFractionalSeconds)
        for dir in ["idle-subs", "wake-queue"] {
            let folder = root.appendingPathComponent(dir)
            do {
                let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                for file in files where file.pathExtension == "json" {
                    let data: Data
                    do { data = try Data(contentsOf: file) }
                    catch let e as CocoaError where e.code == .fileReadNoSuchFile { continue }
                    if dir == "idle-subs" {
                        let sub = try decoder.decode(Subscription.self, from: data)
                        guard sub.state == "pending", (iso.date(from: sub.expires) ?? .distantFuture) > now else { continue }
                        for peer in [sub.subscriber, sub.target] {
                            if let id = peer.sessionId { result.insert(id.lowercased()) }
                        }
                    } else {
                        let queue = try decoder.decode(Queue.self, from: data)
                        if (!queue.pending.isEmpty || !queue.inflight.isEmpty), let id = queue.target.sessionId {
                            result.insert(id.lowercased())
                        }
                    }
                }
            } catch let e as CocoaError where e.code == .fileReadNoSuchFile { continue }
            catch { return nil }
        }
        return result
    }

    static var root: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ProcessInfo.processInfo.environment["OCS_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? home.appendingPathComponent(".ocs")
    }

    /// The put-away owner can be closing or reopening an existing PID. Avoid a
    /// subprocess per second and fail awake on an unrecognised state format.
    static func listening(root: URL) -> Set<String>? {
        let file = root.appendingPathComponent("lark/put-away.json")
        do {
            let state = try JSONDecoder().decode(PutState.self, from: Data(contentsOf: file))
            return Set(state.puts.map { $0.id.lowercased() })
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        catch { return nil }
    }
}
