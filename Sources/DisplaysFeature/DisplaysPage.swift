import AppKit
import SwiftUI
import ThermoL10n
import ThermoUI

/// One panel per display, the two device lists, then app volumes. A control that cannot work is
/// replaced by the reason, never shown greyed out at a made-up level.
struct DisplaysPage: View {
    @ObservedObject var model: DisplaysModel

    var body: some View {
        WindowPage(title: tr("Displays & sound"), subtitle: tr("Monitor brightness, sound devices and the volume of each app")) {
            if let error = model.actionError { NoticeBanner(text: error, dismiss: { model.actionError = nil }) }
            displaySection
            deviceSection(tr("Sound output"), model.sound?.outputs, selected: model.sound?.output, input: false, empty: tr("No sound output devices"))
            deviceSection(tr("Sound input"), model.sound?.inputs, selected: model.sound?.input, input: true, empty: tr("No sound input devices"))
            appSection
        }
        .samplingWhileVisible { owner, active in model.setVisible(active, owner: owner) }
    }

    // MARK: Displays

    var displaySection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Displays")) {
                HStack(spacing: Theme.Space.s) {
                    if model.readingDisplays { ProgressView().controlSize(.small).help(tr("Reading displays…")) }
                    InfoButton(text: tr("Thermo talks to monitors over DDC/CI, the control channel in the video cable. What a monitor offers depends on its maker, and some hubs, adapters and TVs block the channel. Changes are sent at most ten times a second."))
                    settingsLink("com.apple.Displays-Settings.extension")
                }
            }
            if let displays = model.displays {
                if displays.isEmpty { InspectorPanel { EmptyState(symbol: "display", title: tr("No displays found")) } }
                ForEach(displays) { displayPanel($0) }
            } else { SkeletonList(rows: 2) }
        }
    }

    func displayPanel(_ state: DisplayState) -> some View {
        InspectorPanel {
            HStack(spacing: Theme.Space.m) {
                Image(systemName: state.display.builtIn ? "laptopcomputer" : "display").font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary).frame(width: 24).accessibilityHidden(true)
                Text(DisplaysModel.name(state)).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer()
                if let reading = state.reading, reading.problem == nil {
                    StatusTag(text: reading.method == .ddc ? "DDC/CI" : tr("Controlled by macOS"))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, Theme.Space.m)
            InspectorDivider(inset: 50)
            if let reading = state.reading {
                if let problem = reading.problem {
                    Text(Self.explanation(problem)).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 50).padding(.trailing, 14).padding(.vertical, Theme.Space.m)
                }
                ForEach(DisplayControl.allCases.filter { reading.levels[$0] != nil }, id: \.self) { control in
                    level(control, reading.levels[control] ?? 0, state)
                }
            } else {
                Text(tr("Asking the monitor what it supports…")).font(Theme.secondary).foregroundStyle(Theme.textTertiary)
                    .padding(.leading, 50).padding(.vertical, Theme.Space.m)
            }
        }
    }

    func level(_ control: DisplayControl, _ value: Double, _ state: DisplayState) -> some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: control.symbol).font(.system(size: 13)).foregroundStyle(Theme.textSecondary).frame(width: 24).accessibilityHidden(true)
            Text(control.title).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 96, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { model.setLevel(control, $0, display: state.id) }), in: 0...1)
                .controlSize(.small).accessibilityLabel(control.title + ", " + DisplaysModel.name(state))
            percent(value)
        }
        .padding(.horizontal, 14).padding(.vertical, Theme.Space.s + 1)
    }

    static func explanation(_ problem: DisplayReading.Problem) -> String {
        switch problem {
        case .noChannel: return tr("macOS has no control channel to this display. That is usual for AirPlay, Sidecar, virtual and USB-adapter displays. Use the display's own buttons.")
        case .silent: return tr("This monitor does not answer over DDC/CI. Turn on DDC/CI in the monitor's own menu, or connect it without a hub or adapter.")
        case .noControls: return tr("This monitor answers, but offers no brightness, contrast or volume control.")
        case .builtInUnavailable: return tr("macOS does not allow Thermo to change the brightness of this display.")
        }
    }

    // MARK: Sound devices

    func deviceSection(_ title: String, _ devices: [SoundDevice]?, selected: UInt32?, input: Bool, empty: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: title) { settingsLink("com.apple.Sound-Settings.extension") }
            if let devices {
                if devices.isEmpty { InspectorPanel { EmptyState(symbol: input ? "mic.slash" : "speaker.slash", title: empty) } }
                else { RowList(items: devices, inset: 50) { deviceRow($0, on: $0.id == selected, input: input) } }
            } else { SkeletonList(rows: 2) }
        }
    }

    func deviceRow(_ device: SoundDevice, on: Bool, input: Bool) -> some View {
        Button { if !on { model.select(device, input: input) } } label: {
            HStack(spacing: Theme.Space.m) {
                Image(systemName: device.symbol(input: input)).font(.system(size: 14)).foregroundStyle(on ? Theme.accent : Theme.textTertiary)
                    .frame(width: 24).accessibilityHidden(true)
                Text(device.name).font(Theme.body).foregroundStyle(on ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
                Spacer()
                if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.accent).accessibilityHidden(true) }
            }
            .padding(.horizontal, 14).padding(.vertical, Theme.Space.s + 1)
            .contentShape(Rectangle()).hoverHighlight()
        }
        .buttonStyle(.plain).accessibilityValue(on ? tr("Selected") : "")
    }

    // MARK: App volumes

    var appSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("App volumes")) {
                HStack(spacing: Theme.Space.s) {
                    if !model.volumes.isEmpty {
                        Button(tr("Reset all")) { model.resetApps() }.buttonStyle(PillButtonStyle()).controlSize(.small)
                    }
                    InfoButton(text: tr("Thermo replays a changed app's sound at the volume you set. Apps at 100% are not touched. Every app returns to normal when you reset it, quit Thermo or switch this feature off."))
                }
            }
            if !model.services.appVolumesSupported {
                InspectorPanel {
                    EmptyState(symbol: "speaker.badge.exclamationmark", title: tr("App volumes need macOS 14.4 or later"),
                               detail: tr("Earlier versions of macOS give apps no safe way to change another app's volume. This Mac runs macOS %1$@.", Self.systemVersion))
                }
            } else if model.sound == nil {
                SkeletonList(rows: 3)
            } else {
                if !model.canAdjustApps { accessPanel }
                if model.apps.isEmpty {
                    InspectorPanel { EmptyState(symbol: "speaker.zzz", title: tr("No app is using sound"), detail: tr("Apps appear here once they start playing.")) }
                } else {
                    RowList(items: model.apps, inset: 50) { appRow($0) }
                    if model.canAdjustApps {
                        Text(tr("Changes last until you reset them, the app quits or Thermo quits.")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
    }

    static var systemVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)"
    }

    /// Said before macOS asks, and only here: opening the page never triggers the system question.
    var accessPanel: some View {
        InspectorPanel {
            HStack(alignment: .top, spacing: Theme.Space.m) {
                Image(systemName: "waveform.badge.exclamationmark").font(.system(size: 14)).foregroundStyle(Theme.textSecondary).frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(model.access == .denied ? tr("System audio access is off") : tr("App volumes need access to system audio"))
                        .font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                    Text(model.access == .denied
                         ? tr("Allow Thermo under Screen & System Audio Recording in System Settings, then come back here.")
                         : tr("To play one app quieter, Thermo has to receive its sound and play it again. macOS calls this recording system audio and will ask you. The sound stays in memory on this Mac; nothing is saved or sent."))
                        .font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.s)
                if model.askingAccess { ProgressView().controlSize(.small) }
                else if model.access == .denied {
                    Button(tr("Open System Settings")) { open("com.apple.preference.security?Privacy_ScreenCapture") }.buttonStyle(PillButtonStyle()).controlSize(.small)
                } else {
                    Button(tr("Continue")) { model.requestAccess() }.buttonStyle(PillButtonStyle(prominent: true)).controlSize(.small)
                }
            }
            .padding(14)
        }
    }

    func appRow(_ app: AudioApp) -> some View {
        let volume = model.volume(app.id)
        return HStack(spacing: Theme.Space.m) {
            Group {
                if let path = app.path { Image(nsImage: AppIcons.icon(path)).resizable().interpolation(.high) }
                else { Image(systemName: "app.dashed").font(.system(size: 16)).foregroundStyle(Theme.textTertiary) }
            }
            .frame(width: 24, height: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).font(Theme.body).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle).help(app.name)
                if model.quiet.contains(app.id), !volume.muted {
                    Text(tr("No sound yet")).font(Theme.caption).foregroundStyle(Theme.caution)
                        .help(tr("Only silence has come from this app since its volume was changed. If you should be hearing it, press Reset."))
                        .accessibilityHint(tr("Only silence has come from this app since its volume was changed. If you should be hearing it, press Reset."))
                } else {
                    Text(app.playing ? tr("Playing now") : tr("Not playing")).font(Theme.caption).foregroundStyle(app.playing ? Theme.good : Theme.textTertiary)
                }
            }
            .frame(width: 170, alignment: .leading)
            if model.canAdjustApps {
                Button { model.toggleMute(app.id) } label: {
                    Image(systemName: volume.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.system(size: 13))
                        .foregroundStyle(volume.muted ? Theme.caution : Theme.textSecondary).frame(width: 24).glyphTarget()
                }
                .buttonStyle(.plain).help(volume.muted ? tr("Unmute") : tr("Mute"))
                .accessibilityLabel((volume.muted ? tr("Unmute") : tr("Mute")) + ", " + app.name)
                Slider(value: Binding(get: { volume.level }, set: { model.setVolume($0, app: app.id) }), in: 0...1)
                    .controlSize(.small).accessibilityLabel(tr("Volume") + ", " + app.name)
                if volume.muted {
                    Text(tr("Muted")).font(Theme.secondary).foregroundStyle(Theme.caution).frame(width: 44, alignment: .trailing).lineLimit(1)
                } else { percent(volume.level) }
                Button { model.reset(app.id) } label: { Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .semibold)).glyphTarget() }
                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).help(tr("Reset")).accessibilityLabel(tr("Reset") + ", " + app.name)
                    .opacity(volume.isNormal ? 0 : 1).disabled(volume.isNormal).accessibilityHidden(volume.isNormal)
            } else { Spacer() }
        }
        .padding(.horizontal, 14).padding(.vertical, Theme.Space.s)
    }

    // MARK: Pieces

    func percent(_ value: Double) -> some View {
        Text(String(format: "%.0f%%", value * 100)).font(Theme.figure(.row, weight: .medium)).foregroundStyle(Theme.textSecondary).frame(width: 44, alignment: .trailing)
    }

    func open(_ pane: String) { if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) } }

    func settingsLink(_ pane: String) -> some View {
        Button { open(pane) } label: {
            HStack(spacing: 3) {
                Text(tr("Settings")).font(Theme.caption)
                Image(systemName: "arrow.up.forward").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain).help(tr("Open in System Settings"))
    }
}

extension DisplayControl {
    var symbol: String {
        switch self {
        case .brightness: return "sun.max"
        case .contrast: return "circle.lefthalf.filled"
        case .volume: return "speaker.wave.2"
        }
    }
    var title: String {
        switch self {
        case .brightness: return tr("Brightness")
        case .contrast: return tr("Contrast")
        case .volume: return tr("Volume")
        }
    }
}

/// Dragging a slider redraws its row many times a second; the icon is read from disk once.
@MainActor private enum AppIcons {
    private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 64; return c }()
    static func icon(_ path: String) -> NSImage {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}
