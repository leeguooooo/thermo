import ThermoUI
import AVKit
import AppKit
import CleanKit
import CloudDriveKit
import MediaToolsKit
import SwiftUI
import ThermoL10n
import UniformTypeIdentifiers
import VideoKit

private enum DownloadWorkspace { case add, queue }

/// Link inspection and the transfer queue keep their own place while downloads continue in the background.
struct YunXDownloadPage: View {
    @ObservedObject var model: YunXDownloadModel
    @ObservedObject var setup: YunXChromeUseSetup
    var refreshClipboard: () -> Void = {}
    @FocusState private var linkFocused: Bool
    @State private var accountsShown = false
    @State private var settingsShown = false
    @State private var chosenWorkspace: DownloadWorkspace?
    @State private var queueFilter = YunXQueueFilter.all
    @State private var queueSearch = ""
    @State private var newJobsAvailable = false
    @State private var queueTop = 0
    private var workspace: DownloadWorkspace {
        chosenWorkspace ?? (model.jobs.isEmpty || model.browsing || model.video != nil || !model.link.isEmpty ? .add : .queue)
    }

    /// A column narrower than the page reads as one task, and keeps the size column near the name.
    /// It starts where every other page starts, so switching pages does not shift the title.
    static let columnWidth: CGFloat = 760

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            header
            HStack(spacing: Theme.Space.m) {
                ThermoTabs(selection: Binding(get: { workspace }, set: { chosenWorkspace = $0 }),
                           options: [(.add, tr("New download")), (.queue, tr("Queue (%1$@)", String(model.jobs.count)))],
                           label: tr("Downloads"))
                if newJobsAvailable {
                    Button(tr("View new downloads")) {
                        queueFilter = .all; queueSearch = ""; queueTop += 1
                        chosenWorkspace = .queue; newJobsAvailable = false
                    }.buttonStyle(.borderless)
                }
            }
            if workspace == .queue {
                YunXJobList(model: model, filter: $queueFilter, search: $queueSearch,
                            newDownload: { chosenWorkspace = .add; linkFocused = true }).id(queueTop)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.l) {
                        pasteField
                        messages
                        if model.keychainAuthorizationRequired { keychainAuthorization }
                        if setup.state == .missing || setup.state == .notConnected {
                            YunXChromeUseCard(setup: setup, prominentAction: false)
                        }
                        if model.browsing { YunXFileList(model: model).disabled(model.busy) }
                        if let video = model.video { YunXVideoList(model: model, video: video).disabled(model.busy) }
                        if !model.browsing, model.video == nil { emptyState }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, Theme.Space.xl)
                }
            }
        }
        .frame(maxWidth: Self.columnWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: Theme.pageWidth, alignment: .leading)
        .padding(.horizontal, Theme.pagePadding).padding(.top, Theme.pageTop)
        .frame(maxWidth: .infinity)
        // The Theme is drawn for the dark window; a light system must not recolor fields on it.
        .environment(\.colorScheme, .dark)
        .onAppear {
            // Keychain first, in the background; the authorization state follows once it has answered.
            model.reloadAccountsInBackground()
            model.startBackgroundRefresh()
            Task { await setup.refresh() }
        }
        .task(id: model.notice) {
            guard model.notice != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { withAnimation(Theme.quick) { model.notice = nil } }
        }
        .onChange(of: model.lastEnqueued) { id in
            if id != nil { newJobsAvailable = true }
        }
        .onChange(of: model.link) { newLink in
            if model.passcode.isEmpty { model.passcodeAsked = false }
            if !newLink.isEmpty { chosenWorkspace = .add }
        }
        .sheet(isPresented: $accountsShown) { YunXAccountsSheet(model: model, setup: setup) }
        .sheet(isPresented: $settingsShown) { YunXSettingsSheet(model: model, refreshClipboard: refreshClipboard) }
        .sheet(item: Binding(get: { model.preview }, set: { if $0 == nil { model.closePreview() } })) { preview in
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack {
                    Text(preview.title).font(Theme.heading).lineLimit(1)
                    Spacer()
                    Button(tr("Close")) { model.closePreview() }.buttonStyle(PillButtonStyle())
                }
                VideoPlayer(player: preview.player).onAppear { preview.player.play() }
            }.padding(Theme.Space.m).frame(width: 760, height: 500)
        }
        .sheet(isPresented: Binding(get: { model.savePicker != nil }, set: { if !$0 { model.savePicker = nil } })) {
            YunXSavePickerSheet(model: model)
        }
        .sheet(isPresented: Binding(get: { model.torrentPick != nil }, set: { if !$0 { model.cancelTorrent() } })) {
            YunXTorrentSheet(model: model)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(tr("YunX Download")).font(Theme.pageTitle).foregroundStyle(Theme.textPrimary).accessibilityAddTraits(.isHeader)
            StatusTag(text: tr("Experimental")).help(tr("Experimental · not verified with real accounts"))
            Spacer()
            YunXToolbarButton(symbol: "person.crop.circle", label: tr("Accounts")) { accountsShown = true }
            YunXToolbarButton(symbol: "gearshape", label: tr("Download settings")) { settingsShown = true }
        }
    }

    private var keychainAuthorization: some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: "lock.shield").foregroundStyle(Theme.textSecondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(tr("Saved logins are locked")).font(Theme.body).foregroundStyle(Theme.textPrimary)
                Text(tr("Allow access to restore your accounts and downloads. Thermo will not ask automatically."))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if model.authorizingKeychain { ProgressView().controlSize(.small) }
            Button(tr("Allow Keychain access")) { Task { await model.authorizeKeychain() } }
                .buttonStyle(PillButtonStyle(prominent: true))
                .disabled(model.authorizingKeychain)
        }
        .padding(Theme.Space.m)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.surfaceRaised))
    }

    private var pasteField: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: "link").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                TextField(tr("Paste a share, video or magnet link"), text: $model.link)
                    .textFieldStyle(.plain).font(.system(size: 15)).focused($linkFocused)
                    .accessibilityLabel(tr("Paste a share, video or magnet link"))
                    .onSubmit { Task { await model.open() } }
                if model.busy { ProgressView().controlSize(.small) }
                Button(tr("Open")) { Task { await model.open() } }
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(model.busy || model.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.leading, 14).padding(.trailing, 8).frame(height: 48)
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.surfaceRaised))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                .strokeBorder(linkFocused ? Theme.accent : Theme.border, lineWidth: linkFocused ? 1.5 : 1))
            HStack(spacing: Theme.Space.m) {
                if model.passcodeAsked || !model.passcode.isEmpty {
                    TextField(tr("Passcode (if any)"), text: $model.passcode)
                        .textFieldStyle(.plain).font(Theme.body)
                        .onSubmit { Task { await model.open() } }
                        .padding(.horizontal, 10).frame(width: 160, height: 28)
                        .background(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous).fill(Theme.surface))
                        .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous).strokeBorder(Theme.hairline))
                }
                Button(action: pickTorrent) {
                    Label(tr("Open .torrent…"), systemImage: "doc.badge.plus")
                }
                .buttonStyle(.link).font(Theme.secondary)
                Spacer()
            }
        }
    }

    @ViewBuilder private var messages: some View {
        if let error = model.error { NoticeBanner(text: error, dismiss: { model.error = nil }) }
        if let notice = model.notice { NoticeBanner(text: notice, dismiss: { model.notice = nil }).transition(.opacity) }
        if model.importingLogin { NoticeBanner(text: tr("Checking your Chrome login…"), busy: true) }
        if let target = model.chromeWaiting { YunXChromeWaiting(model: model, target: target) }
        if let url = model.pendingP2P {
            prompt(tr("P2P downloads need the Gopeed engine, fetched from its GitHub release."), decline: tr("Cancel"), { model.pendingP2P = nil }) {
                Task { await model.installP2P() }
            }.id(url)
        }
        if model.installingP2P { NoticeBanner(text: tr("Installing the P2P engine…"), busy: true) }
        if model.pendingFfmpeg != nil {
            prompt(tr("Merging video and audio works best with FFmpeg, fetched from martin-riedl.de."), decline: tr("Use built-in"), { model.declineFfmpeg() }) {
                Task { await model.installFfmpeg() }
            }
        }
        if model.installingFfmpeg { NoticeBanner(text: tr("Installing FFmpeg…"), busy: true) }
    }

    private func prompt(_ text: String, decline: String, _ no: @escaping () -> Void, install: @escaping () -> Void) -> some View {
        HStack(spacing: Theme.Space.m) {
            Text(text).font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(decline, action: no).buttonStyle(PillButtonStyle()).controlSize(.small)
            Button(tr("Install"), action: install).buttonStyle(PillButtonStyle(prominent: true)).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Theme.radiusSmall + 2, style: .continuous).fill(Theme.surface))
    }

    /// Says what the field takes, then stays out of the way.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Supported links"))
            InspectorPanel {
                hint("externaldrive.badge.icloud", tr("Drive shares"), tr("Quark, UC, Xunlei, 115, 123, 139 and more"))
                InspectorDivider(inset: 50)
                hint("play.rectangle", tr("Video pages"), tr("Bilibili, Douyin, Xiaohongshu, Kuaishou, Weibo, AcFun, Pixiv"))
                InspectorDivider(inset: 50)
                hint("arrow.triangle.branch", tr("Magnets and torrents"), tr("Pick the files you want before it starts"))
            }
        }
    }

    private func hint(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Theme.textSecondary)
                .frame(width: 22).accessibilityHidden(true)
            Text(title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                .frame(minWidth: 95, alignment: .leading)
            Text(detail).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
        .frame(minHeight: 36).accessibilityElement(children: .combine)
    }

    private func pickTorrent() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.openTorrent(url) }
    }
}

struct YunXToolbarButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                .foregroundStyle(hover ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Theme.surfaceRaised : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }.help(label).accessibilityLabel(label)
    }
}

/// A small icon that shows on a hovered row.
struct YunXRowIcon: View {
    let symbol: String
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textSecondary)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}

struct YunXChromeWaiting: View {
    @ObservedObject var model: YunXDownloadModel
    let target: YunXLoginTarget

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            ProgressView().controlSize(.small)
            Text(tr("Finish signing in to %1$@ in Chrome", target.title)).font(Theme.secondary).foregroundStyle(Theme.textPrimary)
            Spacer()
            Button(tr("Cancel")) { model.cancelChromeLogin() }.buttonStyle(PillButtonStyle()).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: Theme.radiusSmall + 2, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall + 2, style: .continuous).strokeBorder(Theme.hairline))
    }
}

/// Fixed column widths, shared by the file list and the downloads, so sizes line up down the page.
private enum Columns {
    static let size: CGFloat = 112
    static let trailing: CGFloat = 84
}

struct YunXFileList: View {
    @ObservedObject var model: YunXDownloadModel

    private var pickable: [DriveFile] { model.files }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            breadcrumbs
            InspectorPanel {
                HStack(spacing: Theme.Space.s) {
                    SelectAllButton(available: pickable.count, selected: model.selected.count,
                                    selectAll: { model.selected = Set(pickable.map(\.id)) }, clear: { model.selected = [] })
                    Spacer()
                    if model.canSaveToDrive {
                        Button(tr("Save to drive")) { Task { await model.beginSave() } }
                            .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.selected.isEmpty)
                    }
                    Button(tr("Download selected")) { model.downloadSelected() }
                        .buttonStyle(PillButtonStyle(prominent: true)).controlSize(.small).disabled(model.selected.isEmpty)
                }
                .padding(.horizontal, Theme.Space.m).frame(height: 40)
                Rectangle().fill(Theme.hairline).frame(height: 1)
                if model.files.isEmpty {
                    if model.busy { SkeletonBar(height: 10).padding(Theme.Space.l) }
                    else { EmptyState(symbol: "folder", title: tr("This folder is empty.")) }
                }
                ForEach(Array(model.files.enumerated()), id: \.element.id) { index, file in
                    if index > 0 { InspectorDivider(inset: 0) }
                    YunXFileRow(model: model, file: file)
                }
            }
        }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 4) {
            ForEach(Array(model.path.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                }
                Button(item.name) { Task { await model.goUp(to: index) } }
                    .buttonStyle(.plain).lineLimit(1).truncationMode(.middle)
                    .font(index == model.path.count - 1 ? Theme.rowTitle : Theme.body)
                    .foregroundStyle(index == model.path.count - 1 ? Theme.textPrimary : Theme.textSecondary)
                    .disabled(index == model.path.count - 1)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 2)
    }
}

struct YunXFileRow: View {
    @ObservedObject var model: YunXDownloadModel
    let file: DriveFile
    @State private var hover = false

    private var selected: Bool { model.selected.contains(file.id) }

    private func toggle() {
        if selected { model.selected.remove(file.id) } else { model.selected.insert(file.id) }
    }

    private func activate() {
        if file.isDirectory { Task { await model.enter(file) } } else { toggle() }
    }

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            SelectToggle(selected: selected, label: file.name, toggle: toggle)
            Image(systemName: file.isDirectory ? "folder.fill" : YunXFileIcon.symbol(file.name)).font(.system(size: 13))
                .foregroundStyle(file.isDirectory ? Theme.accent : Theme.textTertiary).frame(width: 18).accessibilityHidden(true)
            Text(file.name).font(Theme.body).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Opening a folder is a tap on the row and the buttons need a pointer; VoiceOver gets both here.
                .accessibilityAddTraits(file.isDirectory ? .isButton : [])
                .accessibilityAction { activate() }
                .accessibilityAction(named: tr("Download")) { model.downloadSelected(only: file) }
            Text(file.isDirectory ? "" : ByteFormat.string(file.size)).font(Theme.figure(.row, weight: .regular)).foregroundStyle(Theme.textSecondary)
                .frame(width: Columns.size, alignment: .trailing)
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if hover {
                    if model.previewable(file) { YunXRowIcon(symbol: "play", label: tr("Preview")) { Task { await model.preview(file) } } }
                    YunXRowIcon(symbol: "arrow.down.to.line", label: tr("Download")) { model.downloadSelected(only: file) }
                } else if file.isDirectory {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                        .frame(width: 24, height: 24).accessibilityHidden(true)
                }
            }.frame(width: Columns.trailing)
        }
        .padding(.leading, Theme.Space.s).padding(.trailing, Theme.Space.m).frame(height: 36)
        .background(selected ? Theme.accent.opacity(0.13) : hover ? Theme.surface : .clear)
        .contentShape(Rectangle())
        .onTapGesture { activate() }
        .onHover { hover = $0 }
    }
}

enum YunXFileIcon {
    static func symbol(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4", "mkv", "mov", "avi", "webm", "flv", "ts", "wmv", "rmvb": return "film"
        case "mp3", "flac", "m4a", "wav", "aac": return "music.note"
        case "jpg", "jpeg", "png", "gif", "webp", "heic": return "photo"
        case "zip", "rar", "7z", "tar", "gz": return "doc.zipper"
        default: return "doc"
        }
    }
}

struct YunXVideoList: View {
    @ObservedObject var model: YunXDownloadModel
    let video: VideoParseResult

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title.isEmpty ? video.platform.displayName : video.title).font(Theme.heading).foregroundStyle(Theme.textPrimary).lineLimit(2)
                ForEach([video.author, video.notice].filter { !$0.isEmpty }, id: \.self) {
                    Text($0).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                }
            }.padding(.horizontal, 2)
            InspectorPanel {
                if !video.qualities.isEmpty {
                    Picker(tr("Quality"), selection: Binding(get: { video.selectedQn }, set: { qn in Task { await model.selectQuality(qn) } })) {
                        ForEach(video.qualities, id: \.qn) { Text($0.label).tag($0.qn) }
                    }.frame(maxWidth: 240).padding(Theme.Space.s)
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                }
                ForEach(Array(video.medias.enumerated()), id: \.offset) { index, media in
                    if index > 0 { InspectorDivider(inset: Theme.Space.m) }
                    HStack(spacing: Theme.Space.s) {
                        Text(YunXDownloadModel.fileName(media, title: video.title)).font(Theme.body).foregroundStyle(Theme.textPrimary)
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                        if !media.quality.isEmpty { Text(media.quality).font(Theme.secondary).foregroundStyle(Theme.textSecondary) }
                        if model.previewable(media) { YunXRowIcon(symbol: "play", label: tr("Preview")) { Task { await model.preview(media) } } }
                        YunXRowIcon(symbol: "arrow.down.to.line", label: tr("Download")) { model.download(media) }
                    }.padding(.horizontal, Theme.Space.m).frame(height: 36)
                }
            }
        }
    }
}

enum YunXQueueFilter: CaseIterable, Hashable {
    case all, transferring, waiting, failed, finished, cancelled

    init(_ state: YunXJob.State) {
        switch state {
        case .running, .queued: self = .transferring
        case .notStarted, .paused: self = .waiting
        case .failed: self = .failed
        case .finished: self = .finished
        case .cancelled: self = .cancelled
        }
    }

    var title: String {
        switch self {
        case .all: return tr("All downloads")
        case .transferring: return tr("In progress")
        case .waiting: return tr("Awaiting resume")
        case .failed: return tr("Failed")
        case .finished: return tr("Finished")
        case .cancelled: return tr("Cancelled")
        }
    }

    func matching(_ jobs: [YunXJob], search: String) -> [YunXJob] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return jobs.filter { job in
            guard self == .all || self == Self(job.state) else { return false }
            if term.isEmpty || job.name.localizedCaseInsensitiveContains(term) || job.relativeName.localizedCaseInsensitiveContains(term) { return true }
            if case let .failed(message) = job.state { return message.localizedCaseInsensitiveContains(term) }
            return false
        }
    }
}

struct YunXJobList: View {
    @ObservedObject var model: YunXDownloadModel
    @Binding var filter: YunXQueueFilter
    @Binding var search: String
    let newDownload: () -> Void
    @State private var collapsed: Set<String> = []

    var body: some View {
        let visible = filter.matching(model.jobs, search: search)
        let counts = model.jobs.reduce(into: [YunXQueueFilter: Int]()) { counts, job in
            counts[YunXQueueFilter(job.state), default: 0] += 1
        }
        let options = YunXQueueFilter.allCases.map { kind in
            (kind, kind.title + " " + String(kind == .all ? model.jobs.count : counts[kind, default: 0]))
        }
        let completed = Set(visible.compactMap { job in YunXQueueFilter(job.state) == .finished ? job.id : nil })
        return VStack(alignment: .leading, spacing: Theme.Space.m) {
            if let error = model.error { NoticeBanner(text: error, dismiss: { model.error = nil }) }
            ViewThatFits(in: .horizontal) {
                ThermoTabs(selection: $filter, options: options, size: .small, label: tr("Download status")).fixedSize()
                Picker(tr("Download status"), selection: $filter) {
                    ForEach(options, id: \.0) { kind, label in Text(label).tag(kind) }
                }.fixedSize()
            }
            HStack(spacing: Theme.Space.s) {
                SearchField(text: $search, prompt: tr("Search names, folders or errors"))
                if !completed.isEmpty {
                    Button(tr("Clear completed (%1$@)", String(completed.count))) { model.clearFinished(ids: completed) }
                        .buttonStyle(.borderless).help(tr("Remove these completed entries from the queue. Downloaded files stay on disk."))
                }
            }
            if visible.isEmpty {
                VStack(spacing: Theme.Space.m) {
                    EmptyState(symbol: model.jobs.isEmpty ? "tray" : "magnifyingglass",
                               title: model.jobs.isEmpty ? tr("No downloads yet") : tr("No matching downloads"))
                    Button(model.jobs.isEmpty ? tr("New download") : tr("Show all downloads")) {
                        if model.jobs.isEmpty { newDownload() } else { search = ""; filter = .all }
                    }.buttonStyle(PillButtonStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let groups = YunXJobGroup.make(visible, globalRoot: model.saveDirectoryLabel)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            if group.isFolder { groupRow(group) }
                            if !group.isFolder || !collapsed.contains(group.id) {
                                ForEach(group.jobs) { job in
                                    YunXJobRow(model: model, job: job, indent: group.isFolder ? 22 : 0)
                                }
                            }
                            Divider()
                        }
                    }
                    .padding(.bottom, Theme.Space.xl)
                }
            }
        }
        .onChange(of: filter) { _ in collapsed.removeAll() }
        .onChange(of: search) { _ in collapsed.removeAll() }
    }

    private func groupRow(_ group: YunXJobGroup) -> some View {
        let shut = collapsed.contains(group.id)
        return Button {
            withAnimation(Theme.quick.unlessReduced(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) { if shut { collapsed.remove(group.id) } else { collapsed.insert(group.id) } }
        } label: {
            HStack(spacing: Theme.Space.s) {
                DisclosureChevron(expanded: !shut)
                Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text(group.title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).help(group.title).layoutPriority(1)
                Text(filter == .all && search.isEmpty ? tr("%1$@ files", String(group.jobs.count))
                     : tr("%1$@ matching files", String(group.jobs.count)))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize()
                Spacer(minLength: Theme.Space.xs)
                if group.total > 0 {
                    ViewThatFits(in: .horizontal) {
                        Text(ByteFormat.string(group.received) + " / " + ByteFormat.string(group.total)).fixedSize()
                        Text(ByteFormat.string(group.total)).fixedSize()
                    }.font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.leading, Theme.Space.s).padding(.trailing, Theme.Space.m).frame(height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain).hoverHighlight()
    }
}

struct YunXJobRow: View {
    let model: YunXDownloadModel
    let job: YunXJob
    let indent: CGFloat
    @State private var hover = false
    @State private var errorExpanded = false
    @State private var removal: YunXJob?

    private var failure: String? { if case let .failed(message) = job.state { return message } else { return nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.m) {
                    name.frame(minWidth: 170, maxWidth: .infinity, alignment: .leading)
                    information.fixedSize()
                    controls.fixedSize()
                }
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    name
                    HStack { information; Spacer(); controls }
                }
            }
            if job.state == .running || job.state == .queued || job.state == .paused { progress }
            if let failure {
                let message = Self.explain(failure, held: job.heldBytes)
                DisclosureGroup(isExpanded: $errorExpanded) {
                    Text(message).font(Theme.secondary).foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, Theme.Space.xs)
                } label: {
                    Text(errorExpanded ? tr("Failure details") : message)
                        .font(Theme.caption).foregroundStyle(Theme.danger).lineLimit(1)
                        .help(message)
                }
            }
        }
        .padding(.leading, Theme.Space.m + indent).padding(.trailing, Theme.Space.m).padding(.vertical, 8)
        .background(hover ? Theme.surface : .clear)
        .onHover { hover = $0 }
        .alert(item: $removal) { target in
            let cancelling = target.state.isActive
            return Alert(title: Text(cancelling ? tr("Cancel this download?") : tr("Remove this download?")),
                         message: Text([target.relativeName.isEmpty ? target.name : target.relativeName,
                                        !cancelling && target.heldBytes > 0 ? tr("Remove and free %1$@", ByteFormat.string(target.heldBytes)) : nil]
                            .compactMap { $0 }.joined(separator: "\n")),
                         primaryButton: .destructive(Text(cancelling ? tr("Cancel download") : tr("Remove"))) {
                             if cancelling { model.cancel(target) } else { model.discard(target) }
                         }, secondaryButton: .cancel(Text(tr("Keep download"))))
        }
    }

    private var name: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: YunXFileIcon.symbol(job.name)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
            Text(job.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                .lineLimit(1).truncationMode(.middle).help(job.relativeName.isEmpty ? job.name : job.relativeName)
        }
    }

    private var information: some View {
        HStack(spacing: Theme.Space.s) {
            Text(statusText).foregroundStyle(statusColor)
            if !sizeText.isEmpty { Text(sizeText).foregroundStyle(Theme.textSecondary) }
        }.font(Theme.caption.monospacedDigit()).lineLimit(1)
    }

    private var controls: some View {
        HStack(spacing: Theme.Space.s) { actions }.controlSize(.small)
    }

    /// A thin bar, so a long list of downloads stays calm.
    private var progress: some View {
        GeometryReader { box in
            let share = job.total.map { $0 > 0 ? min(1, Double(job.received) / Double($0)) : 0 } ?? 0
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.surfaceRaised)
                Capsule().fill(job.state == .paused ? Theme.textTertiary : Theme.accent).frame(width: share > 0 ? max(3, box.size.width * share) : 0)
            }
        }.frame(height: 3).accessibilityHidden(true)
    }

    private var sizeText: String {
        switch job.state {
        case .finished: return job.total.map(ByteFormat.string) ?? ByteFormat.string(job.received)
        default:
            guard job.received > 0 || job.total != nil else { return "" }
            return ByteFormat.string(job.received) + (job.total.map { " / " + ByteFormat.string($0) } ?? "")
        }
    }

    private var statusText: String {
        switch job.state {
        case .queued: return tr("Queued")
        case .running: return job.speed > 0 ? "\(ByteFormat.string(Int64(job.speed)))/s" : tr("Downloading")
        case .paused: return tr("Paused")
        case .notStarted: return tr("Not started")
        case .finished: return tr("Finished")
        case .failed: return tr("Failed")
        case .cancelled: return tr("Cancelled")
        }
    }

    private var statusColor: Color {
        switch job.state {
        case .failed: return Theme.danger
        case .finished: return Theme.good
        default: return Theme.textSecondary
        }
    }

    /// The disk-full error in plain words, with what the unfinished parts still occupy.
    static func explain(_ failure: String, held: Int64) -> String {
        let lower = failure.lowercased()
        guard lower.contains("enough space") || lower.contains("no space left")
                || failure == tr("The disk is full, so it could not be saved.") else { return failure }
        return held > 0 ? tr("The disk is full, so it could not be saved. The downloaded parts still take %1$@; remove them to get the space back.", ByteFormat.string(held))
                        : tr("The disk is full, so it could not be saved.")
    }

    @ViewBuilder private var actions: some View {
        switch job.state {
        case .running where job.canPause:
            Button(tr("Pause")) { model.pause(job) }.buttonStyle(PillButtonStyle())
        case .paused, .notStarted:
            Button(tr("Resume")) { model.resume(job) }.buttonStyle(PillButtonStyle())
        case let .finished(url):
            YunXRowIcon(symbol: "magnifyingglass", label: tr("Show in Finder")) { model.reveal(url) }
        case .failed where job.canRetry:
            Button(tr("Retry")) { model.resume(job) }.buttonStyle(PillButtonStyle())
        default: EmptyView()
        }
        if job.state.isActive {
            YunXRowIcon(symbol: "xmark", label: tr("Cancel download")) { removal = job }
        } else if YunXQueueFilter(job.state) != .finished {
            YunXRowIcon(symbol: "trash", label: job.heldBytes > 0 ? tr("Remove and free %1$@", ByteFormat.string(job.heldBytes)) : tr("Remove")) { removal = job }
        }
    }
}

/// Picks the folder in the account that a share is saved into.
struct YunXSavePickerSheet: View {
    @ObservedObject var model: YunXDownloadModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(tr("Save to drive")).font(Theme.heading)
            if let picker = model.savePicker {
                HStack(spacing: 4) {
                    ForEach(Array(picker.trail.enumerated()), id: \.offset) { index, item in
                        if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Theme.textTertiary) }
                        Button(item.name) { Task { await model.pickerUp(to: index) } }.buttonStyle(.link).lineLimit(1)
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if picker.loading {
                            SkeletonBar(width: 180).padding(.vertical, 4).accessibilityLabel(tr("Loading"))
                        } else if picker.listingFailed {
                            Text(tr("Could not load the folders. You can still save here.")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                            Button(tr("Retry")) { Task { await model.pickerUp(to: picker.trail.count - 1) } }.buttonStyle(PillButtonStyle()).controlSize(.small)
                        } else if picker.folders.isEmpty {
                            Text(tr("No folders here.")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                        }
                        ForEach(picker.folders, id: \.id) { folder in
                            Button(folder.name) { Task { await model.pickerEnter(folder) } }.buttonStyle(.link).lineLimit(1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 220)
            }
            HStack {
                Spacer()
                Button(tr("Cancel")) { model.savePicker = nil; dismiss() }.buttonStyle(PillButtonStyle())
                Button(tr("Save here")) { Task { await model.confirmSave() } }.buttonStyle(PillButtonStyle(prominent: true))
            }
        }.padding(Theme.Space.l).frame(width: 420)
    }
}

/// Which files of a torrent to fetch.
struct YunXTorrentSheet: View {
    @ObservedObject var model: YunXDownloadModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(model.torrentPick?.name ?? "").font(Theme.heading).lineLimit(2)
            if let pick = model.torrentPick {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(pick.files.enumerated()), id: \.offset) { index, file in
                            Toggle(isOn: Binding(get: { model.torrentPick?.selected.contains(index) == true }, set: { on in
                                if on { model.torrentPick?.selected.insert(index) } else { model.torrentPick?.selected.remove(index) }
                            })) {
                                HStack {
                                    Text(file.displayPath).lineLimit(1)
                                    Spacer()
                                    Text(ByteFormat.string(file.size)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                                }
                            }.toggleStyle(.checkbox)
                        }
                    }
                }.frame(height: 280)
            }
            HStack {
                Spacer()
                Button(tr("Cancel")) { model.cancelTorrent() }.buttonStyle(PillButtonStyle())
                Button(tr("Download selected")) { model.confirmTorrent() }
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(model.torrentPick?.selected.isEmpty != false)
            }
        }.padding(Theme.Space.l).frame(width: 520)
    }
}

/// Asks for the backup password, then the place to save it.
struct YunXBackupSheet: View {
    @ObservedObject var model: YunXDownloadModel
    let mode: YunXAccountsSheet.BackupMode
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    private var isExport: Bool { if case .export = mode { return true } else { return false } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(isExport ? tr("Export backup") : tr("Import backup")).font(Theme.heading)
            Text(isExport ? tr("The backup is encrypted with this password of at least 8 characters. It cannot be recovered.") : tr("Leave empty if the backup is not encrypted."))
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            SecureField(tr("Password"), text: $password).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(tr("Cancel")) { dismiss() }.buttonStyle(PillButtonStyle())
                Button(isExport ? tr("Export…") : tr("Import")) { run() }
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(isExport && password.utf16.count < 8)
            }
        }.padding(Theme.Space.l).frame(width: 380)
    }

    private func run() {
        let secret = password
        switch mode {
        case .export:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = AuthBackupManager.defaultFileName()
            guard panel.runModal() == .OK, let url = panel.url else { return }
            Task { await model.exportBackup(password: secret, to: url) }
        case let .restore(url):
            Task { await model.importBackup(url, password: secret) }
        }
        dismiss()
    }
}

/// A password or SMS login, for platforms with no web login. Everything else signs in through Chrome.
struct YunXLoginSheet: View {
    @ObservedObject var model: YunXDownloadModel
    let target: YunXLoginTarget
    enum Mode: Hashable { case password, sms }
    @State private var mode: Mode?
    @State private var code = ""
    @State private var challenge: YunXSmsChallenge?
    @State private var account = ""
    @State private var password = ""
    @State private var message: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(tr("Sign in to %1$@", target.title)).font(Theme.heading)
            if modes.count > 1 {
                Picker("", selection: Binding(get: { current }, set: { mode = $0; challenge = nil; message = nil })) {
                    ForEach(modes, id: \.self) { Text(title($0)).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
            }
            switch current {
            case .password:
                TextField(tr("Account"), text: $account).textFieldStyle(.roundedBorder)
                SecureField(tr("Password"), text: $password).textFieldStyle(.roundedBorder)
            case .sms:
                TextField(tr("Phone number"), text: $account).textFieldStyle(.roundedBorder)
                HStack {
                    TextField(tr("Verification code"), text: $code).textFieldStyle(.roundedBorder)
                    Button(challenge == nil ? tr("Send code") : tr("Send again")) { sendCode() }
                        .buttonStyle(PillButtonStyle()).disabled(saving || account.isEmpty)
                }
            }
            if let message { Text(message).font(Theme.secondary).foregroundStyle(Theme.danger) }
            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(tr("Cancel")) { dismiss() }.buttonStyle(PillButtonStyle())
                Button(tr("Save login")) { save() }.buttonStyle(PillButtonStyle(prominent: true)).disabled(saving || !canSave)
            }
        }
        .padding(Theme.Space.l)
        .frame(width: 380)
    }

    private var modes: [Mode] {
        switch target {
        case .drive(.guangya): return [.password, .sms]
        default: return [.password]
        }
    }

    private var current: Mode { mode ?? modes[0] }

    private func title(_ mode: Mode) -> String {
        switch mode {
        case .password: return tr("Password")
        case .sms: return tr("SMS")
        }
    }

    private func sendCode() {
        guard case let .drive(platform) = target else { return }
        saving = true
        message = nil
        Task {
            defer { saving = false }
            do { challenge = try await model.sendSms(platform, phone: account) } catch { message = YunXErrorText.text(error) }
        }
    }

    private var canSave: Bool {
        switch current {
        case .sms: return challenge != nil && !account.isEmpty && !code.isEmpty
        case .password: return !account.isEmpty && !password.isEmpty
        }
    }

    private func save() {
        saving = true
        message = nil
        Task {
            defer { saving = false }
            do {
                if current == .sms, let challenge {
                    try await model.smsLogin(phone: account, code: code.trimmingCharacters(in: .whitespaces), challenge: challenge)
                } else if case let .drive(platform) = target {
                    try await model.formLogin(platform, account: account, password: password)
                }
                dismiss()
            } catch { message = YunXErrorText.text(error) }
        }
    }
}

