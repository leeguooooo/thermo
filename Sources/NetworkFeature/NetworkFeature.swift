import ModuleKit
import NativeFeatureAPI
import SwiftUI
import ThermoL10n

enum NetworkTab: String, Hashable, CaseIterable {
    case programs = "home", ports

    var title: String {
        switch self {
        case .programs: return tr("Programs")
        case .ports: return tr("Network ports")
        }
    }
}

package enum NetworkFeature {
    package static func registration() -> NativeFeatureDefinition {
        .init(manifest: BuiltinModuleManifests.network, ui: .init(sidebarLocations: [.machine]), resolveLegacyPage: { argument in
            BuiltinModuleManifests.network.entries.first { $0.kind == .page && $0.scene == argument }.map { .init(BuiltinModuleManifests.network.id, $0.id) }
        }, makeSession: { NetworkSession(availability: $0) })
    }
    static func route(_ tab: NetworkTab) -> NativeFeatureRoute { .init(BuiltinModuleManifests.network.id, tab.rawValue) }
}

@MainActor final class NetworkSession: NativeFeatureSession {
    private let availability: FeatureAvailability
    private let makeModel: @MainActor (@escaping () -> Bool) -> NetworkModel
    private var model: NetworkModel?

    init(availability: FeatureAvailability, makeModel: @escaping @MainActor (@escaping () -> Bool) -> NetworkModel = { NetworkModel(enabled: $0) }) {
        self.availability = availability; self.makeModel = makeModel
    }

    func ui(_ surface: NativeUISurface, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, case let .sidebar(location, selection, rows) = surface, location == .machine else { return nil }
        let target = selection.flatMap { $0.module == BuiltinModuleManifests.network.id ? $0 : nil } ?? NetworkFeature.route(.programs)
        return AnyView(rows(.init(route: target, tint: .teal, displayEntry: NetworkTab.programs.rawValue)))
    }

    func page(_ route: NativeFeatureRoute, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, let tab = NetworkTab(rawValue: route.entry) else { return nil }
        if model == nil { let availability = availability; model = makeModel { availability.acceptsWork } }
        return model.map { AnyView(NetworkPage(model: $0, tab: Binding(get: { tab }, set: { _ = navigation.show(NetworkFeature.route($0)) }))) }
    }

    var status: NativeFeatureStatus {
        .init(modelLoaded: model != nil, sampling: model?.samplingActive ?? false,
              snapshotReady: model.map { $0.traffic != nil || $0.trafficFailed } ?? false)
    }

    func snapshotReady(_ route: NativeFeatureRoute, arguments: [String], started: Date) -> Bool {
        guard let model else { return false }
        return route.entry == NetworkTab.ports.rawValue ? model.ports != nil || model.portsFailed
            : model.traffic?.measured == true || model.trafficFailed
    }

    func retireVisibility() { model?.retireVisibility() }

    private var busyReason: String? {
        model?.ending.isEmpty == false ? tr("Wait for the process to stop before switching this feature off.") : nil
    }

    func quitBlocker() -> NativeFeatureBlocker? {
        busyReason.map { .init(reason: $0, route: NetworkFeature.route(.ports)) }
    }

    func prepareStop() throws -> NativeFeatureDrain {
        guard let model else { return .init {} }
        if let busyReason { throw NativeFeatureBusy(busyReason) }
        model.stopFeature()
        return .init { [weak self] in
            await model.finishFeatureStop()
            if self?.model === model { self?.model = nil }
        }
    }
}
