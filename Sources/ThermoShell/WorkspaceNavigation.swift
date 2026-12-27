import Foundation
import ModuleKit
import NativeFeatureAPI
import ThermoL10n
import ToolsControlAPI

/// Groups installed features by the job they help with. Unknown modules remain visible under Extensions.
enum WorkspaceArea: String, CaseIterable, Identifiable {
    case monitor, maintenance, workspace, agents, utilities, extensions
    var id: Self { self }

    var title: String {
        switch self {
        case .monitor: return tr("System monitoring")
        case .maintenance: return tr("Storage & apps")
        case .workspace: return tr("Workspace tools")
        case .agents: return tr("Agents and diagnostics")
        case .utilities: return tr("Mac utilities")
        case .extensions: return tr("Extensions")
        }
    }

    var symbol: String {
        switch self {
        case .monitor: return "waveform.path.ecg"
        case .maintenance: return "internaldrive"
        case .workspace: return "square.grid.2x2"
        case .agents: return "stethoscope"
        case .utilities: return "switch.2"
        case .extensions: return "puzzlepiece.extension"
        }
    }

    init(module id: String) {
        let m = BuiltinModuleManifests.self
        switch id {
        case m.performance.id, m.connections.id, m.displays.id, m.network.id, m.checkup.id: self = .monitor
        case m.disk.id, m.space.id, m.apps.id, m.history.id: self = .maintenance
        case m.search.id, m.capture.id, m.browser.id, m.download.id, m.pdf.id, m.photoStudio.id, m.timeTracking.id: self = .workspace
        case m.agents.id, m.claude.id, m.plugins.id: self = .agents
        case m.menuBar.id, m.cleanScreen.id, m.keepAwake.id, m.focus.id, m.lowLatency.id, m.batteryCare.id, m.windowLayouts.id, m.mouse.id, m.inputSource.id, m.meetings.id: self = .utilities
        default: self = .extensions
        }
    }
}

struct WorkspaceDestination: Identifiable {
    enum Target: Equatable {
        case page(MainPage)
        case tool(ShellTool)
        case panel(NativeUIEntryRef)
        case manage(String)
    }

    let id: String
    let title: String
    let detail: String
    let symbol: String
    let target: Target
    let keywords: String
    var everyday: [String] = []
    var isDisabledFeature = false

    static func pageID(_ page: MainPage) -> String {
        switch page {
        case .settings: return "core:settings"
        case .features: return "core:features"
        case let .native(route): return route.module + ":" + route.entry
        case let .module(module, entry): return module + ":" + entry
        }
    }

    @MainActor static func catalog(_ center: ModuleCenter) -> [Self] {
        var result: [Self] = [
            .init(id: pageID(.features), title: tr("Feature Center"), detail: "Thermo", symbol: "puzzlepiece.extension",
                  target: .page(.features), keywords: "Feature Center"),
            .init(id: pageID(.settings), title: tr("Settings"), detail: "Thermo", symbol: "gearshape",
                  target: .page(.settings), keywords: "Settings Preferences")
        ]
        let pages = center.navigationPages
        let modulesWithPages = Set(pages.map { $0.module.id })
        result += pages.map { page in
            let area = WorkspaceArea(module: page.module.id)
            return .init(id: page.id, title: page.navigationTitle,
                         detail: page.navigationTitle == page.moduleTitle ? area.title : page.moduleTitle,
                         symbol: page.symbol, target: .page(page.target),
                         keywords: [page.title, page.entry.title, page.module.name, page.moduleTitle, page.id, area.title].joined(separator: " "),
                         everyday: EverydayWords.page(page.id))
        }
        for status in center.switches where !modulesWithPages.contains(status.manifest.id) {
            let manifest = status.manifest
            let localized = manifest.localized(L10n.current.rawValue)
            let title = status.builtin ? tr(manifest.name) : localized.name
            let summary = status.builtin ? tr(manifest.summary) : localized.summary
            let area = WorkspaceArea(module: manifest.id)
            let everyday = EverydayWords.module(manifest.id)
            let words = [title, manifest.name, manifest.id, summary, manifest.summary, area.title].joined(separator: " ")
            if status.enabled, let tool = ShellTool.owning(manifest.id) {
                result.append(.init(id: manifest.id, title: title, detail: area.title, symbol: manifest.symbol, target: .tool(tool), keywords: words, everyday: everyday))
            } else if status.enabled, manifest.id == BuiltinModuleManifests.capture.id {
                for entry in manifest.entries where entry.kind == .settingsItem {
                    result.append(.init(id: manifest.id + ":" + entry.id, title: tr(entry.title), detail: title,
                                        symbol: entry.symbol ?? manifest.symbol, target: .panel(.init(manifest.id, entry.id)),
                                        keywords: words + " " + entry.title, everyday: everyday))
                }
            } else if status.enabled, [BuiltinModuleManifests.search.id, BuiltinModuleManifests.menuBar.id].contains(manifest.id),
                      let entry = manifest.entries.first(where: { $0.kind == .menuBarItem }) {
                result.append(.init(id: manifest.id, title: title, detail: area.title, symbol: manifest.symbol,
                                    target: .panel(.init(manifest.id, entry.id)), keywords: words, everyday: everyday))
            } else {
                let entries = localized.entries.map { status.builtin ? tr($0.title) : $0.title } + manifest.entries.map(\.title)
                result.append(.init(id: "manage:" + manifest.id, title: title,
                                    detail: status.enabled ? tr("Feature Center") : tr("Off · View feature"),
                                    symbol: manifest.symbol, target: .manage(manifest.id), keywords: words + " " + entries.joined(separator: " "), everyday: everyday,
                                    isDisabledFeature: !status.enabled))
            }
        }
        // Installed extension sources can overlap during a reload. Keep one actionable row per route.
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    var moduleID: String? {
        switch target {
        case let .page(page): return page.module
        case let .tool(tool): return tool.manifest.id
        case let .panel(ref): return ref.module
        case let .manage(id): return id
        }
    }

    static func matches(_ items: [Self], query: String) -> [Self] {
        let terms = FeatureCatalogSearch.terms(query)
        guard !terms.isEmpty else { return items }
        let phrase = terms.joined(separator: " ")
        return items.enumerated().compactMap { index, item -> (Int, Int, Self)? in
            let title = FeatureCatalogSearch.normalized(item.title)
            let words = FeatureCatalogSearch.normalized(item.title + " " + item.detail + " " + item.keywords + " " + item.everyday.joined(separator: " "))
            guard terms.allSatisfy(words.contains) else { return nil }
            let rank: Int
            if title == phrase { rank = 0 }
            else if title.hasPrefix(phrase) { rank = 1 }
            else if terms.allSatisfy(title.contains) { rank = 2 }
            else if item.everyday.contains(where: { FeatureCatalogSearch.normalized($0) == phrase }) { rank = 3 }
            else { rank = 4 }
            return (rank, index, item)
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }
}

/// Only catalogue identifiers are saved, never a page's optional input, paths or search text.
enum WorkspaceShortlist {
    static let pinsKey = "workspace.pinnedDestinations"
    static let recentsKey = "workspace.recentDestinations"

    static func ids(_ value: String) -> [String] {
        value.split(separator: "\n").map(String.init)
    }

    static func toggling(_ id: String, in value: String) -> String {
        var current = ids(value)
        if current.contains(id) { current.removeAll { $0 == id } } else { current.append(id) }
        return current.joined(separator: "\n")
    }

    static func remember(_ id: String, in defaults: UserDefaults = .standard) {
        let previous = defaults.string(forKey: recentsKey) ?? ""
        let next = ([id] + ids(previous).filter { $0 != id }).prefix(8).joined(separator: "\n")
        if next != previous { defaults.set(next, forKey: recentsKey) }
    }
}

/// Window-local: returning to a reviewed page may restore its context, but none of it is written to disk.
struct WorkspaceTrail {
    enum Direction { case back, forward }
    private(set) var back: [MainPage] = []
    private(set) var forward: [MainPage] = []

    mutating func record(from previous: MainPage, to next: MainPage) {
        guard previous != next else { return }
        back.append(previous)
        if back.count > 32 { back.removeFirst(back.count - 32) }
        forward.removeAll()
    }

    func next(_ direction: Direction, current: MainPage, allowed: (MainPage) -> Bool) -> MainPage? {
        (direction == .back ? back : forward).last { $0 != current && allowed($0) }
    }

    mutating func step(_ direction: Direction, from current: MainPage, allowed: (MainPage) -> Bool) -> MainPage? {
        guard let target = next(direction, current: current, allowed: allowed) else { return nil }
        if direction == .back, let index = back.lastIndex(of: target) {
            back.removeSubrange(index...)
            forward.append(current)
        } else if direction == .forward, let index = forward.lastIndex(of: target) {
            forward.removeSubrange(index...)
            back.append(current)
        }
        return target
    }
}
