import CleanKit
import Foundation

enum NapCommand {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }
    struct Status: Encodable {
        let current: String?
        let sessions: [ClaudeNapPolicy.Session]
        let sleeping: [String]
    }
    struct Result: Encodable {
        let session: String
        let woken: Bool
        let reason: String
    }

    static func seconds(_ raw: String) throws -> TimeInterval {
        guard let suffix = raw.last, let scale = ["s":1, "m":60, "h":3600, "d":86400][String(suffix)],
              let count = Int(raw.dropLast()), count > 0, count <= Int.max / scale,
              raw.dropLast().allSatisfy({ $0.isNumber }) else {
            throw Failure("Use a positive duration such as 30m, 8h or 2d.")
        }
        return TimeInterval(count * scale)
    }

    static func execute(_ words: [String], duration: String?, json: Bool,
                        policy: ClaudeNapPolicy = .init()) throws -> String {
        func encode<T: Encodable>(_ value: T) throws -> String {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        guard duration == nil || words == ["keep-awake"] else { throw Failure("--for requires keep-awake.") }
        if words.first == "wake", words.count == 2, let uuid = UUID(uuidString: words[1]) {
            let sid = uuid.uuidString.lowercased()
            let (woken, reason) = policy.wake(sid)
            return try json ? encode(Result(session: sid, woken: woken, reason: reason)) : "\(sid)  \(reason)"
        }
        let current: String?
        switch words {
        case ["status"]: current = ClaudeNapPolicy.current()
        case ["keep-awake"], ["allow"]:
            let expiry = try duration.map { Date().addingTimeInterval(try seconds($0)) }
            do { current = try policy.request(keep: words == ["keep-awake"], until: expiry) }
            catch CocoaError.executableNotLoadable {
                throw Failure("Run this inside the target Claude session. No verified Claude ancestor found.")
            }
        default: throw Failure("Use thermo nap status, keep-awake [--for 8h], allow or wake UUID.")
        }
        let sessions = policy.sessions().filter { words == ["status"] || $0.id == current }
        let status = Status(current: current, sessions: sessions, sleeping: sessions.filter(\.sleeping).map(\.id))
        if json { return try encode(status) }
        let rows = sessions.map { s in
            let marker = s.id == current ? "*" : " "
            let state = s.sleeping ? "sleeping" : s.keepAwake ? "keep-awake" : "automatic"
            let until = s.expiresAt.map { " until " + ISO8601DateFormatter().string(from: $0) } ?? ""
            return "\(marker) \(s.id)  \(state)  user=\(s.user.rawValue) requested=\(s.requested)\(until)  \(s.name)"
        }
        return rows.isEmpty ? "No verified Claude sessions." : rows.joined(separator: "\n")
    }
}
