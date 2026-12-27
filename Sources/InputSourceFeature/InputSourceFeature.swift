import AppKit
import Carbon
import ModuleKit
import NativeFeatureAPI
import SwiftUI
import ThermoL10n

package enum InputSourceFeature {
    package static func registration() -> NativeFeatureDefinition {
        .init(manifest: BuiltinModuleManifests.inputSource, runsInBackground: true,
              ui: .init(sidebarLocations: [.workspace]),
              resolveLegacyPage: { $0 == "input-source" ? .init(BuiltinModuleManifests.inputSource.id, "home") : nil },
              makeSession: { InputSession($0) })
    }
}

struct InputRules: Codable, Equatable {
    var fixed: [String: String] = [:]
    var remembered: [String: String] = [:]
    var remember = false

    mutating func transition(from old: String?, to next: String, current: String?) -> String? {
        if remember, let old, old != next, fixed[old] == nil, let current { remembered[old] = current }
        let choice = fixed[next] ?? (remember ? remembered[next] : nil)
        return choice == current ? nil : choice
    }
}

private struct Keyboard: Identifiable {
    let id: String
    let name: String
    let source: TISInputSource

    static func property(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }
    static func available() -> [Keyboard] {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as Any,
                      kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else { return [] }
        return sources.compactMap { source in
            guard let id = property(source, kTISPropertyInputSourceID),
                  let name = property(source, kTISPropertyLocalizedName) else { return nil }
            return Keyboard(id: id, name: name, source: source)
        }
    }
}

@MainActor private final class InputSession: NSObject, NativeFeatureSession, ObservableObject {
    private let availability: FeatureAvailability
    private let key = "dev.thermo.input-source.rules"
    private var active: String?
    private var searching = false
    @Published var rules = InputRules() {
        didSet {
            if rules != oldValue, let data = try? JSONEncoder().encode(rules) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }
    @Published var failed = false
    init(_ availability: FeatureAvailability) {
        self.availability = availability
        super.init()
        if let data = UserDefaults.standard.data(forKey: key),
           let value = try? JSONDecoder().decode(InputRules.self, from: data) { rules = value }
    }
    func start() {
        guard availability.acceptsWork else { return }
        shutdown()
        let workspace = NSWorkspace.shared
        active = workspace.frontmostApplication?.bundleIdentifier
        workspace.notificationCenter.addObserver(self, selector: #selector(activated),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(searchChanged(_:)),
            name: Notification.Name("dev.thermo.search.inputOverride"), object: nil)
    }
    @objc private func searchChanged(_ note: Notification) {
        searching = note.object as? Bool == true
        if !searching { activated() }
    }
    @objc private func activated() {
        guard availability.acceptsWork, !searching,
              let next = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              next != active else { return }
        let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let target = rules.transition(from: active, to: next, current: current.flatMap {
            Keyboard.property($0, kTISPropertyInputSourceID)
        })
        active = next
        guard let target else { return }
        guard let source = Keyboard.available().first(where: { $0.id == target }) else { failed = true; return }
        failed = TISSelectInputSource(source.source) != noErr
    }
    func shutdown() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        active = nil
        searching = false
    }
    func prepareStop() throws -> NativeFeatureDrain { shutdown(); return .init {} }
    func retireVisibility() {}
    func quitBlocker() -> NativeFeatureBlocker? { nil }
    var status: NativeFeatureStatus { .init(modelLoaded: true, snapshotReady: true) }
    func ui(_ surface: NativeUISurface, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, case let .sidebar(location, _, rows) = surface, location == .workspace else { return nil }
        return AnyView(rows(.init(route: .init(BuiltinModuleManifests.inputSource.id, "home"), tint: .blue)))
    }
    func page(_ route: NativeFeatureRoute, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, route.entry == "home" else { return nil }
        return AnyView(InputPage(model: self))
    }
}

private struct InputPage: View {
    @ObservedObject var model: InputSession
    @State private var names: [String: String] = [:]
    @State private var keyboards: [Keyboard] = []
    private func refresh() {
        keyboards = Keyboard.available()
        names = Dictionary(NSWorkspace.shared.runningApplications.compactMap { app -> (String, String)? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier else { return nil }
            return (id, app.localizedName ?? id)
        }, uniquingKeysWith: { first, _ in first })
    }
    var body: some View {
        Form {
            Section {
                Toggle(tr("Remember the last input source for apps without a rule"), isOn: $model.rules.remember)
                Button(tr("Forget remembered input sources")) { model.rules.remembered.removeAll() }
                    .disabled(model.rules.remembered.isEmpty)
                if model.failed { Text(tr("Input source unavailable. Check Keyboard settings.")).foregroundStyle(.orange) }
            }
            Section {
                ForEach(Set(names.keys).union(model.rules.fixed.keys).sorted(), id: \.self) { id in
                    Picker(names[id] ?? id, selection: Binding(get: { model.rules.fixed[id] ?? "" }, set: { choice in
                        model.rules.fixed[id] = choice.isEmpty ? nil : choice
                        model.rules.remembered[id] = nil
                    })) {
                        Text(tr("No fixed input source")).tag("")
                        ForEach(keyboards) { keyboard in Text(keyboard.name).tag(keyboard.id) }
                        if let value = model.rules.fixed[id], !keyboards.contains(where: { $0.id == value }) {
                            Text(value).tag(value)
                        }
                    }
                }
            } header: {
                HStack {
                    Text(tr("Running apps and saved rules"))
                    Spacer()
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }.accessibilityLabel(tr("Refresh"))
                }
            }
        }.formStyle(.grouped).onAppear(perform: refresh)
    }
}
