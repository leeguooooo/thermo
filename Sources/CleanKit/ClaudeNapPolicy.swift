import AgentCore
import Darwin
import Foundation

/// Session requests belong to one process lifetime. User choices belong to
/// the conversation. Separate files prevent updates from overwriting each other.
package struct ClaudeNapPolicy {
    package enum Choice: String, Codable, CaseIterable, Sendable { case follow, awake, allow }
    package struct Session: Encodable, Identifiable, Equatable, Sendable {
        package let id: String
        package let pid: Int32
        package let name: String
        package let user: Choice
        package let requested: Bool
        package let expiresAt: Date?
        package let cooldownUntil: Date?
        package let sleeping: Bool
        package let keepAwake: Bool
    }
    struct Record: Codable {
        let process: ProcessIdentity
        let expiry: Date?
        let owner: ProcessIdentity?
    }

    let directory: URL
    let defaults: UserDefaults
    package init(directory: URL? = nil, defaults: UserDefaults? = nil) {
        self.directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/dev.thermo.app/ClaudeNap", isDirectory: true)
        self.defaults = defaults ?? UserDefaults(suiteName: "dev.thermo.app") ?? .standard
    }

    static func info(_ pid: Int32) -> proc_bsdinfo? {
        var b = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, size) == size,
              b.pbi_uid == getuid() else { return nil }
        return b
    }

    static func verified(_ pid: Int32) -> (ClaudeNap.Registration, ProcessIdentity)? {
        guard let id = ProcessTable.identity(pid), id.uid == getuid(), id.uid != 0,
              id.executable.hasSuffix("/claude"), let r = ClaudeNap.Registration.read(pid),
              r.matches(id), ProcessTable.identity(pid) == id else { return nil }
        return (r, id)
    }

    package static func current() -> String? {
        var pid = getppid()
        for _ in 0..<32 {
            guard let b = info(pid) else { return nil }
            if ProcessTable.pidPath(pid)?.hasSuffix("/claude") == true {
                return verified(pid)?.0.sessionId
            }
            pid = Int32(b.pbi_ppid)
        }
        return nil
    }

    private func file(_ sid: String, _ kind: String) -> URL {
        directory.appendingPathComponent(sid.lowercased() + "." + kind)
    }
    private func save(_ record: Record, sid: String, kind: String) throws {
        guard UUID(uuidString: sid) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try PropertyListEncoder().encode(record).write(to: file(sid, kind), options: .atomic)
    }
    private func read(_ sid: String, _ kind: String, _ id: ProcessIdentity, _ now: Date) -> Record? {
        guard UUID(uuidString: sid) != nil, let data = try? Data(contentsOf: file(sid, kind)),
              let r = try? PropertyListDecoder().decode(Record.self, from: data), r.process == id,
              r.expiry.map({ $0 > now }) ?? true else { return nil }
        return r
    }

    package func choice(_ sid: String) -> Choice {
        let pins = defaults.stringArray(forKey: "rexClaudeAlwaysAwake") ?? []
        if pins.contains(where: { $0.lowercased() == sid.lowercased() }) { return .awake }
        return defaults.bool(forKey: "napAllow." + sid.lowercased()) ? .allow : .follow
    }

    package func setChoice(_ value: Choice, for sid: String) {
        guard UUID(uuidString: sid) != nil else { return }
        var pins = (defaults.stringArray(forKey: "rexClaudeAlwaysAwake") ?? []).filter { $0.lowercased() != sid.lowercased() }
        if value == .awake { pins.append(sid) }
        defaults.set(pins, forKey: "rexClaudeAlwaysAwake")
        defaults.set(value == .allow, forKey: "napAllow." + sid.lowercased())
    }

    static func protects(_ user: Choice, requested: Bool, cooling: Bool) -> Bool {
        cooling || user == .awake || (user == .follow && requested)
    }

    func awake(_ sid: String, _ id: ProcessIdentity, at now: Date) -> Bool {
        Self.protects(choice(sid), requested: read(sid, "request", id, now) != nil,
                      cooling: read(sid, "cooldown", id, now) != nil)
    }

    package func request(keep: Bool, until: Date?) throws -> String {
        guard let sid = Self.current(), let (r,id) = find(sid) else { throw CocoaError(.executableNotLoadable) }
        try updateRequest(for: r.sessionId, process: id, keep: keep, until: until)
        return sid
    }

    func updateRequest(for sid: String, process id: ProcessIdentity, keep: Bool, until: Date?) throws {
        guard UUID(uuidString: sid) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
        if keep {
            try save(Record(process: id, expiry: until, owner: nil), sid: sid, kind: "request")
        } else {
            do { try FileManager.default.removeItem(at: file(sid, "request")) }
            catch let e as CocoaError where e.code == .fileNoSuchFile {}
        }
    }

    func claim(_ sid: String, _ id: ProcessIdentity) -> Bool {
        guard let owner = ProcessTable.identity(getpid()) else { return false }
        do { try save(Record(process: id, expiry: nil, owner: owner), sid: sid, kind: "held"); return true }
        catch { return false }
    }

    func release(_ sid: String, _ id: ProcessIdentity, cooldown: Bool) {
        if cooldown { try? cool(sid, id) }
        if read(sid, "held", id, Date())?.owner?.pid == getpid() {
            try? FileManager.default.removeItem(at: file(sid, "held"))
        }
    }

    private func cool(_ sid: String, _ id: ProcessIdentity) throws {
        try save(Record(process: id, expiry: Date().addingTimeInterval(1800), owner: nil), sid: sid, kind: "cooldown")
    }

    private func ownedStop(_ sid: String, _ id: ProcessIdentity) -> Bool {
        guard let owner = read(sid, "held", id, Date())?.owner, owner.uid == getuid(),
              ProcessTable.identity(owner.pid) == owner, Self.info(id.pid)?.pbi_status == 4 else { return false }
        return ProcessTable.identity(id.pid) == id
    }

    private func find(_ sid: String) -> (ClaudeNap.Registration, ProcessIdentity)? {
        guard UUID(uuidString: sid) != nil else { return nil }
        let matches = ClaudeSessions.live().filter { $0.sessionId.lowercased() == sid.lowercased() }
        guard matches.count == 1, let pid = matches.first?.pid, let pair = Self.verified(pid),
              pair.0.sessionId.lowercased() == sid.lowercased() else { return nil }
        return pair
    }

    package func wake(_ sid: String) -> (Bool, String) {
        guard let (r,id) = find(sid) else { return (false, "not_found") }
        do { try cool(r.sessionId, id) } catch { return (false, "storage_error") }
        guard ownedStop(sid, id) else { return (false, Self.info(id.pid)?.pbi_status == 4 ? "not_owned" : "running") }
        guard ClaudeWakeGuard.resume(id) else { return (false, "resume_failed") }
        for _ in 0..<10 {
            guard let b = Self.info(id.pid), ProcessTable.identity(id.pid) == id else { return (false, "gone") }
            if b.pbi_status != 4 { return (true, "resumed") }
            usleep(10_000)
        }
        return (false, "unconfirmed")
    }

    package func sessions(now: Date = Date()) -> [Session] {
        ClaudeSessions.live().compactMap { live in
            guard let (r,id) = Self.verified(live.pid), r.sessionId == live.sessionId else { return nil }
            let sid = r.sessionId
            let request = read(sid, "request", id, now)
            let cool = read(sid, "cooldown", id, now)?.expiry
            let user = choice(sid)
            return Session(id: sid, pid: id.pid, name: r.name ?? "Claude", user: user,
                           requested: request != nil, expiresAt: request?.expiry, cooldownUntil: cool,
                           sleeping: ownedStop(sid, id), keepAwake: Self.protects(user, requested: request != nil, cooling: cool != nil))
        }
    }

    func prune(now: Date) {
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            guard ["request", "cooldown", "held"].contains(url.pathExtension),
                  let data = try? Data(contentsOf: url),
                  let record = try? PropertyListDecoder().decode(Record.self, from: data) else { continue }
            let expired = record.expiry.map { $0 <= now } ?? false
            let gone = kill(record.process.pid, 0) != 0 && errno == ESRCH
            let reused = ProcessTable.started(record.process.pid).map { $0 != record.process.started } ?? false
            let abandoned = record.owner.map { kill($0.pid, 0) != 0 && errno == ESRCH } ?? false
            if (expired || gone || reused || abandoned), (try? Data(contentsOf: url)) == data {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
