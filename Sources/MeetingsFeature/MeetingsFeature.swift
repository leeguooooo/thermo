import AppKit
import EventKit
import ModuleKit
import NativeFeatureAPI
import SwiftUI
import ThermoL10n
import UserNotifications

package enum MeetingsFeature {
    package static func registration() -> NativeFeatureDefinition {
        .init(manifest: BuiltinModuleManifests.meetings, runsInBackground: true,
              permissionDescriptions: ["Calendar access to find meeting links on this Mac."],
              ui: .init(sidebarLocations: [.workspace], hasMenuContent: true),
              resolveLegacyPage: { $0 == "meetings" ? .init(BuiltinModuleManifests.meetings.id, "home") : nil },
              makeSession: { MeetingSession($0) })
    }
}

struct Meeting {
    let title: String
    let start: Date
    let url: URL

    static func link(in fields: [String]) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for field in fields {
            for match in detector.matches(in: field, range: NSRange(field.startIndex..., in: field)) {
                guard let url = match.url, url.scheme == "https", let host = url.host?.lowercased(),
                      url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { continue }
                let path = url.path
                switch host {
                case "meet.google.com" where path.count > 1,
                     "meeting.tencent.com" where path.hasPrefix("/dm/") || path.hasPrefix("/join/"),
                     "teams.microsoft.com" where path.hasPrefix("/l/meetup-join/") || path.hasPrefix("/meet/"),
                     "teams.live.com" where path.hasPrefix("/meet/"),
                     "vc.feishu.cn" where path.hasPrefix("/j/"),
                     "vc.larksuite.com" where path.hasPrefix("/j/"):
                    return url
                default:
                    if (host == "zoom.us" || host.hasSuffix(".zoom.us") || host == "zoom.com" || host.hasSuffix(".zoom.com")),
                       path.hasPrefix("/j/") || path.hasPrefix("/my/") || path.hasPrefix("/s/") { return url }
                }
            }
        }
        return nil
    }

    func remaining(at now: Date) -> Int { max(0, Int(ceil(start.timeIntervalSince(now) / 60))) }
}

@MainActor private final class MeetingSession: NSObject, ObservableObject, NativeFeatureSession {
    private let availability: FeatureAvailability
    private let store = EKEventStore()
    private var timer: Timer?
    private let defaults = UserDefaults.standard
    private let calendarKey = "dev.thermo.meetings.excluded"
    private let reminderKey = "dev.thermo.meetings.minutes"
    private var notified: String?
    @Published var calendars: [EKCalendar] = []
    @Published var excluded: Set<String> = []
    @Published var minutes = 0
    @Published var allowed = false
    @Published var next: Meeting?
    @Published var denied = false

    init(_ availability: FeatureAvailability) {
        self.availability = availability
        super.init()
        excluded = Set(defaults.stringArray(forKey: calendarKey) ?? [])
        minutes = defaults.integer(forKey: reminderKey)
    }
    func start() {
        guard availability.acceptsWork, timer == nil else { return }
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .EKEventStoreChanged, object: store)
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 3
        self.timer = timer
    }
    func authorize() async {
        guard availability.acceptsWork else { return }
        if #available(macOS 14, *) { _ = try? await store.requestFullAccessToEvents() }
        else { _ = try? await store.requestAccess(to: .event) }
        refresh()
        denied = !allowed
    }
    func setReminder(_ value: Int) async {
        guard availability.acceptsWork else { return }
        if value > 0 {
            let ok = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            guard ok == true else { denied = true; return }
        }
        guard availability.acceptsWork else { return }
        denied = false
        minutes = value
        defaults.set(value, forKey: reminderKey)
        refresh()
    }
    func include(_ id: String, _ value: Bool) {
        if value { excluded.remove(id) } else { excluded.insert(id) }
        defaults.set(Array(excluded), forKey: calendarKey)
        refresh()
    }
    @objc func refresh() {
        guard availability.acceptsWork else { return }
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14, *) { allowed = status == .fullAccess } else { allowed = status == .authorized }
        guard allowed else { calendars = []; next = nil; return }
        calendars = store.calendars(for: .event)
        let selected = calendars.filter { !excluded.contains($0.calendarIdentifier) }
        guard !selected.isEmpty else { next = nil; return }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(86400), calendars: selected)
        let events = store.events(matching: predicate).filter {
            !$0.isAllDay && $0.status != .canceled && $0.startDate >= now.addingTimeInterval(-300) &&
            !($0.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
        }.sorted { $0.startDate < $1.startDate }
        var recent: Meeting?
        next = nil
        for event in events {
            guard let url = Meeting.link(in: [event.url?.absoluteString, event.location, event.notes].compactMap({$0})) else { continue }
            let meeting = Meeting(title: event.title ?? tr("Meeting"), start: event.startDate, url: url)
            if meeting.start < now {
                recent = meeting
                continue
            }
            next = meeting
            let id = (event.eventIdentifier ?? "") + String(event.startDate.timeIntervalSince1970)
            let remaining = meeting.remaining(at: now)
            if minutes > 0, remaining > 0, remaining <= minutes, notified != id {
                notified = id
                let content = UNMutableNotificationContent()
                content.title = tr("Upcoming meeting")
                content.body = tr("Join from the Thermo menu.")
                content.sound = .default
                UNUserNotificationCenter.current().add(.init(identifier: "dev.thermo.meetings", content: content, trigger: nil))
            }
            break
        }
        if next == nil { next = recent }
    }
    func shutdown() {
        timer?.invalidate()
        timer = nil
        NotificationCenter.default.removeObserver(self)
        next = nil
        calendars = []
    }
    func prepareStop() throws -> NativeFeatureDrain { shutdown(); return .init {} }
    func retireVisibility() {}
    func quitBlocker() -> NativeFeatureBlocker? { nil }
    func didWake() { refresh() }
    var status: NativeFeatureStatus { .init(modelLoaded: true, snapshotReady: true) }
    func ui(_ surface: NativeUISurface, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, case let .sidebar(location, _, rows) = surface, location == .workspace else { return nil }
        return AnyView(rows(.init(route: .init(BuiltinModuleManifests.meetings.id, "home"), tint: .purple)))
    }
    func page(_ route: NativeFeatureRoute, navigation: NativeNavigation) -> AnyView? {
        guard availability.acceptsWork, route.entry == "home" else { return nil }
        return AnyView(MeetingPage(model: self))
    }
    func menuContent(_ ref: NativeUIEntryRef) -> NativeMenuContent? {
        guard availability.acceptsWork, ref == .init(BuiltinModuleManifests.meetings.id, "join") else { return nil }
        return .init(items: { [weak self] _ in self?.nodes() ?? [] },
                     view: { [weak self] _, renderer in renderer(self?.nodes() ?? []) })
    }
    func nodes() -> [NativeMenuNode] {
        guard let next else { return [] }
        return [.action(.init(title: label(next), symbol: "video") { [weak self] in self?.join(next) })]
    }
    func label(_ meeting: Meeting) -> String {
        tr("Join %1$@ · %2$@ min", meeting.title, String(meeting.remaining(at: Date())))
    }
    func join(_ meeting: Meeting) {
        guard availability.acceptsWork, allowed, next?.url == meeting.url else { return }
        NSWorkspace.shared.open(meeting.url)
    }
}

private struct MeetingPage: View {
    @ObservedObject var model: MeetingSession
    var body: some View {
        Form {
            if model.allowed {
                if let meeting = model.next {
                    Button(model.label(meeting)) { model.join(meeting) }
                } else { Text(tr("No meeting link in the next 24 hours.")) }
                Picker(tr("Remind before the meeting"), selection: Binding(get: { model.minutes }, set: { minutes in
                    Task { await model.setReminder(minutes) }
                })) {
                    Text(tr("Off")).tag(0)
                    ForEach([1, 3, 5, 10, 15, 30], id: \.self) { Text(tr("%1$@ min", String($0))).tag($0) }
                }
                ForEach(model.calendars, id: \.calendarIdentifier) { calendar in
                    let id = calendar.calendarIdentifier
                    Toggle(calendar.title, isOn: Binding(get: { !model.excluded.contains(id) },
                                                         set: { model.include(id, $0) }))
                }
            } else {
                Text(tr("Calendar events are read only on this Mac."))
                Button(tr("Allow calendar access")) { Task { await model.authorize() } }
            }
            if model.denied { Text(tr("Check Calendar and Notifications permissions in System Settings.")) }
        }.formStyle(.grouped)
    }
}
