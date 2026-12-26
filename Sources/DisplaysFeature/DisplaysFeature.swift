import ModuleKit
import NativeFeatureAPI
import SwiftUI

package enum DisplaysFeature {
    package static func registration() -> NativeFeatureDefinition {
        .init(manifest: BuiltinModuleManifests.displays,
              permissionDescriptions: ["System Audio Recording for changing one app's volume (optional)."],
              ui: .init(sidebarLocations: [.machine]),
              resolveLegacyPage: { $0 == "displays" ? .init(BuiltinModuleManifests.displays.id, "home") : nil },
              makeSession: { DisplaysSession(availability: $0) })
    }
}

@MainActor final class DisplaysSession: NativeFeatureSession {
    private let availability: FeatureAvailability
    private let makeModel: @MainActor (@escaping () -> Bool) -> DisplaysModel
    private var model: DisplaysModel?
    init(availability: FeatureAvailability, makeModel: @escaping @MainActor (@escaping () -> Bool) -> DisplaysModel = { DisplaysModel(enabled: $0) }) {
        self.availability = availability; self.makeModel = makeModel
    }
    func ui(_ surface: NativeUISurface, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, case let .sidebar(location, _, rows) = surface, location == .machine else { return nil }
        return AnyView(rows(.init(route: .init(BuiltinModuleManifests.displays.id, "home"), tint: .indigo)))
    }
    func page(_ route: NativeFeatureRoute, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, route.entry == "home" else { return nil }
        if model == nil { let availability = availability; model = makeModel { availability.acceptsWork } }
        return model.map { AnyView(DisplaysPage(model: $0)) }
    }
    var status: NativeFeatureStatus {
        .init(modelLoaded: model != nil, sampling: model?.samplingActive ?? false,
              snapshotReady: model.map { $0.displays != nil && !$0.readingDisplays && $0.sound != nil } ?? false)
    }
    func retireVisibility() { model?.retireVisibility() }
    func didWake() { model?.didWake() }
    func shutdown() { model?.shutdown() }
    func quitBlocker() -> NativeFeatureBlocker? { nil }
    func prepareStop() throws -> NativeFeatureDrain {
        guard let model else { return .init(finish: {}) }
        model.stopFeature()
        return .init { [weak self] in
            await model.finishFeatureStop()
            if self?.model === model { self?.model = nil }
        }
    }
}
