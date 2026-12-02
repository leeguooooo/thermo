import MenuBarCore
import SwiftUI
import ThermoL10n
import ThermoUI

struct MenuBarMoveReview: View {
    let plan: MenuBarMovePlan
    let cancel: () -> Void
    let commit: (Set<String>, MenuBarSection) -> Void
    @State private var included: Set<String>
    @State private var target: MenuBarSection

    init(plan: MenuBarMovePlan, cancel: @escaping () -> Void, commit: @escaping (Set<String>, MenuBarSection) -> Void) {
        self.plan = plan; self.cancel = cancel; self.commit = commit
        _included = State(initialValue: Set(plan.entries.map(\.id)))
        _target = State(initialValue: plan.entries.allSatisfy { $0.source == .hidden } ? .visible : .hidden)
    }

    var body: some View {
        let count = plan.entries.filter { included.contains($0.id) && $0.source != target }.count
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(tr("Move menu bar apps")).font(Theme.heading).accessibilityAddTraits(.isHeader)
            Picker(tr("Destination group"), selection: $target) {
                ForEach(MenuBarSection.allCases, id: \.self) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(plan.entries) { item in
                        HStack(spacing: Theme.Space.m) {
                            Toggle(isOn: Binding(get: { included.contains(item.id) }, set: { on in
                                if on { included.insert(item.id) } else { included.remove(item.id) }
                            })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.app.name).font(Theme.rowTitle)
                                    Text(item.id).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                                }
                            }.toggleStyle(.checkbox)
                            Spacer()
                            Text(item.source.label).font(Theme.secondary)
                            if item.source != target {
                                Image(systemName: "arrow.right").accessibilityHidden(true)
                                Text(target.label).font(Theme.secondary).foregroundStyle(Theme.accent)
                            }
                        }.padding(Theme.Space.s)
                        Divider()
                    }
                }
            }
            .frame(height: min(260, max(68, CGFloat(plan.entries.count) * 48))).glass()
            HStack {
                Spacer()
                Button(tr("Cancel"), action: cancel).keyboardShortcut(.cancelAction).buttonStyle(PillButtonStyle())
                Button(tr("Move %1$@ apps", String(count))) { commit(included, target) }
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(count == 0)
            }
        }.padding(Theme.Space.xl).frame(width: 480)
    }
}
