import Foundation
import SwiftUI
import ThermoL10n
import ThermoUI

/// How far apart macOS puts menu bar icons, so that more of them fit beside the notch.
/// Two undocumented settings per user and Mac; macOS 27 no longer reads them.
enum MenuBarSpacing: Hashable {
    case standard, narrow, tight
    /// Set by hand or by another program; shown, and left alone until something else is chosen.
    case custom

    static let choices: [MenuBarSpacing] = [.standard, .narrow, .tight]
    static let keys = ["NSStatusItemSpacing", "NSStatusItemSelectionPadding"]
    var points: Int? { switch self { case .narrow: return 8; case .tight: return 4; default: return nil } }
    var label: String {
        switch self {
        case .standard: return tr("Standard spacing")
        case .narrow: return tr("Narrow spacing")
        case .tight: return tr("Tightest spacing")
        case .custom: return tr("Custom spacing")
        }
    }
    static func supported(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool { version.majorVersion < 27 }

    struct Store {
        var read: (String) -> Any?
        /// Nil removes the setting, which is how macOS ships.
        var write: (String, Int?) -> Bool
        static let system = Store(read: { key in
            CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        }, write: { key, value in
            CFPreferencesSetValue(key as CFString, value.map { $0 as CFNumber }, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            return CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        })
    }
    static func current(_ store: Store = .system) -> MenuBarSpacing {
        let values = keys.map(store.read)
        if values.allSatisfy({ $0 == nil }) { return .standard }
        return choices.first { choice in choice.points != nil && values.allSatisfy { ($0 as? Int) == choice.points } } ?? .custom
    }
    /// True once macOS has kept the change.
    func apply(_ store: Store = .system) -> Bool {
        guard self != .custom else { return false }
        return Self.keys.map { store.write($0, points) }.allSatisfy { $0 } && Self.current(store) == self
    }
}

struct MenuBarSpacingCard: View {
    var store = MenuBarSpacing.Store.system
    @State private var spacing = MenuBarSpacing.standard
    @State private var changed = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.xs) {
                Text(tr("Icon spacing")).font(Theme.heading)
                InfoButton(text: tr("Applies to every icon in the menu bar. Standard spacing removes the setting again. macOS 27 no longer supports it."))
            }
            Picker(tr("Icon spacing"), selection: Binding(get: { spacing }, set: choose)) {
                ForEach(MenuBarSpacing.choices + (spacing == .custom ? [.custom] : []), id: \.self) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("menubar.spacing")
            Text(tr(failed ? "macOS did not save the spacing. Nothing has changed." : changed ? "Saved. Log out and back in to see it on every icon." : "Closer icons leave room for more of them, also beside the notch."))
                .font(Theme.secondary).foregroundStyle(failed ? Theme.caution : Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.l).background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
        .onAppear { spacing = .current(store) }
    }
    private func choose(_ next: MenuBarSpacing) {
        guard next != spacing, next != .custom else { return }
        failed = !next.apply(store)
        changed = !failed; spacing = .current(store)
    }
}
