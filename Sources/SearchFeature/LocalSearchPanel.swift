import ThermoUI
import AppKit
import DocumentPreviewAPI
import SearchCore
import SwiftUI
import ThermoL10n

@MainActor final class LocalSearchPanel: NSWindowController, NSWindowDelegate {
    private var previousApplication: NSRunningApplication?
    private var preview: NSWindow?
    private var presentingPreview = false
    private let model: LocalSearchModel
    private let shortcut:LocalSearchShortcut
    private let documentPreview:any DocumentPreviewPresentation
    private let inputSource=SearchInputSource()
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }
    private final class Host<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
    private final class PreviewWindow: NSWindow {
        override func cancelOperation(_ sender: Any?) { close() }
    }
    init(model: LocalSearchModel,shortcut:LocalSearchShortcut,preview:any DocumentPreviewPresentation) {
        self.model = model;self.shortcut=shortcut;self.documentPreview=preview
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                          styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = tr("Search apps and files"); panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true; panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true; panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isReleasedWhenClosed = false; panel.isMovableByWindowBackground = true
        panel.level = .floating; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.becomesKeyOnlyIfNeeded = false; panel.hidesOnDeactivate = false
        super.init(window: panel); panel.delegate = self;model.panel=self
        panel.contentView = Host(rootView: LocalSearchView(model: model,shortcut:shortcut).ignoresSafeArea().preferredColorScheme(.dark))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func retire(){hide(restoreFocus:false);window?.close();model.panel=nil}
    func toggle() { window?.isVisible == true ? hide() : show() }
    func show(settings: Bool = false) {
        guard model.enabled else { return }
        model.start()
        model.applyDefaultFoldersOnce()
        model.refreshApplications()
        model.refreshWindows()
        if window?.isVisible != true {
            inputSource.panelWillShow()
            let front = NSWorkspace.shared.frontmostApplication
            previousApplication = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main, let window {
                let visible = screen.visibleFrame
                window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2, y: visible.maxY - window.frame.height - visible.height * 0.16))
            }
        }
        model.showSettings = settings
        shortcut.refreshCommandSpaceHolder()
        model.submit(); window?.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .localSearchFocus, object: nil)
    }
    func hide(restoreFocus: Bool = true) {
        model.cancelPendingOpen()
        preview?.close(); preview = nil
        window?.orderOut(nil)
        model.forgetWindows()
        inputSource.panelDidHide()
        if restoreFocus, let previousApplication, !previousApplication.isTerminated { previousApplication.activate(options: []) }
        previousApplication = nil
    }
    func windowDidResignKey(_ notification: Notification) {
        guard let search = window, (notification.object as? NSWindow) === search else { return }
        guard !presentingPreview, !model.presentingDialog, !model.showSettings, model.aliasTarget == nil, preview?.isVisible != true else { return }
        hide(restoreFocus: false)
    }
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === preview else { return }
        preview?.contentView = nil; preview = nil
        if window?.isVisible == true { window?.makeKeyAndOrderFront(nil) }
    }
    func previewSelected() {
        guard model.enabled,let item = model.selected, item.kind != .application else { return }
        guard FileManager.default.fileExists(atPath: item.path) else { model.error = tr("This item is no longer available. Check its location and try again."); return }
        let url=URL(fileURLWithPath:item.path).standardizedFileURL
        if let shown=preview,shown.isVisible {
            let sameFile=shown.representedURL?.standardizedFileURL == url
            shown.close();preview=nil
            if sameFile {window?.makeKeyAndOrderFront(nil);return}
        }
        let available = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 900)
        let panel = PreviewWindow(contentRect: NSRect(x: 0, y: 0, width: min(980, available.width - 80), height: min(740, available.height - 80)), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.representedURL=url
        panel.title = item.name; panel.isReleasedWhenClosed = false; panel.level = .floating; panel.delegate = self
        panel.minSize = NSSize(width: 640, height: 400)
        panel.contentView = NSHostingView(rootView: SearchFilePreviewView(item: item,roots:model.preferences.roots,preview:documentPreview,open: { [weak self] in
            self?.model.open(item)
        }, reveal: { [weak self] in
            self?.model.select(item.id); self?.model.revealSelected()
        }))
        presentPreview(panel)
    }
    func presentPreview(_ panel: NSWindow, activateApplication: () -> Void = { NSApp.activate(ignoringOtherApps: true) }) {
        // Activating the app can resign the nonactivating search before the document is visible.
        presentingPreview = true
        defer { presentingPreview = false }
        preview = panel; panel.center(); activateApplication(); panel.makeKeyAndOrderFront(nil)
    }
}

extension Notification.Name { static let localSearchFocus = Notification.Name("dev.thermo.search.focus") }

extension SearchScope {
    var title: String {
        switch self {
        case .all: return tr("All results")
        case .applications: return tr("Applications")
        case .files: return tr("Files")
        case .folders: return tr("Folders")
        case .favorites: return tr("Indexed favorites")
        case .recent: return tr("Recently opened")
        }
    }
}

struct LocalSearchView: View {
    @ObservedObject var model: LocalSearchModel
    @ObservedObject var shortcut:LocalSearchShortcut
    @State private var confirmingSpotlight = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 23, weight: .light)).foregroundStyle(Theme.textSecondary)
                LocalSearchInput(model: model).frame(height: 42)
                if model.searching { ProgressView().controlSize(.small).frame(width: 20) }
                if model.directPath == nil {
                    Picker(tr("Search scope"), selection: Binding(get: { model.scope }, set: { scope in
                        model.selectScope(scope)
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(name: .localSearchFocus, object: nil, userInfo: ["continueTyping": true])
                        }
                    })) {
                        ForEach(SearchScope.allCases, id: \.self) { scope in Text(scope.title).tag(scope) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                    .accessibilityLabel(tr("Search scope"))
                    .help(tr("Choose a search scope (⌘1–6)."))
                }
                Button { model.showSettings = true } label: { Image(systemName: "slider.horizontal.3").frame(width: 28, height: 28).contentShape(Rectangle()) }
                    .buttonStyle(.borderless).help(tr("Search settings")).accessibilityLabel(tr("Search settings"))
            }.padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 14)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if shortcut.offersCommandSpace {
                HStack(spacing: 10) {
                    Image(systemName: "command").foregroundStyle(Theme.accent)
                    if let holder = shortcut.commandSpaceHolder {
                        Text(LocalSearchShortcut.heldMessage(holder)).font(Theme.secondary)
                        Spacer(minLength: 8)
                        Button(tr("Open %@", holder.name)) { if model.enabled {NSWorkspace.shared.open(holder.app)} }
                    } else {
                        Text(tr("Open Thermo search with ⌘Space instead of Spotlight?")).font(Theme.secondary)
                        Spacer(minLength: 8)
                        Button(tr("Use ⌘Space…")) { model.presentingDialog = true; confirmingSpotlight = true }
                    }
                    Button(tr("Not now")) { if model.enabled {shortcut.dismissCommandSpaceOffer()} }.buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                }.buttonStyle(.borderless).tint(Theme.accent)
                    .padding(.horizontal, 22).padding(.vertical, 10).background(Theme.surface)
                if let issue = shortcut.issue {
                    Text(issue).font(Theme.caption).foregroundStyle(Theme.caution).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 22).padding(.bottom, 8).background(Theme.surface)
                }
            }
            if let error = model.error {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.caution)
                    Text(SearchIssueText.text(error)).font(Theme.secondary).textSelection(.enabled)
                    Spacer()
                    Button { model.error = nil } label: { Image(systemName: "xmark").glyphTarget() }.buttonStyle(.plain).help(tr("Dismiss")).accessibilityLabel(tr("Dismiss"))
                }.padding(12).background(Theme.surface)
            }
            if let notice=model.featureNotice {
                Text(notice).font(Theme.secondary).foregroundStyle(Theme.good).frame(maxWidth:.infinity,alignment:.leading).padding(12)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if let answer = model.answer {
                            Button { model.select(LocalSearchModel.answerID); model.copyAnswer() } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "equal").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.accent)
                                        .frame(width: 30, height: 30).accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(answer.display).font(Theme.heading).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                                        Text(answer.question).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    Text(tr("Copy") + " ↩").font(Theme.caption).foregroundStyle(Theme.textTertiary)
                                }.padding(.horizontal, 12).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(SearchResultButtonStyle(selected: model.selection == LocalSearchModel.answerID)).id(LocalSearchModel.answerID)
                                .accessibilityLabel(answer.question + " = " + answer.display).accessibilityHint(tr("Copies the result"))
                        }
                        if model.visibleItems.isEmpty && model.featureChoices.isEmpty && model.answer == nil && model.commands.isEmpty && !model.searching {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(emptyTitle).font(Theme.heading)
                                if let path = model.directPath {
                                    Text(tr("Check the path. The item may have moved, been deleted, or its disk may be disconnected.")).font(Theme.body).foregroundStyle(Theme.textSecondary)
                                    Text(path).font(Theme.caption).foregroundStyle(Theme.textTertiary).textSelection(.enabled)
                                } else if model.scope == .favorites && model.query.isEmpty {
                                    Text(tr("Use Add favorite on an indexed search result to keep it here.")).font(Theme.body).foregroundStyle(Theme.textSecondary)
                                } else if model.scope == .recent && model.query.isEmpty {
                                    Text(tr("Indexed items opened from Thermo search appear here, most recent first.")).font(Theme.body).foregroundStyle(Theme.textSecondary)
                                } else if model.preferences.roots.isEmpty && [.all, .files, .folders].contains(model.scope) {
                                    Text(tr("Add folders to search local files. Everything stays on this Mac.")).font(Theme.body).foregroundStyle(Theme.textSecondary)
                                    Button(tr("Add folders…")) { model.chooseFolder() }
                                } else {
                                    Text(model.indexing ? tr("Indexing file names. More results will appear as folders are read.") : tr("Try part of a name, an abbreviation or a different spelling.")).font(Theme.body).foregroundStyle(Theme.textSecondary)
                                }
                                if model.scope != .all && model.directPath == nil {
                                    Button(tr("Search all results")) { model.selectScope(.all) }.buttonStyle(.link)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(28)
                        }
                        ForEach(model.leadingItems) { resultRow($0) }
                        ForEach(model.commands) { commandRow($0) }
                        // What it stores and which permissions it needs are on the sheet that opens.
                        ForEach(model.featureChoices){item in
                            Button {model.select("feature:"+item.id);model.reviewFeature(item)} label: {
                                HStack(spacing:12){
                                    Image(systemName:item.symbol).font(.system(size:18)).foregroundStyle(Theme.textSecondary).frame(width:30,height:30)
                                    VStack(alignment:.leading,spacing:3){
                                        Text(item.name).font(Theme.rowTitle)
                                        Text(item.summary).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                                    }
                                    Spacer(minLength:8);Text(tr("Enable…")).font(Theme.label).foregroundStyle(Theme.accent)
                                }.padding(.horizontal,12).padding(.vertical,9).frame(maxWidth:.infinity,alignment:.leading)
                            }.buttonStyle(SearchResultButtonStyle(selected: model.selection == "feature:"+item.id)).id("feature:"+item.id).accessibilityIdentifier("feature-discovery-"+item.id)
                        }
                        ForEach(model.trailingItems) { resultRow($0) }
                    }.padding(8)
                }.onChange(of: model.selection) { id in if let id { proxy.scrollTo(id, anchor: .center) } }
            }.frame(maxHeight: .infinity)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let selected = model.selected {
                HStack(spacing: 12) {
                    HStack(spacing: 2) {
                        Button { model.openSelected() } label: {
                            SearchActionLabel(title: tr("Open"), symbol: "arrow.up.forward.app", keys: "↩", primary: true)
                        }
                        if model.canOpenInPreview {
                            Divider().frame(height: 12)
                            Menu {
                                Button(tr("Open with Preview")) { model.openInPreview() }
                            } label: { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).frame(width: 17, height: 24) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel(tr("Open with Preview")).help(tr("Open with Preview"))
                        }
                    }
                    .padding(.horizontal, 5).background(Theme.accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                    Button { model.revealSelected() } label: {
                        SearchActionLabel(title: tr("Show in Finder"), symbol: "folder", keys: "⌘↩")
                    }
                    if selected.kind != .application {
                        Button { model.panel?.previewSelected() } label: {
                            SearchActionLabel(title: tr("Preview"), symbol: "eye", keys: "⌘Y")
                        }
                    }
                    Spacer(minLength: 0)
                    Menu { resultActions(selected) } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(tr("More actions")).help(tr("More actions"))
                }
                .buttonStyle(.borderless).font(Theme.secondary)
                .padding(.horizontal, 20).padding(.vertical, 8)
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
            HStack(spacing: 8) {
                if model.directPath != nil {
                    Image(systemName: "internaldrive")
                    Text(model.selected != nil ? tr("Path ready · no indexing needed") : tr("Local path"))
                } else if model.indexing { ProgressView().controlSize(.mini); Text(tr("Indexing…")) }
                else if model.response.limited { Text(tr("More matches; refine search")).foregroundStyle(Theme.caution) }
                else if !model.response.complete { Text(tr("Some results are unavailable")).foregroundStyle(Theme.caution) }
                else if model.scope != .all { Text(model.scope.title) }
                else if model.preferences.roots.isEmpty {
                    Button(tr("Add folders…")) { model.chooseFolder() }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                } else { Text(tr("Local search")) }
                if model.response.query == model.query && model.response.hasMoreResults == true {
                    Text(tr("Showing %1$@ results", String(model.visibleItems.count)))
                    if model.canShowMore {
                        Button(tr("Show more results")) { model.showMoreResults() }
                            .buttonStyle(.link).disabled(model.searching)
                    } else if !model.response.limited { Text(tr("More matches; refine search")).foregroundStyle(Theme.caution) }
                }
                Spacer()
                if let selected = model.selected {
                    Text(selected.name).lineLimit(1).truncationMode(.middle).help(selected.path)
                }
            }.font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(1).padding(.horizontal, 20).padding(.vertical, 10)

        }.foregroundStyle(Theme.textPrimary).background(Theme.canvas)
            .sheet(item:$model.featureReview,onDismiss:{model.cancelFeatureReview()}) {item in
                FeatureEnableReview(name:item.name,summary:item.summary,storage:item.storage,permissions:item.permissions,enable:model.enableReviewedFeature,cancel:model.cancelFeatureReview)
            }
            .sheet(isPresented: $model.showSettings) { LocalSearchSettings(model:model,shortcut:shortcut) }
            .alert(tr("Use ⌘Space for Thermo search?"), isPresented: $confirmingSpotlight) {
                Button(tr("Cancel"), role: .cancel) { model.presentingDialog = false }
                Button(tr("Use ⌘Space")) { model.presentingDialog = false; if model.enabled {shortcut.takeOverSpotlight()} }
            } message: {
                Text(tr("Thermo turns off Spotlight's ⌘Space in Keyboard Shortcuts. Spotlight still opens from the menu bar. Give it back in Search settings, or by choosing another search shortcut."))
            }
            .sheet(item: $model.aliasTarget) { item in LocalSearchAlias(model: model, item: item) }
    }
    private var emptyTitle: String {
        if model.directPath != nil { return tr("This path is unavailable") }
        if model.scope == .all { return model.query.isEmpty ? tr("Your apps, one shortcut away") : tr("No matching apps or files") }
        return tr("No results in this scope")
    }

    private func resultRow(_ item: SearchItem) -> some View {
        Button { model.select(item.id); model.open(item) } label: {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.path)).resizable().frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.name).font(Theme.rowTitle).lineLimit(1).truncationMode(.middle)
                            .help(item.name)
                        if item.favorite { Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(Theme.caution) }
                        if let alias = item.alias { Text(alias).font(Theme.caption).foregroundStyle(Theme.accent) }
                    }
                    Text((item.path as NSString).deletingLastPathComponent).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(item.kind == .application ? tr("Application") : item.kind == .folder ? tr("Folder") : tr("File")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }.padding(.horizontal, 12).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(SearchResultButtonStyle(selected: model.selection == item.id)).id(item.id)
            .accessibilityLabel(item.name + ", " + item.path).accessibilityValue(model.selection == item.id ? tr("Selected") : "")
            .contextMenu { resultActions(item) }
    }
    private func commandRow(_ command: SearchCommand) -> some View {
        Button { model.select(command.id); model.run(command) } label: {
            HStack(spacing: 12) {
                if case .window(let window) = command.action, let path = window.appPath {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 24, height: 24)
                        .frame(width: 30, height: 30).accessibilityHidden(true)
                } else if case .bookmark(let bookmark) = command.action, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bookmark.browserID) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 24, height: 24)
                        .frame(width: 30, height: 30).accessibilityHidden(true)
                } else {
                    Image(systemName: command.symbol).font(.system(size: 17)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 30, height: 30).accessibilityHidden(true)
                }
                Text(command.name).font(Theme.rowTitle).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(command.kindName).font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(1).fixedSize()
            }.padding(.horizontal, 12).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(SearchResultButtonStyle(selected: model.selection == command.id)).id(command.id)
            .accessibilityLabel(command.name + ", " + command.kindName).accessibilityValue(model.selection == command.id ? tr("Selected") : "")
    }

    @ViewBuilder private func resultActions(_ item: SearchItem) -> some View {
        Button(tr("Open")) { model.select(item.id); model.open(item) }
        Button(tr("Show in Finder")) { model.select(item.id); model.revealSelected() }
        if item.kind != .application { Button(tr("Preview")) { model.select(item.id); model.panel?.previewSelected() } }
        if model.canOpenInPreview(item) {
            Button(tr("Open with Preview")) { model.select(item.id); model.openInPreview() }
        }
        Button(tr("Copy path")) { model.select(item.id); model.copySelectedPath() }
        Divider()
        Button(item.favorite ? tr("Remove favorite") : tr("Add favorite")) { model.favorite(item) }
        Button(tr("Set alias…")) { model.aliasTarget = item }
    }
}

private struct SearchResultButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, selected: selected)
    }
    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @State private var hovered = false

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: Theme.radiusSmall)
                        .fill(selected || configuration.isPressed ? Theme.surfaceActive : hovered ? Theme.surfaceRaised : Color.clear)
                }
                .overlay(alignment: .leading) {
                    if selected {
                        Capsule().fill(Theme.accent).frame(width: 3, height: 22).padding(.leading, 2)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                .onHover { hovered = $0 }
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

private struct SearchActionLabel: View {
    let title: String
    let symbol: String
    let keys: String
    var primary = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(primary ? Theme.accent : Theme.textSecondary)
            Text(title).fontWeight(primary ? .semibold : .medium)
            Text(keys).font(Theme.mono).foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 3).accessibilityHidden(true)
        }
        .fixedSize().padding(.horizontal, 4).frame(minHeight: 27)
        .background(hovered ? Theme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle()).onHover { hovered = $0 }
    }
}

private struct LocalSearchInput: NSViewRepresentable {
    @ObservedObject var model: LocalSearchModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> Input {
        let field = Input(); field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 24, weight: .regular); field.textColor = .labelColor
        field.placeholderString = tr("Search apps and files"); field.delegate = context.coordinator
        field.setAccessibilityLabel(tr("Search apps and files")); field.model = model
        context.coordinator.field = field
        return field
    }
    func updateNSView(_ field: Input, context: Context) {
        if field.stringValue != model.query, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true { field.stringValue = model.query }
    }
    final class Input: NSTextField {
        weak var model: LocalSearchModel?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); DispatchQueue.main.async { [weak self] in if let self { self.window?.makeFirstResponder(self) } } }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.contains(.command), (currentEditor() as? NSTextView)?.hasMarkedText() != true else { return super.performKeyEquivalent(with: event) }
            if model?.directPath == nil, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
               let key = event.charactersIgnoringModifiers.flatMap(Int.init), (1...SearchScope.allCases.count).contains(key) {
                model?.selectScope(SearchScope.allCases[key - 1])
                return true
            }
            if event.keyCode == 16 { model?.panel?.previewSelected(); return true }
            if event.keyCode == 36 { model?.revealSelected(); return true }
            if event.keyCode == 8, event.modifierFlags.contains(.shift) { model?.copySelectedPath(); return true }
            return super.performKeyEquivalent(with: event)
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: LocalSearchModel
        weak var field: Input?
        private var focus: NSObjectProtocol?
        init(model: LocalSearchModel) {
            self.model = model
            super.init()
            focus = NotificationCenter.default.addObserver(forName: .localSearchFocus, object: nil, queue: .main) { [weak self] note in
                let continueTyping = note.userInfo?["continueTyping"] as? Bool == true
                MainActor.assumeIsolated {
                    guard let field = self?.field, field.window?.makeFirstResponder(field) == true else { return }
                    if continueTyping, let editor = field.currentEditor() as? NSTextView {
                        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                    }
                }
            }
        }
        deinit { if let focus { NotificationCenter.default.removeObserver(focus) } }
        func controlTextDidChange(_ notification: Notification) { if let field { model.query = field.stringValue } }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)): model.move(1)
            case #selector(NSResponder.moveUp(_:)): model.move(-1)
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.command) == true { model.revealSelected() }
                else { model.openSelected() }
            case #selector(NSResponder.cancelOperation(_:)):
                if !model.query.isEmpty { model.query = "" } else { model.panel?.hide() }
            default: return false
            }
            return true
        }
    }
}

private struct LocalSearchAlias: View {
    @ObservedObject var model: LocalSearchModel
    let item: SearchItem
    @State private var alias = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("Search alias")).font(Theme.heading)
            Text(item.name).font(Theme.body)
            TextField(tr("Short name or abbreviation"), text: $alias).textFieldStyle(.roundedBorder)
            Text(tr("An exact alias appears before other matches. Leave empty to remove it.")).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            HStack { Spacer(); Button(tr("Cancel")) { model.aliasTarget = nil }; Button(tr("Save")) { model.saveAlias(alias, for: item) }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 440).background(Theme.canvas).onAppear { alias = item.alias ?? "" }
    }
}

private struct LocalSearchSettings: View {
    @ObservedObject var model: LocalSearchModel
    @ObservedObject var shortcut:LocalSearchShortcut
    @State private var hidden = false
    @AppStorage(SearchInputSource.preferenceKey) private var asciiInput = true
    @State private var ignores = true
    @State private var patterns = ""
    @State private var confirmingSpotlight = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(tr("Search settings"), systemImage: "slider.horizontal.3").font(Theme.heading)
                Spacer()
                Button(tr("Done")) { model.showSettings = false }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label(tr("Search folders"), systemImage: "folder").font(Theme.rowTitle)
                        Spacer()
                        Button(tr("Add folders…")) { model.chooseFolder() }
                        Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                            .help(tr("Refresh index")).accessibilityLabel(tr("Refresh index"))
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(model.preferences.roots, id: \.self) { root in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(root).font(Theme.body).textSelection(.enabled)
                                        if let status = model.response.roots.first(where: { $0.path == root }) {
                                            Text(!status.available ? tr("Folder unavailable") : status.issue != nil ? tr("Some files could not be read") : status.indexedAt == 0 ? tr("Waiting to index") : tr("%@ indexed items", String(status.count)))
                                                .font(Theme.caption).foregroundStyle(status.issue == nil ? Theme.textTertiary : Theme.caution)
                                        }
                                    }
                                    Spacer()
                                    Button { model.removeFolder(root) } label: { Image(systemName: "minus.circle").glyphTarget() }.buttonStyle(.plain).help(tr("Remove folder")).accessibilityLabel(tr("Remove folder") + " " + root)
                                }
                            }
                        }
                    }.frame(height: min(130, max(56, CGFloat(model.preferences.roots.count) * 60)))
                    Toggle(tr("Include hidden files"), isOn: $hidden)
                    Toggle(tr("Respect .gitignore, .ignore and .thermoignore"), isOn: $ignores)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Excluded names or glob patterns, one per line")).font(Theme.secondary)
                        TextEditor(text: $patterns).font(Theme.mono).frame(height: 70).scrollContentBackground(.hidden).padding(6).background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    HStack { Spacer(); Button(tr("Apply file settings")) {
                        var next = model.preferences; next.includeHiddenFiles = hidden; next.respectIgnoreFiles = ignores
                        next.excludedPatterns = patterns.components(separatedBy: .newlines).filter { !$0.isEmpty }; model.configure(next)
                    } }
                    Divider()
                    Toggle(isOn: Binding(get:{asciiInput},set:{if model.enabled{asciiInput=$0}})) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tr("Switch to English input while searching"))
                            Text(tr("Letters such as xtsz go straight to search instead of the input method. The previous input method comes back when search closes.")).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    HStack { Text(tr("Global search shortcut")).font(Theme.rowTitle); Spacer(); SearchShortcutRecorder(model:shortcut,available:{model.enabled}).frame(width: 220, height: 28); Button(tr("Remove")) { if model.enabled {shortcut.apply(nil)} } }
                    if let issue = shortcut.issue { Text(issue).font(Theme.caption).foregroundStyle(Theme.caution) }
                    if shortcut.spotlightReleased || shortcut.binding?.sameGesture(LocalSearchShortcut.commandSpace) != true { HStack {
                        if let holder = shortcut.commandSpaceHolder, !shortcut.spotlightReleased {
                            Text(LocalSearchShortcut.heldMessage(holder)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Button(tr("Open %@", holder.name)) { if model.enabled {NSWorkspace.shared.open(holder.app)} }
                        } else {
                            Text(shortcut.spotlightReleased ? tr("Spotlight's ⌘Space is turned off so Thermo search can use it.") : tr("⌘Space is Spotlight's shortcut. Thermo can turn it off and use it for search."))
                                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            if shortcut.spotlightReleased { Button(tr("Give ⌘Space back to Spotlight")) { if model.enabled {shortcut.giveBackToSpotlight()} } }
                            else { Button(tr("Use ⌘Space…")) { confirmingSpotlight = true } }
                        }
                    } }
                    HStack { Text(tr("History, aliases and file names stay on this Mac.")).font(Theme.caption).foregroundStyle(Theme.textSecondary); Spacer(); Button(tr("Clear search history")) { model.clearHistory() } }
                }.padding(20)
            }
        }.frame(width: 590, height: 440).foregroundStyle(Theme.textPrimary).background(Theme.canvas)
            .alert(tr("Use ⌘Space for Thermo search?"), isPresented: $confirmingSpotlight) {
                Button(tr("Cancel"), role: .cancel) {}
                Button(tr("Use ⌘Space")) { if model.enabled {shortcut.takeOverSpotlight()} }
            } message: {
                Text(tr("Thermo turns off Spotlight's ⌘Space in Keyboard Shortcuts. Spotlight still opens from the menu bar. Give it back in Search settings, or by choosing another search shortcut."))
            }
            // Re-checked on return from another app, where the user may have just changed its shortcut.
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in if model.enabled {shortcut.refreshCommandSpaceHolder()} }
            .onAppear { if model.enabled {shortcut.refreshCommandSpaceHolder()}; hidden = model.preferences.includeHiddenFiles; ignores = model.preferences.respectIgnoreFiles; patterns = model.preferences.excludedPatterns.joined(separator: "\n") }
    }
}
