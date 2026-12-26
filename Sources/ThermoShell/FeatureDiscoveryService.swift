import Foundation
import ModuleKernelCore
import ModuleKit
import NativeFeatureAPI
import ThermoL10n

/// Uses catalogue metadata and the existing switch authority, never a feature factory.
@MainActor final class FeatureDiscoveryService:FeatureDiscoveryAccess {
    private let center:ModuleCenter
    private let defaults:UserDefaults
    private let catalog:NativeFeatureCatalog
    static let suggestionsKey="module.discovery.recommendations.enabled"
    static let seenKey="module.discovery.recommendations.seen"
    init(center:ModuleCenter,defaults:UserDefaults,catalog:NativeFeatureCatalog) {
        self.center=center;self.defaults=defaults;self.catalog=catalog
    }
    var recommendationsEnabled:Bool {
        get {(defaults.object(forKey:Self.suggestionsKey) as? Bool) ?? true}
        set {defaults.set(newValue,forKey:Self.suggestionsKey)}
    }
    func matches(_ query:String)->[FeatureDiscoveryItem] {
        let terms = FeatureCatalogSearch.terms(query)
        guard terms.joined().count>=2 else{return []}
        return center.switches.compactMap { status in
            guard !status.enabled else{return nil}
            guard FeatureCatalogSearch.suggests(status.manifest, terms: terms, builtin: status.builtin) else { return nil }
            return item(status.manifest,builtin:status.builtin)
        }
    }
    func pages()->[FeaturePageItem] {
        WorkspaceDestination.catalog(center).filter {!$0.isDisabledFeature && $0.moduleID != BuiltinModuleManifests.search.id}.compactMap { place in
            // A feature without a page of its own only leads to its switch; that is no result.
            if case .manage = place.target {return nil}
            return .init(id:place.id,title:place.title,symbol:place.symbol,words:place.everyday)
        }
    }
    func open(page id:String)->Bool {
        guard let place=WorkspaceDestination.catalog(center).first(where:{$0.id==id && !$0.isDisabledFeature}) else{return false}
        return MainWindow.visit(place)
    }
    private func item(_ original:ModuleManifest,builtin:Bool)->FeatureDiscoveryItem {
        let manifest=original.localized(L10n.current.rawValue)
        var permissions=original.capabilities.map { capability in
            ModuleCapabilityText.title(capability.kind)+(capability.scope.map{" · "+$0} ?? "")
        }
        if builtin {
            permissions.insert(tr("Built-in features share Thermo's system permissions."),at:0)
            permissions += catalog.permissionDescriptions(original.id).map{tr($0)}
        } else if permissions.isEmpty {permissions=[tr("No separate module access is declared.")]}
        return .init(id:manifest.id,name:tr(manifest.name),summary:tr(manifest.summary),symbol:manifest.symbol,
                     storage:tr(builtin ? "Built into Thermo · no additional download":"Already installed · no additional download"),permissions:permissions)
    }
    func enable(_ reviewed:FeatureDiscoveryItem)throws {
        let id=reviewed.id
        guard let status=center.switches.first(where:{$0.manifest.id==id}) else{throw NativeFeatureBusy(tr("This feature is no longer available."))}
        if status.enabled{return}
        guard item(status.manifest,builtin:status.builtin)==reviewed else{throw NativeFeatureBusy(tr("Feature access changed. Review it again before enabling."))}
        guard !center.changing.contains(id) else{throw NativeFeatureBusy(tr("Wait for this feature to finish switching off."))}
        center.setEnabled(id,true)
        guard center.isOn(id) else{throw NativeFeatureBusy(center.switchIssues[id] ?? tr("This feature could not be enabled."))}
    }
    func claimRecommendation(_ id:String)->FeatureDiscoveryItem? {
        guard recommendationsEnabled,let status=center.switches.first(where:{$0.manifest.id==id}),!status.enabled else{return nil}
        var seen=Set(defaults.stringArray(forKey:Self.seenKey) ?? [])
        guard seen.insert(id).inserted else{return nil}
        defaults.set(seen.sorted(),forKey:Self.seenKey)
        return item(status.manifest,builtin:status.builtin)
    }
}

enum FeatureCatalogSearch {
    static func terms(_ query: String) -> [String] {
        normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func matches(_ manifest: ModuleManifest, terms: [String], builtin: Bool) -> Bool {
        guard !terms.isEmpty else { return true }
        let localized = manifest.localized(L10n.current.rawValue)
        let displayed = [localized.name, localized.summary] + localized.entries.map(\.title)
        let original = [manifest.id, manifest.name, manifest.summary] + manifest.entries.map(\.title) + (builtin ? EverydayWords.module(manifest.id) : [])
        let words = normalized((original + (builtin ? displayed.map { tr($0) } : displayed)).joined(separator: " "))
        return terms.allSatisfy(words.contains)
    }

    /// Stricter than `matches`, for results shown among apps and files: Latin letters must begin a word, fewer than
    /// four of them must begin a word of a name, and module IDs do not count ("thermo" is in every one of them).
    static func suggests(_ manifest: ModuleManifest, terms: [String], builtin: Bool) -> Bool {
        guard !terms.isEmpty else { return false }
        // The whole query, so that a common word inside a longer one suggests nothing.
        let phrase = terms.joined(separator: " ")
        if builtin, EverydayWords.module(manifest.id).contains(where: { normalized($0) == phrase }) { return true }
        let localized = manifest.localized(L10n.current.rawValue)
        func words(_ original: [String], _ displayed: [String]) -> String {
            normalized((original + (builtin ? displayed.map { tr($0) } : displayed)).joined(separator: " "))
        }
        let names = words([manifest.name] + manifest.entries.map(\.title), [localized.name] + localized.entries.map(\.title))
        let all = names + " " + words([manifest.summary], [localized.summary])
        return terms.allSatisfy { term in
            guard term.allSatisfy(\.isASCII) else { return all.contains(term) }
            return (term.count < 4 ? names : all).split { !$0.isLetter && !$0.isNumber }.contains { $0.hasPrefix(term) }
        }
    }

    /// A search for a child page such as Duplicates should open that page directly.
    static func launchPages(_ pages: [ModuleCenter.NavigationPage], terms: [String]) -> [ModuleCenter.NavigationPage] {
        if !terms.isEmpty, let first = pages.first {
            let module = normalized([first.module.id, first.module.name, first.moduleTitle].joined(separator: " "))
            let matches = pages.filter { page in
                let entry = normalized([page.title, page.entry.title, page.entry.id].joined(separator: " "))
                return terms.contains(where: entry.contains) && terms.allSatisfy { entry.contains($0) || module.contains($0) }
            }
            if !matches.isEmpty { return matches }
        }
        return pages.filter { $0.entry.parent == nil }
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
