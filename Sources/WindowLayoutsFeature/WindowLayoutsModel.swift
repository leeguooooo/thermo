import AppKit
import ApplicationServices
import Combine
import ThermoL10n

/// Where a request came from decides whose window is meant.
enum WindowRequestOrigin: Sendable {
    /// A shortcut, or a menu that leaves the front app in front.
    case frontApp
    /// Thermo's panel, which is itself in front while its menu is open.
    case thermoPanel
}

@MainActor final class WindowLayoutsModel: ObservableObject {
    /// What the model reads from the Mac. Tests replace all of it.
    struct System {
        var trusted: () -> Bool
        var askForAccess: () -> Void
        var openSettings: () -> Void
        var target: (WindowRequestOrigin) -> WindowTarget?
        var displays: () -> DisplayArrangement
        var refuse: () -> Void
    }
    @Published private(set) var trusted = false
    @Published private(set) var displayCount = 1
    /// The last request that did not do what was asked; the page explains the beep.
    @Published var problem: String?
    let shortcuts: WindowShortcuts
    private let system: System
    private let engine: WindowLayoutEngine
    private let enabled: () -> Bool

    init(enabled: @escaping () -> Bool, system: System? = nil, engine: WindowLayoutEngine = .init(),
         makeShortcuts: @MainActor (@escaping (WindowLayout) -> Void) -> WindowShortcuts = { WindowShortcuts.live(action: $0) }) {
        self.enabled = enabled; self.system = system ?? .live; self.engine = engine
        var run: (WindowLayout) -> Void = { _ in }
        shortcuts = makeShortcuts { run($0) }
        run = { [weak self] layout in self?.arrange(layout) }
    }

    func start() { guard enabled() else { return }; shortcuts.activate() }
    /// Read when the page appears and when Thermo comes to the front; never polled.
    func refresh() {
        guard enabled() else { return }
        let nowTrusted = system.trusted(), count = system.displays().displays.count
        if trusted != nowTrusted { trusted = nowTrusted }
        if displayCount != count { displayCount = count }
    }
    /// Only from the page's button: macOS shows its own prompt.
    func requestAccess() { guard enabled() else { return }; system.askForAccess(); refresh() }
    func openSettings() { system.openSettings() }

    @discardableResult func arrange(_ layout: WindowLayout, from origin: WindowRequestOrigin = .frontApp) -> Task<Void, Never>? {
        guard enabled() else { return nil }
        guard system.trusted() else { refused(.noPermission); return nil }
        guard let target = system.target(origin) else { refused(.noWindow); return nil }
        let displays = system.displays(), engine = engine
        return Task { [weak self] in
            let outcome = await engine.arrange(layout, target: target, displays: displays)
            guard let self, self.enabled() else { return }
            if case let .refused(reason) = outcome { self.refused(reason) } else if self.problem != nil { self.problem = nil }
        }
    }
    private func refused(_ reason: WindowRefusal) {
        problem = reason.text
        if reason == .noPermission, trusted { trusted = false }
        system.refuse()
    }

    func stop() throws { try shortcuts.deactivate() }
    func finishStop() async { await engine.finish() }
}

extension WindowLayoutsModel.System {
    @MainActor static let live = Self(
        trusted: { AXIsProcessTrusted() },
        askForAccess: { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) },
        openSettings: { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) },
        target: { origin in
            let workspace = NSWorkspace.shared, own = ProcessInfo.processInfo.processIdentifier
            var pid = workspace.frontmostApplication?.processIdentifier
            if origin == .thermoPanel, pid == nil || pid == own {
                pid = workspace.menuBarOwningApplication?.processIdentifier
                if pid == nil || pid == own { pid = frontWindowOwner(besides: own) }
            }
            return pid.map { WindowTarget(pid: $0, assistiveTechnology: workspace.isVoiceOverEnabled || workspace.isSwitchControlEnabled) }
        },
        displays: {
            let screens = NSScreen.screens
            guard let primary = screens.first else { return .init([]) }
            return .init(screens.map { screen in
                let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
                return DisplayArea(id: id, appKitFrame: screen.frame, appKitVisible: screen.visibleFrame, primaryHeight: primary.frame.maxY)
            })
        },
        refuse: { NSSound.beep() })

    /// The app with the frontmost ordinary window, read from window owners and layers only.
    private static func frontWindowOwner(besides own: pid_t) -> pid_t? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.lazy.filter { ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 }
            .compactMap { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value }.first { $0 != own }
    }
}
