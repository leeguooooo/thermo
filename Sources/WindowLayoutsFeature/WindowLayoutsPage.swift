import AppKit
import HotkeyCore
import SwiftUI
import ThermoL10n
import ThermoUI

struct WindowLayoutsPage: View {
    @ObservedObject var model: WindowLayoutsModel
    @ObservedObject var shortcuts: WindowShortcuts
    private let columns = [GridItem(.adaptive(minimum: 330), spacing: Theme.Space.m, alignment: .top)]

    var body: some View {
        WindowPage(title: tr("Window layouts"), subtitle: tr("Arrange the front window with a shortcut or from the menu bar")) {
            HStack(spacing: Theme.Space.s) {
                Button(tr("Add suggested shortcuts")) { shortcuts.addSuggested() }
                    .buttonStyle(PillButtonStyle()).disabled(!shortcuts.canAddSuggested)
                    .help(tr("Fills the empty layouts with Control-Option combinations. Shortcuts already in use are left out."))
                Menu {
                    Button(tr("Remove all shortcuts")) { shortcuts.removeAll() }.disabled(shortcuts.bindings.isEmpty || shortcuts.uncertain)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(tr("More actions")).accessibilityLabel(tr("More actions"))
            }
        } content: {
            access
            if let notice = shortcuts.notice { NoticeBanner(text: notice) }
            if let problem = model.problem, model.trusted { NoticeBanner(text: problem, dismiss: { model.problem = nil }) }
            ForEach(WindowLayoutGroup.allCases) { group in
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    SectionHeader(title: tr(group.title)) { note(group) }
                    LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.m) {
                        ForEach(group.layouts) { WindowLayoutCell(layout: $0, shortcuts: shortcuts) }
                    }
                }
            }
        }
        .samplingWhileVisible { _, visible in if visible { model.refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in model.refresh() }
    }

    @ViewBuilder private func note(_ group: WindowLayoutGroup) -> some View {
        switch group {
        case .halves:
            Text(tr("Repeat to switch between 1/2, 2/3 and 1/3")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
        case .displays where model.displayCount < 2:
            Text(tr("Needs a second display")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
        default: EmptyView()
        }
    }

    private var access: some View {
        InspectorPanel {
            HStack(alignment: .center, spacing: Theme.Space.m) {
                Image(systemName: model.trusted ? "checkmark.shield" : "exclamationmark.shield")
                    .font(.system(size: 16, weight: .medium)).foregroundStyle(model.trusted ? Theme.good : Theme.caution)
                    .frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.trusted ? tr("Accessibility access is on") : tr("Accessibility is not enabled for Thermo"))
                        .font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                    Text(tr("macOS requires it to move windows. Thermo reads only the front window's position, size and type."))
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.s)
                if !model.trusted {
                    Button(tr("Open Accessibility settings")) { model.openSettings() }.buttonStyle(PillButtonStyle(.inline))
                    Button(tr("Allow…")) { model.requestAccess() }.buttonStyle(PillButtonStyle(prominent: true))
                }
            }
            .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
        }
    }
}

private struct WindowLayoutCell: View {
    let layout: WindowLayout
    @ObservedObject var shortcuts: WindowShortcuts

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.m) {
                WindowLayoutDiagram(layout: layout).frame(width: 48, height: 31).accessibilityHidden(true)
                Text(tr(layout.title)).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(2)
                Spacer(minLength: Theme.Space.xs)
                WindowShortcutRecorder(layout: layout, shortcuts: shortcuts).fixedSize()
                // Once any layout has a shortcut every cell keeps this place, so the recorders line up.
                if !shortcuts.bindings.isEmpty {
                    Button { shortcuts.remove(layout) } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(Theme.textTertiary).glyphTarget()
                    }
                    .buttonStyle(.plain).disabled(shortcuts.uncertain)
                    .opacity(shortcuts.bindings[layout] == nil ? 0 : 1).allowsHitTesting(shortcuts.bindings[layout] != nil)
                    .accessibilityHidden(shortcuts.bindings[layout] == nil)
                    .help(tr("Remove shortcut")).accessibilityLabel(tr("Remove shortcut"))
                }
            }
            if let issue = shortcuts.issues[layout] {
                Text(issue).font(Theme.caption).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Theme.Space.m).padding(.vertical, Theme.Space.s + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
        .accessibilityElement(children: .contain)
    }
}

/// A small screen with the window where the layout puts it, drawn from the same geometry that moves windows.
struct WindowLayoutDiagram: View {
    let layout: WindowLayout

    var body: some View {
        Canvas { context, size in
            switch layout {
            case .nextDisplay, .previousDisplay:
                let width = (size.width * 0.44).rounded(), height = (size.height * 0.64).rounded(), y = ((size.height - height) / 2).rounded()
                let left = CGRect(x: 0, y: y, width: width, height: height), right = CGRect(x: size.width - width, y: y, width: width, height: height)
                let (from, to) = layout == .nextDisplay ? (left, right) : (right, left)
                screen(context, from); screen(context, to)
                window(context, WindowGeometry.centered(.init(width: width * 0.55, height: height * 0.5), in: from), moving: true)
                window(context, WindowGeometry.centered(.init(width: width * 0.55, height: height * 0.5), in: to))
            default:
                let bounds = CGRect(origin: .zero, size: size)
                screen(context, bounds)
                let area = bounds.insetBy(dx: 3, dy: 3), middle = CGSize(width: area.width * 0.5, height: area.height * 0.56)
                if layout == .restore { window(context, area, moving: true) }
                window(context, WindowGeometry.frame(layout, in: area) ?? WindowGeometry.centered(middle, in: area))
            }
        }
    }
    private func screen(_ context: GraphicsContext, _ rect: CGRect) {
        let shape = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4, style: .continuous)
        context.fill(shape, with: .color(Theme.surfaceRaised)); context.stroke(shape, with: .color(Theme.border), lineWidth: 1)
    }
    /// `moving` marks where the window was before.
    private func window(_ context: GraphicsContext, _ rect: CGRect, moving: Bool = false) {
        let shape = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 2, style: .continuous)
        if moving { context.stroke(shape, with: .color(Theme.textTertiary), style: .init(lineWidth: 1, dash: [2, 2])) }
        else { context.fill(shape, with: .color(Theme.accent.opacity(0.85))) }
    }
}

/// The recorder button Thermo's other shortcuts use, bound to one layout.
private struct WindowShortcutRecorder: NSViewRepresentable {
    let layout: WindowLayout
    @ObservedObject var shortcuts: WindowShortcuts
    func makeNSView(context: Context) -> Recorder { let button = Recorder(); update(button); return button }
    func updateNSView(_ button: Recorder, context: Context) { update(button) }
    private func update(_ button: Recorder) {
        button.layout = layout; button.shortcuts = shortcuts
        button.title = shortcuts.recording == layout ? tr("Press a shortcut; Esc cancels") : shortcuts.bindings[layout]?.label ?? tr("Record shortcut…")
        button.isEnabled = !shortcuts.uncertain
        button.setAccessibilityLabel(tr("Record a shortcut for %1$@", tr(layout.title)))
        button.setAccessibilityValue(shortcuts.bindings[layout]?.label ?? "")
    }
    final class Recorder: NSButton {
        var layout = WindowLayout.leftHalf
        weak var shortcuts: WindowShortcuts?
        private var recording: Bool { shortcuts?.recording == layout }
        override var acceptsFirstResponder: Bool { true }
        init() { super.init(frame: .zero); bezelStyle = .rounded; controlSize = .small; font = .systemFont(ofSize: NSFont.smallSystemFontSize); target = self; action = #selector(begin) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        // First responder first: leaving another recorder cancels that one.
        @objc private func begin() { window?.makeFirstResponder(self); shortcuts?.beginRecording(layout) }
        override func resignFirstResponder() -> Bool { shortcuts?.cancelRecording(layout); return super.resignFirstResponder() }
        override func viewWillMove(toWindow window: NSWindow?) { if window == nil { shortcuts?.cancelRecording(layout) }; super.viewWillMove(toWindow: window) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if recording, event.type == .keyDown { keyDown(with: event); return true }
            return super.performKeyEquivalent(with: event)
        }
        override func keyDown(with event: NSEvent) {
            guard recording, let shortcuts else { super.keyDown(with: event); return }
            if event.keyCode == 53 { shortcuts.cancelRecording(layout) }
            else if event.keyCode == 51, CleanScreenKeyBinding.flags(event.modifierFlags) == 0 { shortcuts.remove(layout) }
            else { shortcuts.record(.captured(event), for: layout) }
        }
    }
}
