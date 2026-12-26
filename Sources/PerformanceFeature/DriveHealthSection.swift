import SwiftUI
import ThermoKit
import ThermoL10n
import ThermoUI

/// How much of a solid-state drive's rated life is gone, and whether it reports trouble.
struct DriveHealthSection: View {
    let drives: [DriveHealth]

    static func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [tr("Drive health"), "SSD", "SMART", "NVMe", tr("Rated life used"), tr("Written in total")]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }
    static func advice(_ drive: DriveHealth) -> String? {
        switch drive.condition {
        case .good: return nil
        case .failing: return tr("The drive reports a fault. Back up now, then have it checked.")
        case .worn where drive.mediaErrors > 0: return tr("The drive could not read or write some data. Keep a current backup.")
        case .worn: return tr("The drive is near the end of its rated life. It may keep working; keep a current backup.")
        }
    }
    static func rows(_ drive: DriveHealth) -> [(String, String)] {
        let rows = [
            (tr("Rated life used"), "\(drive.lifeUsed)%"),
            (tr("Written in total"), size(drive.bytesWritten)),
            (tr("Read in total"), size(drive.bytesRead)),
            (tr("Time powered on"), tr("%1$@ hours", drive.powerOnHours.formatted())),
            (tr("Unexpected power losses"), drive.unsafeShutdowns.formatted()),
        ]
        return drive.mediaErrors > 0 ? rows + [(tr("Data errors"), drive.mediaErrors.formatted())] : rows
    }
    private static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Drive health"))
            ForEach(drives) { drive in
                InspectorPanel {
                    VStack(alignment: .leading, spacing: Theme.Space.m) {
                        HStack(spacing: Theme.Space.s) {
                            Image(systemName: drive.builtIn ? "internaldrive" : "externaldrive").foregroundStyle(Theme.accent).accessibilityHidden(true)
                            Text(drive.name).font(Theme.rowTitle).lineLimit(1)
                            Spacer(minLength: Theme.Space.s)
                            switch drive.condition {
                            case .good: Label(tr("Normal"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                            case .worn: Label(tr("Keep a backup"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.caution)
                            case .failing: Label(tr("Back up now"), systemImage: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                            }
                        }.font(Theme.caption)
                        if let advice = Self.advice(drive) { Text(advice).font(Theme.body).foregroundStyle(Theme.textSecondary) }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: Theme.Space.l, alignment: .leading)],
                                  alignment: .leading, spacing: Theme.Space.m) {
                            ForEach(Self.rows(drive), id: \.0) { row in
                                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                    Text(row.0).font(Theme.label).foregroundStyle(Theme.textSecondary)
                                    Text(row.1).font(Theme.figure(.large)).foregroundStyle(Theme.textPrimary).lineLimit(1).minimumScaleFactor(0.7)
                                }
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }.padding(Theme.Space.l)
                }
            }
        }
    }
}
