// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import AppKit
import Observation


/// Apps that can watch or control other apps ("System & App Protection Override"), as macOS itself records them.
/// Read-only. macOS remains in charge of alerts.
@available(macOS 26, *)
@Observable @MainActor
final class Access {
    struct Client: Sendable, Equatable, Identifiable {
        let id: String              // bundle ID, or a path for a bare program
        var name: String, path: String?
        var listens = false         // follows the keyboard and mouse
        var reached: [String] = []  // other apps, latest first
        var last = 0.0              // seconds since it was last used
    }

    private(set) var clients: [Client] = []
    private var baseline: Set<String>?
    private(set) var readable = false
    private var timer: Timer?
    func isNew(_ c: Client) -> Bool { baseline?.contains(c.id) == false }
    var fresh: [Client] { clients.filter(isNew) }
    func watch(_ on: Bool) {
        timer?.invalidate(); timer = nil
        guard on else { return }
        read()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.read() }
        }
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    private func read() {
        let snapshot = AccessRecord.clients()
        readable = snapshot != nil
        clients = snapshot ?? []
        if baseline == nil, let snapshot { baseline = Set(snapshot.map(\.id)) }
    }
}

@available(macOS 26, *)
enum AccessRecord {
    private static let source = "com.apple.universalaccess"
    static func clients() -> [Access.Client]? {
        guard let data = CFPreferencesCopyAppValue("DisplayInUseState" as CFString, source as CFString) as? Data,
              let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
        return parse(root, now: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9)
    }
    static func parse(_ root: [String: Any], now: Double) -> [Access.Client] {
        var out: [String: Access.Client] = [:], seen: [String: [String: (name: String, at: Double)]] = [:], last: [String: Double] = [:]
        func meet(_ d: [String: Any]) -> String? {
            guard let raw = d["identityKey"] as? String else { return nil }
            let id = raw.replacingOccurrences(of: "^(bundle|path):", with: "", options: .regularExpression)
            if out[id] == nil {
                let name = (d["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                out[id] = .init(id: id, name: name ?? (id as NSString).lastPathComponent, path: d["bundlePath"] as? String ?? (id.hasPrefix("/") ? id : nil))
            }
            return id
        }
        for c in root["clients"] as? [[String: Any]] ?? [] {
            guard let d = c["client"] as? [String: Any], let id = meet(d) else { continue }
            let taps = c["taps"] as? [[String: Any]] ?? []
            if !taps.isEmpty { out[id]?.listens = true }
            last[id] = ([c["addedTime"], c["lastTimedActivityTime"]] + taps.map { $0["lastAssertedTime"] }).compactMap { $0 as? Double }.max() ?? 0
        }
        for u in root["usage"] as? [[String: Any]] ?? [] {
            guard let s = u["source"] as? [String: Any], let t = u["target"] as? [String: Any], let id = meet(s), let to = t["identityKey"] as? String else { continue }
            let at = (u["usage"] as? [String: Any])?["lastUsageTime"] as? Double ?? 0
            last[id] = max(last[id] ?? 0, at)
            if to.hasPrefix("*") { continue }
            let name = (t["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (to as NSString).lastPathComponent
            if at >= seen[id]?[to]?.at ?? 0 { seen[id, default: [:]][to] = (name, at) }
        }
        return out.values.map { c in
            var c = c
            c.reached = (seen[c.id] ?? [:]).values.sorted { $0.at != $1.at ? $0.at > $1.at : $0.name < $1.name }.map(\.name)
            c.last = (max(0, now - (last[c.id] ?? now)) / 10).rounded() * 10
            return c
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

}
