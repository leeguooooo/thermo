import ModuleKit
import NativeFeatureAPI
import SwiftUI
import ThermoL10n

package enum WindowLayoutsFeature {
    package static func registration() -> NativeFeatureDefinition { definition(makeModel: { WindowLayoutsModel(enabled: $0) }) }
    static func definition(makeModel: @escaping WindowLayoutsSession.ModelFactory) -> NativeFeatureDefinition {
        let manifest = BuiltinModuleManifests.windowLayouts
        return .init(manifest: manifest, runsInBackground: true, permissionDescriptions: ["Accessibility to move and resize windows."],
                     ui: .init(sidebarLocations: [.workspace], hasMenuContent: true),
                     resolveLegacyPage: { $0 == "windows" ? .init(manifest.id, "home") : nil },
                     makeSession: { WindowLayoutsSession(availability: $0, makeModel: makeModel) })
    }
}

@MainActor final class WindowLayoutsSession: NativeFeatureSession {
    typealias ModelFactory = @MainActor @Sendable (@escaping () -> Bool) -> WindowLayoutsModel
    private let availability: FeatureAvailability
    private let makeModel: ModelFactory
    private var stored: WindowLayoutsModel?
    private var id: String { BuiltinModuleManifests.windowLayouts.id }
    init(availability: FeatureAvailability, makeModel: @escaping ModelFactory) { self.availability = availability; self.makeModel = makeModel }

    private var model: WindowLayoutsModel {
        if let stored { return stored }
        let availability = availability, made = makeModel { availability.acceptsWork }
        stored = made; return made
    }
    func start() { guard availability.acceptsWork else { return }; model.start() }
    func ui(_ surface: NativeUISurface, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, case let .sidebar(location, _, rows) = surface, location == .workspace else { return nil }
        return AnyView(rows(.init(route: .init(id, "home"), tint: .blue)))
    }
    func page(_ route: NativeFeatureRoute, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, route.entry == "home" else { return nil }
        return AnyView(WindowLayoutsPage(model: model, shortcuts: model.shortcuts))
    }
    func menuContent(_ ref: NativeUIEntryRef) -> NativeMenuContent? {
        guard availability.acceptsWork, ref == .init(id, "tools") else { return nil }
        let model = model
        return .init(items: { WindowLayoutsMenu.nodes(model, placement: $0) },
                     view: { placement, renderer in renderer(WindowLayoutsMenu.nodes(model, placement: placement)) })
    }
    var status: NativeFeatureStatus { .init(modelLoaded: stored != nil, snapshotReady: true) }
    func retireVisibility() {}
    func quitBlocker() -> NativeFeatureBlocker? { nil }
    func shutdown() { try? stored?.stop() }
    func prepareStop() throws -> NativeFeatureDrain {
        do { try stored?.stop() } catch { throw NativeFeatureBusy(tr("Shortcut release was not confirmed. Restart Thermo before changing shortcuts.")) }
        let model = stored
        return .init { [self] in await model?.finishStop(); stored = nil }
    }
}

/// The layouts as a menu. The status menu and the app menu hold other features too, so there they sit in one submenu.
@MainActor enum WindowLayoutsMenu {
    static func nodes(_ model: WindowLayoutsModel, placement: NativeMenuPlacement) -> [NativeMenuNode] {
        let origin: WindowRequestOrigin = placement == .popover ? .thermoPanel : .frontApp
        var items: [NativeMenuNode] = []
        for group in WindowLayoutGroup.allCases {
            if !items.isEmpty { items.append(.separator) }
            items += group.layouts.map { layout in
                .action(.init(title: tr(layout.title)) { [weak model] in model?.arrange(layout, from: origin) })
            }
        }
        guard placement == .status || placement == .application else { return items }
        let manifest = BuiltinModuleManifests.windowLayouts
        return [.submenu(title: tr(manifest.name), symbol: manifest.symbol, items: items)]
    }
}
