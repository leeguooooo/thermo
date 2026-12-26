import AppKit
import CaptureCore
import SwiftUI
import ThermoL10n
import ThermoUI

struct CapturePinLibraryView: View {
    @ObservedObject var session: CapturePinSession
    @State private var selected: UUID?
    private enum Deletion {
        case group(UUID), contents(UUID), pin(UUID)
        var title: String { switch self { case .group: return "Delete group and its pins"; case .contents: return "Clear pin group"; case .pin: return "Destroy pin" } }
    }
    private enum Editing: Equatable { case new, group(UUID) }
    @State private var deletion: Deletion?
    @State private var editing: Editing?
    @State private var reload = false
    private var groupID: UUID { selected ?? session.library.currentGroupID }
    private var group: CapturePinGroup? { session.library.groups.first { $0.id == groupID } }
    private var pins: [CaptureSavedPin] {
        // Open pins first, then the most recently closed.
        session.library.pins.filter { $0.groupID == groupID }.sorted { ($0.closedAt ?? .distantFuture) > ($1.closedAt ?? .distantFuture) }
    }
    private func run(_ action: () throws -> Void) { do { try action(); session.issue = nil } catch { session.issue = tr(error.localizedDescription) } }

    var body: some View {
        VStack(spacing: 0) {
            if let issue = session.issue {
                HStack {
                    Text(issue).foregroundStyle(.red)
                    Button(tr("Retry loading pins")) { reload = true }
                }.padding(Theme.Space.m)
            }
            HStack(spacing: 0) {
                sidebar.frame(width: 220)
                Divider()
                detail
            }
            Divider()
            footer
        }
        .onAppear { selectGroup(selected) }
        .alert(tr("Reopen saved pin session?"), isPresented: $reload) {
            Button(tr("Cancel"), role: .cancel) {}
            Button(tr("Reopen")) { session.retryLoad() }
        } message: { Text(tr("Unsaved changes in open pins will be discarded.")) }
        .alert(tr(deletion?.title ?? "Delete"), isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            Button(tr("Cancel"), role: .cancel) { deletion = nil }
            Button(tr("Delete"), role: .destructive) {
                if let deletion {
                    run {
                        switch deletion {
                        case .group(let id): try session.removeGroup(id, movingTo: nil); selectGroup(nil)
                        case .contents(let id): try session.clearGroup(id)
                        case .pin(let id): try session.destroyPin(id)
                        }
                    }
                }
                deletion = nil
            }
        } message: { Text(tr("Deleted pins cannot be restored from history.")) }
    }

    // MARK: Groups

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tr("Pin groups")).font(.headline).padding(.horizontal, Theme.Space.m).padding(.top, Theme.Space.m).padding(.bottom, Theme.Space.xs)
            ScrollView {
                VStack(spacing: 2) { ForEach(session.library.groups) { groupRow($0) } }.padding(.horizontal, Theme.Space.s)
            }
            HStack(spacing: Theme.Space.s) {
                Button { editing = .new } label: { Label(tr("New pin group"), systemImage: "plus") }
                    .popover(isPresented: editor(.new)) {
                        CapturePinGroupEditor(name: "", color: nil, isNew: true) { name, color, open in
                            run { selectGroup(try session.createGroup(name: name, color: color, switchTo: open)); editing = nil }
                        }
                    }
                Spacer(minLength: 0)
            }
            .buttonStyle(.borderless).padding(Theme.Space.m)
        }
    }
    private func groupRow(_ item: CapturePinGroup) -> some View {
        let all = session.library.pins.filter { $0.groupID == item.id }, open = all.filter { $0.closedAt == nil }.count
        let active = item.id == session.library.currentGroupID
        return Button { selectGroup(item.id) } label: {
            HStack(spacing: Theme.Space.s) {
                Circle().fill(CapturePinGroupEditor.color(item.color)).frame(width: 9, height: 9)
                Text(item.name).lineLimit(1)
                Spacer(minLength: Theme.Space.xs)
                if active { Image(systemName: "eye").font(.caption).foregroundStyle(.secondary).help(tr("Active pin group")) }
                Text("\(open)/\(all.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).help(tr("Open / total"))
            }
            .padding(.horizontal, Theme.Space.s).padding(.vertical, 6).contentShape(Rectangle())
            .background(item.id == groupID ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(item.id == groupID ? .isSelected : [])
        .contextMenu { groupActions(item.id) }
    }
    @ViewBuilder private func groupActions(_ id: UUID) -> some View {
        Button(tr("Edit group…")) { selectGroup(id); editing = .group(id) }
        Button(tr("Move group up")) { run { try session.reorderGroup(id, offset: -1) } }.disabled(session.library.groups.first?.id == id)
        Button(tr("Move group down")) { run { try session.reorderGroup(id, offset: 1) } }.disabled(session.library.groups.last?.id == id)
        Divider()
        Button(tr("Clear pin group") + "…", role: .destructive) { deletion = .contents(id) }
        if session.library.groups.count > 1 {
            Menu(tr("Delete group")) {
                ForEach(session.library.groups.filter { $0.id != id }) { destination in
                    Button(tr("Move pins to") + " " + destination.name) { run { try session.removeGroup(id, movingTo: destination.id); selectGroup(nil) } }
                }
                Divider()
                Button(tr("Delete group and its pins") + "…", role: .destructive) { deletion = .group(id) }
            }
        }
    }

    // MARK: Pins of one group

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.s) {
                Text(group?.name ?? "").font(.headline).lineLimit(1)
                Spacer(minLength: Theme.Space.s)
                if groupID != session.library.currentGroupID {
                    Button(tr("Switch group")) { run { try session.switchGroup(groupID) } }
                        .help(tr("Shows this group's pins and puts the current ones away."))
                }
                Menu { groupActions(groupID) } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(tr("Group actions")).accessibilityLabel(tr("Group actions"))
                    .popover(isPresented: editor(.group(groupID))) {
                        CapturePinGroupEditor(name: group?.name ?? "", color: group?.color, isNew: false) { name, color, _ in
                            run { try session.updateGroup(groupID, name: name, color: color); editing = nil }
                        }
                    }
            }.padding(Theme.Space.m)
            if pins.isEmpty {
                VStack(spacing: Theme.Space.s) {
                    Image(systemName: "pin.slash").font(.title2).foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(tr("No pins in this group.")).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(pins) { pin in
                            pinRow(pin)
                            Divider().padding(.leading, 72)
                        }
                    }.padding(.horizontal, Theme.Space.m)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func pinRow(_ pin: CaptureSavedPin) -> some View {
        let model = session.windows[pin.id]?.model, open = pin.closedAt == nil
        return HStack(spacing: Theme.Space.m) {
            Group {
                if let image = model?.document.image, pin.contentKind == nil {
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                } else { Image(systemName: Self.symbol(pin.contentKind)).font(.title3).foregroundStyle(.secondary) }
            }
            .frame(width: 60, height: 40).background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            .clipShape(RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.name(pin, title: model?.pinTitle, image: model?.document.image)).lineLimit(1).truncationMode(.middle)
                Text(status(pin, passthrough: model?.mousePassthrough == true)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: Theme.Space.s)
            if open { Button(tr("Show pin")) { run { try session.showPin(pin.id) } } } else { Button(tr("Restore pin")) { restore(pin) } }
            Menu {
                let targets = session.library.groups.filter { $0.id != pin.groupID }
                if !targets.isEmpty {
                    Menu(tr("Move to group")) { ForEach(targets) { target in Button(target.name) { run { try session.movePin(pin.id, to: target.id) } } } }
                }
                Button(tr("Destroy pin") + "…", role: .destructive) { deletion = .pin(pin.id) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(tr("More actions")).accessibilityLabel(tr("More actions"))
        }.padding(.vertical, Theme.Space.s)
    }
    private func restore(_ pin: CaptureSavedPin) {
        run {
            if groupID != session.library.currentGroupID { try session.switchGroup(groupID) }
            try session.restore(pin.id)
        }
    }
    private func status(_ pin: CaptureSavedPin, passthrough: Bool) -> String {
        if let closed = pin.closedAt {
            return tr("Closed pin") + " · " + closed.formatted(.relative(presentation: .named).locale(L10n.locale))
        }
        var parts = [tr(pin.hidden ? "Hidden" : "Open pin")]
        if passthrough { parts.append(tr("Mouse passthrough")) }
        return parts.joined(separator: " · ")
    }
    /// A pin without a title is named after what it holds, never by its identifier.
    static func name(_ pin: CaptureSavedPin, title: String?, image: CGImage?) -> String {
        let title = (title ?? pin.title).trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        switch pin.contentKind {
        case "text": return tr("Text")
        case "files": return tr("Files")
        case "color": return tr("Color")
        case "latex": return tr("Formula")
        default: return image.map { tr("Image") + " \($0.width) × \($0.height)" } ?? tr("Image")
        }
    }
    private static func symbol(_ kind: String?) -> String {
        switch kind {
        case "text": return "text.alignleft"
        case "files": return "doc.on.doc"
        case "color": return "paintpalette"
        case "latex": return "function"
        default: return "photo"
        }
    }

    // MARK: Everything on screen

    private var footer: some View {
        HStack(spacing: Theme.Space.s) {
            Button(tr("Restore last closed pin")) { run { try session.restore() } }
            Button(tr("Show all pins")) { run { try session.setAllHidden(false) } }
            Button(tr("Hide all pins")) { run { try session.setAllHidden(true) } }
            Menu {
                Button(tr("Bring pins on screen")) { session.ensureAllVisible() }
                Button(tr("Restore pin mouse interaction")) { session.restoreMouseInteraction() }
                Button(tr("Save pin session")) { run { try session.flush() } }
                Picker(tr("History per group"), selection: Binding(get: { session.library.historyLimit }, set: { value in run { try session.setHistoryLimit(value) } })) {
                    ForEach(Array(Set([0, 10, 25, 50, 100, session.library.historyLimit])).sorted(), id: \.self) { Text(String($0)).tag($0) }
                }
                Divider()
                Button(tr("Close all pins")) { session.closeAll() }
            } label: { Text(tr("More actions")) }.fixedSize()
            Spacer(minLength: Theme.Space.s)
            CapturePinExportButton(session: session, export: session.batchExport)
        }.padding(Theme.Space.m)
    }

    private func editor(_ value: Editing) -> Binding<Bool> {
        Binding(get: { editing == value }, set: { if !$0, editing == value { editing = nil } })
    }
    private func selectGroup(_ id: UUID?) {
        selected = id; session.batchExport.selectedGroupID = id ?? session.library.currentGroupID
    }
}

/// Watches the export itself: a refused quit has to bring its reason and Cancel back on screen.
private struct CapturePinExportButton: View {
    let session: CapturePinSession
    @ObservedObject var export: CaptureBatchImageExportModel
    @State private var exporting = false
    var body: some View {
        Button(tr("Export images…")) { exporting = true }
            .popover(isPresented: $exporting, arrowEdge: .top) {
                CapturePinBatchExportView(session: session).padding(Theme.Space.l).frame(width: 340)
            }
            .onAppear { if export.running { exporting = true } }
            .onChange(of: export.issue) { if $0 != nil { exporting = true } }
            .onChange(of: export.refusedQuits) { _ in exporting = true }
            .onChange(of: export.running) { if !$0, export.result != nil { exporting = true } }
    }
}

/// Name and colour of a group. A colour set by hand in an earlier version stays until another is picked.
struct CapturePinGroupEditor: View {
    @State var name: String
    @State var color: String?
    let isNew: Bool
    let save: (_ name: String, _ color: String?, _ open: Bool) -> Void
    @State private var open = true
    static let palette = ["#3A86F7", "#34C759", "#FF9F0A", "#FF453A", "#BF5AF2", "#8E8E93"]
    static func color(_ value: String?) -> Color {
        guard let value, let hex = UInt32(value.dropFirst(), radix: 16) else { return .accentColor }
        return Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            TextField(tr("Pin group name"), text: $name).textFieldStyle(.roundedBorder).onSubmit(commit)
            HStack(spacing: Theme.Space.s) {
                ForEach(Self.palette + (color.map { Self.palette.contains($0) ? [] : [$0] } ?? []), id: \.self) { value in
                    Button { color = color == value ? nil : value } label: {
                        Circle().fill(Self.color(value)).frame(width: 18, height: 18)
                            .overlay { if color == value { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) } }
                    }
                    .buttonStyle(.plain).accessibilityLabel(tr("Color") + " " + value).accessibilityAddTraits(color == value ? .isSelected : [])
                }
            }
            if isNew { Toggle(tr("Switch to new group"), isOn: $open) }
            HStack {
                Spacer()
                Button(tr(isNew ? "Create group" : "Save"), action: commit).keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty)
            }
        }.padding(Theme.Space.l).frame(width: 250)
    }
    private func commit() { if !trimmed.isEmpty { save(trimmed, color, open) } }
}
