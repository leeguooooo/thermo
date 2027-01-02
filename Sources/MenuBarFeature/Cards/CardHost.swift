// Menu presentation adapted from Khizarshah01/cloche (MIT). See Cloche-LICENSE.txt.
import AppKit
import MenuBarCore
import ModuleKit
import NativeFeatureAPI
import ThermoL10n

@available(macOS 26, *)
@MainActor final class CardHost: NSObject {
    let panel = DeckPanel(vitals: Vitals(), access: Access())
    private let manager: MenuBarManager
    private let navigation: NativeNavigation
    private let manage: () -> Void
    private var classic: (() -> Void)?
    private var generation = UUID()
    private var extras: [String: Extra] = [:]
    private var chosen: MenuLine?
    private let orderKey = "thermo.cardOrder"
    private var scan: Task<Void, Never>?

    init(manager: MenuBarManager, navigation: NativeNavigation, manage: @escaping () -> Void) {
        self.manager = manager
        self.navigation = navigation
        self.manage = manage
        super.init()
        panel.onGo = { [weak self] in self?.go($0) }
        panel.onPrivacy = { [weak self] in self?.go(.access) }
        panel.onSpeed = { [weak self] in self?.panel.deck.vitals.testSpeed() }
        panel.onSettings = { [weak self] in self?.options() }
        panel.deck.onFlip = { [weak self] in self?.panel.deck.hint = nil }
        panel.onPick = { [weak self] bead, secondary in self?.pick(bead, secondary) }
        panel.onReorder = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(panel.deck.tray.beads.map(\.id), forKey: orderKey)
        }
        panel.onRelease = { [weak self] bead in
            guard let self, let x = extras[bead.id] else { return }
            manager.assign(x.bundleID, to: .visible)
            loadDetails()
            panel.deck.hint = manager.error ?? tr("Visible")
        }
        panel.onApp = { [weak self] hog, suit, place in
            self?.offer(hog.name, path: hog.path, suit: suit, at: place)
        }
        panel.onClient = { [weak self] client, place in
            self?.offer(client.name, path: client.path, suit: .access, at: place)
        }
        panel.onDismiss = { [weak self] in
            self?.generation = UUID()
            self?.scan?.cancel()
            self?.scan = nil
            self?.extras = [:]
            self?.chosen = nil
        }
    }

    func toggle(_ anchor: CGPoint, _ screen: NSScreen, classic: @escaping () -> Void, switching: Bool = false) {
        if panel.deck.isOpen { panel.dismiss(); return }
        guard switching || Date().timeIntervalSince(panel.closedAt) > 0.18 else { return }
        self.classic = classic
        let deck = panel.deck
        deck.style = Style.saved
        deck.tray.beads = []
        deck.hint = !manager.available ? L("Icon management requires macOS 27") : !manager.enabled ? L("Open settings to add icons") :
            (deck.style == .pane ? L("Click a tile or type to find an icon") : L("Swipe cards or press Space to spread"))
        panel.open(from: anchor, on: screen)
        deck.vitals.networkEnabled = navigation.canAdmit(.init(BuiltinModuleManifests.network.id, "home"))
        deck.vitals.watch(true)
        deck.access.watch(true)
        guard manager.enabled else { return }
        manager.refresh()
        let token = generation
        scan = Task { [weak self, weak manager] in
            await manager?.finishDiscovery()
            guard !Task.isCancelled, let apps = manager?.shelfApps(matching: "") else { return }
            let targets = apps.flatMap { app in
                NSRunningApplication.runningApplications(withBundleIdentifier: app.id).map { (app, $0.processIdentifier) }
            }
            let result = await Task.detached(priority: .utility) {
                targets.flatMap { app, pid -> [Extra] in
                    let items = Extras.elements(pid)
                    return items.enumerated().map { index, element in
                        Extra(bundleID: app.id, pid: pid, index: index, title: Extras.text(element, kAXTitleAttribute), element: element)
                    }
                }
            }.value
            guard !Task.isCancelled, let self, token == generation, manager?.enabled == true else { return }
            load(apps, result)
        }
    }

    private func load(_ apps: [ManagedMenuBarApp], _ result: [Extra]) {
        var beads: [Bead] = []
        let order = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        for app in apps {
            let all = result.filter { $0.bundleID == app.id }
            guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first else { continue }
            let fallback = Extra(bundleID: app.id, pid: running.processIdentifier, index: 0, title: nil, element: nil)
            for x in all.isEmpty ? [fallback] : all {
                guard let owner = NSRunningApplication(processIdentifier: x.pid), owner.bundleIdentifier == x.bundleID else { continue }
                let key = "\(app.id)#\(x.index)"
                let id = extras[key] == nil ? key : key + "-\(x.pid)"
                extras[id] = x
                let name = all.count > 1 ? "\(app.name) · \(x.title ?? String(x.index + 1))" : app.name
                beads.append(Bead(id: id, name: name, detail: manager.sections[app.id].label,
                                  icon: owner.icon ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()))
            }
        }
        panel.deck.tray.beads = beads.sorted { (order.firstIndex(of: $0.id) ?? Int.max) < (order.firstIndex(of: $1.id) ?? Int.max) }
        if !panel.deck.tray.query.isEmpty { panel.deck.tray.refocus() }
        if beads.isEmpty { panel.deck.hint = manager.error ?? tr("No matching icons") }
    }

    private func go(_ suit: Suit) {
        panel.dismiss()
        let m = BuiltinModuleManifests.self
        let route: NativeFeatureRoute
        switch suit {
        case .icons: manage(); return
        case .access:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return
        case .network: route = .init(m.network.id, "home")
        case .storage: route = .init(m.disk.id, "overview")
        case .cpu: route = .init(m.performance.id, "cpu")
        case .memory: route = .init(m.performance.id, "memory")
        }
        if !navigation.show(route) { classic?() }
    }

    private func options() {
        let menu = NSMenu()
        for style in Style.allCases {
            let item = Act(style == .pane ? tr("Glass pane") : tr("Card deck")) { [weak self] in
                guard let self, let screen = panel.screen else { return }
                UserDefaults.standard.set(style.rawValue, forKey: "thermo.panelStyle")
                let anchor = CGPoint(x: panel.frame.minX + panel.deck.origin.x, y: screen.frame.maxY)
                panel.dismiss()
                toggle(anchor, screen, classic: classic ?? {}, switching: true)
            }
            item.state = style == panel.deck.style ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(Act(tr("Classic panel")) { [weak self] in
            UserDefaults.standard.set("classic", forKey: "thermo.panelStyle")
            self?.panel.dismiss(); self?.classic?()
        })
        menu.addItem(.separator())
        menu.addItem(Act(tr("Manage menu bar…")) { [weak self] in self?.go(.icons) })
        if manager.enabled, !extras.isEmpty {
            menu.addItem(Act(L("Hide visible app icons…")) { [weak self] in self?.reviewHiding() })
        }
        if manager.enabled && manager.hasHiddenAssignments {
            let collapsed = manager.reveal == .collapsed
            menu.addItem(Act(collapsed ? tr("Show hidden group") : tr("Collapse groups")) { [weak self] in
                self?.manager.setReveal(collapsed ? .hidden : .collapsed)
            })
            menu.addItem(Act(tr("Restore all icons")) { [weak self] in self?.manager.restoreAll() })
        }
        popUp(menu, at: (panel.contentView!, panel.contentView!.convert(panel.mouseLocationOutsideOfEventStream, from: nil)))
    }

    private func reviewHiding() {
        let ids = Set(extras.values.map(\.bundleID)).filter { manager.sections[$0] == .visible }
        guard let plan = manager.movePlan(for: ids) else { go(.icons); return }
        panel.dismiss()
        let alert = NSAlert()
        alert.messageText = L("Hide visible app icons…")
        alert.informativeText = plan.entries.map { $0.app.name }.joined(separator: ", ") + "\n\n" +
            tr("On macOS 27 this uses a private system interface. Some system icons, including Focus, may disappear while items are hidden. Restore all icons ends the session.")
        alert.addButton(withTitle: tr("Hide now"))
        alert.addButton(withTitle: tr("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn, manager.featureOn, manager.enabled else { return }
        if !manager.move(plan, included: ids, to: .hidden).isEmpty { manager.setReveal(.collapsed) }
        if manager.error != nil { manage() }
    }

    private func offer(_ name: String, path: String?, suit: Suit, at place: (NSView, CGPoint)) {
        let menu = NSMenu()
        if let path, let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.path == path }) {
            menu.addItem(Act(L("Show %@", name)) { [weak self] in self?.panel.dismiss(); app.activate() })
            if app.bundleIdentifier != "com.apple.finder", app.processIdentifier != getpid(), app.activationPolicy == .regular {
                menu.addItem(Act(L("Quit %@", name)) { [weak self] in self?.panel.dismiss(); app.terminate() })
            }
        }
        menu.addItem(Act(suit == .access ? L("Privacy settings") : L("Open details")) { [weak self] in self?.go(suit) })
        popUp(menu, at: place)
    }

    private func pick(_ bead: Bead, _ secondary: Bool) {
        guard let x = extras[bead.id], manager.featureOn, manager.enabled, AXIsProcessTrusted(),
              let owner = NSRunningApplication(processIdentifier: x.pid), owner.bundleIdentifier == x.bundleID else {
            panel.deck.hint = tr("Refresh"); return
        }
        let place = panel.menuPoint(for: bead.id)
        if secondary || x.element == nil {
            let menu = NSMenu()
            menu.addItem(Act(tr("Open app")) { [weak self] in self?.panel.dismiss(); owner.activate() })
            if manager.sections.hiddenBundles(reveal: manager.reveal).contains(x.bundleID) {
                menu.addItem(Act(L("Show for 15 seconds")) { [weak self] in
                    self?.panel.dismiss()
                    self?.manager.revealTemporarily(x.bundleID)
                })
            }
            for section in MenuBarSection.allCases {
                let item = Act(section.label) { [weak self] in
                    self?.manager.assign(x.bundleID, to: section)
                    self?.panel.deck.hint = self?.manager.error ?? section.label
                    self?.loadDetails()
                }
                item.state = manager.sections[x.bundleID] == section ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(Act(tr("Restore all icons")) { [weak self] in self?.manager.restoreAll() })
            popUp(menu, at: place)
            return
        }
        let token = generation
        Extras.queue.async { [weak self] in
            let lines = Extras.menu(of: x)
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.manager.enabled, !owner.isTerminated,
                      let element = x.element, self.panel.deck.isOpen else { return }
                if let lines {
                    let menu = NSMenu()
                    menu.autoenablesItems = false
                    self.fill(menu, lines)
                    self.popUp(menu, at: place)
                    guard let selected = self.chosen, !owner.isTerminated, self.generation == token else { return }
                    self.panel.dismiss()
                    Extras.queue.async { _ = Extras.press(selected.element) }
                } else {
                    self.panel.dismiss()
                    let dismissed = self.generation
                    Extras.queue.async { [weak self] in
                        let result = Extras.press(element)
                        if result == .actionUnsupported || result == .notImplemented || result == .failure {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.generation == dismissed, !self.panel.deck.isOpen,
                                      self.manager.enabled, !owner.isTerminated else { return }
                                if !self.manager.revealTemporarily(x.bundleID) { self.manage() }
                            }
                        }
                    }
                }
            }
        }
    }

    private func loadDetails() {
        let tray = panel.deck.tray
        for i in tray.beads.indices {
            if let x = extras[tray.beads[i].id] { tray.beads[i].detail = manager.sections[x.bundleID].label }
        }
    }
    private func popUp(_ menu: NSMenu, at place: (NSView, CGPoint)) {
        chosen = nil
        panel.busy = true
        menu.popUp(positioning: nil, at: place.1, in: place.0)
        panel.busy = false
        if panel.deck.isOpen { panel.makeKey() }
    }
    private func fill(_ menu: NSMenu, _ lines: [MenuLine]) {
        for l in lines {
            if l.separator { menu.addItem(.separator()); continue }
            let i = LineItem(title: l.title, action: l.children.isEmpty ? #selector(choose(_:)) : nil, keyEquivalent: "")
            i.line = l; i.target = self; i.isEnabled = l.enabled; i.state = l.checked ? .on : .off
            if !l.children.isEmpty { let s = NSMenu(); s.autoenablesItems = false; fill(s, l.children); i.submenu = s }
            menu.addItem(i)
        }
    }
    @objc private func choose(_ i: LineItem) { chosen = i.line }
}

@available(macOS 26, *)
private final class LineItem: NSMenuItem { var line: MenuLine? }
private final class Act: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) { self.run = run; super.init(title: title, action: #selector(go), keyEquivalent: ""); target = self }
    required init(coder: NSCoder) { fatalError() }
    @objc private func go() { run() }
}
