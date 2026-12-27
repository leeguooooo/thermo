import AppKit
import ModuleKit
import NativeFeatureAPI
import SwiftUI
import ThermoL10n

package enum MouseFeature {
    package static func registration() -> NativeFeatureDefinition {
        .init(manifest: BuiltinModuleManifests.mouse, runsInBackground: true,
              ui: .init(sidebarLocations: [.workspace]),
              resolveLegacyPage: { $0 == "mouse" ? .init(BuiltinModuleManifests.mouse.id, "home") : nil },
              makeSession: { MouseSession($0) })
    }
}

@MainActor final class MouseSession: NativeFeatureSession, ObservableObject {
    private let availability: FeatureAvailability
    private let preferences: UserDefaults
    private let trusted: () -> Bool
    private let key = "dev.thermo.mouse.rules"
    private var worker: PointerWorker?
    private var generation = 0
    @Published private(set) var state: PointerState = .idle
    @Published private(set) var saved: PointerRules
    @Published var draft: PointerRules

    init(_ availability: FeatureAvailability, preferences: UserDefaults = .standard,
         trusted: @escaping () -> Bool = { AXIsProcessTrusted() }) {
        self.availability = availability
        self.preferences = preferences
        self.trusted = trusted
        let rules = preferences.data(forKey: key).flatMap { try? JSONDecoder().decode(PointerRules.self, from: $0) } ?? PointerRules()
        saved = rules
        draft = rules
    }

    func apply() {
        guard availability.acceptsWork else { return }
        draft.profiles = draft.profiles.filter { $0.value != PointerProfile() }
        if draft.mask == 0 {
            preferences.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(draft) {
            preferences.set(data, forKey: key)
        } else { return }
        saved = draft
        start()
    }

    func reset() {
        draft = PointerRules()
        apply()
    }

    func requestAccess() {
        guard availability.acceptsWork else { return }
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    func start() {
        shutdown()
        guard availability.acceptsWork, saved.mask != 0 else { return }
        guard trusted() else { state = .needsAccess; return }
        state = .starting
        let ticket = generation
        let engine = PointerWorker(rules: saved) { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.availability.acceptsWork, self.generation == ticket else { return }
                self.state = status
            }
        }
        worker = engine
        engine.start()
    }

    func shutdown() {
        generation += 1
        worker?.stop()
        worker = nil
        state = .idle
    }

    func prepareStop() throws -> NativeFeatureDrain {
        let previous = worker
        shutdown()
        return .init { await previous?.wait() }
    }

    func retireVisibility() {}
    func quitBlocker() -> NativeFeatureBlocker? { nil }
    var status: NativeFeatureStatus { .init(modelLoaded: true, sampling: state == .active, snapshotReady: true) }
    func ui(_ surface: NativeUISurface, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, case let .sidebar(location, _, rows) = surface, location == .workspace else { return nil }
        return AnyView(rows(.init(route: .init(BuiltinModuleManifests.mouse.id, "home"), tint: .blue)))
    }
    func page(_ route: NativeFeatureRoute, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, route.entry == "home" else { return nil }
        return AnyView(MousePage(model: self))
    }
}

private struct MousePage: View {
    @ObservedObject var model: MouseSession
    @State private var devices: [PointerDevice] = []
    @State private var selected = ""
    @State private var accessible = false

    private func refresh() {
        accessible = AXIsProcessTrusted()
        devices = PointerDevices.inventory()
        if !devices.contains(where: { $0.id == selected }) {
            selected = devices.first(where: { !$0.trackpad })?.id ?? devices.first?.id ?? ""
        }
    }

    private func profile(_ id: String) -> Binding<PointerProfile> {
        Binding(get: { model.draft.profiles[id] ?? PointerProfile() },
                set: { model.draft.profiles[id] = $0 })
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .idle: Text(tr("Using system pointer settings"))
        case .starting: ProgressView().controlSize(.small)
        case .active: Label(tr("Custom pointer settings active"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .needsAccess: Text(tr("Allow Accessibility, then apply again.")).foregroundStyle(.orange)
        case .unavailable: Text(tr("Check Accessibility and Input Monitoring, then apply again.")).foregroundStyle(.orange)
        case .interrupted: Text(tr("macOS stopped pointer adjustments. Apply again to resume.")).foregroundStyle(.orange)
        }
    }

    var body: some View {
        Form {
            Section {
                Text(tr("Accessibility lets Thermo adjust pointer events and send shortcuts for side buttons. Input Monitoring may be required to identify devices."))
                Text(tr("Turning off this feature or quitting Thermo restores normal input. System settings stay unchanged."))
                    .foregroundStyle(.secondary)
                if !accessible {
                    Button(tr("Allow Accessibility")) { model.requestAccess() }
                }
                HStack {
                    status
                    Spacer()
                    Button(tr("Reset")) { model.reset() }
                    Button(tr("Apply")) { model.apply() }.buttonStyle(.borderedProminent)
                        .disabled(model.state == .starting || (model.draft == model.saved && model.state == .active))
                }
            }
            Section {
                Toggle(tr("Reverse mouse scrolling"), isOn: $model.draft.reverseMouse)
                Toggle(tr("Reverse trackpad scrolling"), isOn: $model.draft.reverseTrackpad)
            } footer: {
                Text(tr("Each switch reverses the current macOS direction on both axes."))
            }
            Section {
                if let item = devices.first(where: { $0.id == selected }) {
                    Picker(tr("Device"), selection: $selected) {
                        ForEach(devices) { device in
                            Text(device.name.isEmpty ? tr(device.trackpad ? "Trackpad" : "Mouse") : device.name).tag(device.id)
                        }
                    }
                    let rule = profile(item.id)
                    HStack {
                        Text(tr("Pointer speed"))
                        Slider(value: rule.speed, in: 0.25...3, step: 0.05)
                            .accessibilityLabel(tr("Pointer speed"))
                        Text(String(format: "%.2f×", rule.wrappedValue.speed)).monospacedDigit()
                    }
                    Toggle(tr("Disable pointer acceleration"), isOn: rule.linear)
                    if !item.trackpad {
                        sidePicker(tr("Button 4"), rule.fourth)
                        sidePicker(tr("Button 5"), rule.fifth)
                        Text(tr("Back and Forward use ⌘[ and ⌘]. Mission Control uses ⌃↑.")).font(.caption)
                    }
                    Text(tr("Events without a clear device or raw motion data keep their system behavior.")).foregroundStyle(.secondary)
                } else {
                    Text(tr("No pointing device detected. Connect one and refresh."))
                }
            } header: {
                HStack {
                    Text(tr("Device settings"))
                    Spacer()
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }.accessibilityLabel(tr("Refresh"))
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func sidePicker(_ title: String, _ selection: Binding<SideAction>) -> some View {
        Picker(title, selection: selection) {
            Text(tr("System default")).tag(SideAction.system)
            Text(tr("Back")).tag(SideAction.back)
            Text(tr("Forward")).tag(SideAction.forward)
            Text(tr("Mission Control")).tag(SideAction.missionControl)
        }
    }
}
