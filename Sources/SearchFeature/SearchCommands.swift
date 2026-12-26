import AppKit
import NativeFeatureAPI
import SearchCore
import ThermoL10n

/// Things to do rather than files to open: a System Settings page, locking the screen, ejecting disks.
/// Only actions that can be undone or repeated; nothing here deletes files, quits apps or shuts down.
/// What a shortcut from the Shortcuts app does is up to the person who made it.
struct SearchCommand: Identifiable, Equatable {
    enum Action: Equatable { case settings(String), lockScreen, displaySleep, sleep, screenSaver, toggleAppearance, ejectDisks, window(OpenWindow), shortcut(AppleShortcut), bookmark(BrowserBookmark), page(String) }
    let id: String
    /// English, also the key of the translation.
    let title: String
    let symbol: String
    let action: Action
    /// Other words people type, in either language.
    let words: [String]
    var name: String {
        switch action {
        case .window, .shortcut, .bookmark, .page: return title
        default: return tr(title)
        }
    }
    var kindName: String {
        switch action {
        case .settings: return tr("System Settings")
        case .window(let window): return window.app + " · " + tr("Window")
        case .shortcut: return tr("Shortcut")
        case .bookmark(let bookmark): return bookmark.browser + " · " + tr("Bookmark")
        case .page: return "Thermo"
        default: return tr("Command")
        }
    }

    private static func pane(_ title: String, _ symbol: String, _ pane: String, _ words: String) -> SearchCommand {
        .init(id: "settings." + pane, title: title, symbol: symbol, action: .settings(pane), words: split(words))
    }
    private static func command(_ title: String, _ symbol: String, _ action: Action, _ words: String) -> SearchCommand {
        .init(id: "command." + title, title: title, symbol: symbol, action: action, words: split(words))
    }
    private static func split(_ words: String) -> [String] { words.split(separator: ",").map(String.init) }

    static let all: [SearchCommand] = [
        command("Lock Screen", "lock", .lockScreen, "lock,锁屏,锁定屏幕"),
        command("Turn Off Display", "display", .displaySleep, "display sleep,关闭屏幕,熄屏,关屏"),
        command("Sleep", "moon.zzz", .sleep, "sleep now,睡眠,休眠"),
        command("Start Screen Saver", "sparkles.tv", .screenSaver, "screensaver,screen saver,屏保,屏幕保护"),
        command("Switch Light or Dark Appearance", "circle.lefthalf.filled", .toggleAppearance, "dark mode,light mode,深色模式,浅色模式,暗黑模式,夜间模式"),
        command("Eject External Disks", "eject", .ejectDisks, "eject,unmount,推出磁盘,弹出磁盘,推出"),
        pane("Wi-Fi", "wifi", "com.apple.wifi-settings-extension", "wifi,wlan,无线网络,无线"),
        pane("Bluetooth", "dot.radiowaves.left.and.right", "com.apple.BluetoothSettings", "蓝牙"),
        pane("Network", "network", "com.apple.Network-Settings.extension", "网络,dns,proxy,代理,防火墙,firewall"),
        pane("VPN", "lock.shield", "com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension", "vpn"),
        pane("Displays", "display", "com.apple.Displays-Settings.extension", "显示器,分辨率,resolution,night shift,夜览"),
        pane("Sound", "speaker.wave.2", "com.apple.Sound-Settings.extension", "声音,音量,volume,麦克风,microphone"),
        pane("Battery", "battery.75percent", "com.apple.Battery-Settings.extension", "电池,low power mode,低电量模式"),
        pane("Keyboard", "keyboard", "com.apple.Keyboard-Settings.extension", "键盘,输入法,input source,快捷键,shortcuts"),
        pane("Trackpad", "rectangle.and.hand.point.up.left", "com.apple.Trackpad-Settings.extension", "触控板"),
        pane("Mouse", "computermouse", "com.apple.Mouse-Settings.extension", "鼠标"),
        pane("Notifications", "bell.badge", "com.apple.Notifications-Settings.extension", "通知"),
        pane("Focus", "moon", "com.apple.Focus-Settings.extension", "专注模式,勿扰,do not disturb"),
        pane("Appearance", "paintpalette", "com.apple.Appearance-Settings.extension", "外观,accent color,强调色"),
        pane("Wallpaper", "photo", "com.apple.Wallpaper-Settings.extension", "墙纸,壁纸"),
        pane("Desktop & Dock", "dock.rectangle", "com.apple.Desktop-Settings.extension", "dock,程序坞,桌面与程序坞,台前调度,stage manager,触发角,hot corners"),
        pane("Control Center", "switch.2", "com.apple.ControlCenter-Settings.extension", "控制中心,menu bar,菜单栏"),
        pane("Lock Screen Settings", "lock.display", "com.apple.Lock-Screen-Settings.extension", "锁定屏幕设置,屏幕多久关闭"),
        pane("Privacy & Security", "hand.raised", "com.apple.settings.PrivacySecurity.extension", "privacy,security,permissions,隐私,隐私与安全性,权限,安全性"),
        pane("Touch ID & Password", "touchid", "com.apple.Touch-ID-Settings.extension", "touch id,触控 id,触控 id 与密码,指纹,登录密码"),
        pane("Login Items", "list.bullet.rectangle", "com.apple.LoginItems-Settings.extension", "startup items,登录项,开机启动,启动项"),
        pane("Storage", "internaldrive", "com.apple.settings.Storage", "储存空间,存储,存储空间"),
        pane("Software Update", "arrow.down.circle", "com.apple.Software-Update-Settings.extension", "软件更新,系统更新,系统升级"),
        pane("Date & Time", "clock", "com.apple.Date-Time-Settings.extension", "日期与时间,时区,time zone"),
        pane("Language & Region", "globe", "com.apple.Localization-Settings.extension", "语言与地区,语言,language"),
        pane("Sharing", "person.2.wave.2", "com.apple.Sharing-Settings.extension", "共享,screen sharing,屏幕共享,远程登录,remote login,ssh"),
        pane("Time Machine", "clock.arrow.circlepath", "com.apple.Time-Machine-Settings.extension", "时间机器,backup,备份"),
        pane("Printers & Scanners", "printer", "com.apple.Print-Scan-Settings.extension", "printer,scanner,打印机,打印机与扫描仪,扫描仪"),
        pane("Users & Groups", "person.2", "com.apple.Users-Groups-Settings.extension", "用户与群组,用户,用户与群组"),
        pane("Accessibility", "accessibility", "com.apple.Accessibility-Settings.extension", "辅助功能"),
        pane("About This Mac", "info.circle", "com.apple.SystemProfiler.AboutExtension", "关于本机,serial number,序列号,系统版本"),
    ]

    enum Fit { case prefix, exact }

    /// Whole names, their beginnings, and pinyin or its initials. No loose matching: a command that turns
    /// up for an unrelated word is worse than one that takes a letter more.
    func fit(_ query: String) -> Fit? {
        let q = SearchText.normalized(query)
        let ascii = q.utf8.allSatisfy { $0 < 128 }
        guard q.count >= (ascii ? 3 : 2) else { return nil }
        let bare = q.replacingOccurrences(of: " ", with: "")
        var best: Fit?
        for name in [title] + words {
            let key = SearchText.normalized(name)
            var forms = [key]
            if ascii, key.contains(where: { !$0.isASCII }) {
                forms.append(SearchText.latin(name).replacingOccurrences(of: " ", with: ""))
                let initials = SearchText.initials(name)
                if initials.count >= 3, initials == q { best = .prefix }
            }
            if forms.contains(where: { $0 == q || $0 == bare }) { return .exact }
            if forms.contains(where: { $0.hasPrefix(q) || $0.hasPrefix(bare) }) { best = .prefix }
        }
        return best
    }

    static func matches(_ query: String, limit: Int = 3) -> (commands: [SearchCommand], exact: Bool) {
        var exact: [SearchCommand] = [], begun: [SearchCommand] = []
        for command in all {
            switch command.fit(query) {
            case .exact?: exact.append(command)
            case .prefix?: begun.append(command)
            case nil: break
            }
        }
        return (Array((exact + begun).prefix(limit)), !exact.isEmpty)
    }

    static func pages(_ query: String, in pages: [FeaturePageItem], limit: Int = 3) -> [SearchCommand] {
        var exact: [SearchCommand] = [], begun: [SearchCommand] = []
        for page in pages {
            let command = SearchCommand(id: "page:" + page.id, title: page.title, symbol: page.symbol, action: .page(page.id), words: page.words)
            switch command.fit(query) {
            case .exact?: exact.append(command)
            case .prefix?: begun.append(command)
            case nil: break
            }
        }
        return Array((exact + begun).prefix(limit))
    }

    // MARK: Doing it

    enum Failure: LocalizedError {
        case unavailable, windowGone, shortcut(String), disks([String])
        var errorDescription: String? {
            switch self {
            case .unavailable: return tr("macOS did not accept this command.")
            case .windowGone: return tr("This window is no longer open.")
            case .shortcut(let name): return tr("“%1$@” did not finish. Open it in the Shortcuts app to see why.", name)
            case .disks(let names): return tr("Still in use, not ejected: %1$@", names.joined(separator: ", "))
            }
        }
    }

    /// Runs off the main actor: ejecting waits for the disk.
    static func perform(_ action: Action) throws {
        switch action {
        case .window(let window): try window.bringForward()
        case .shortcut(let shortcut): try shortcut.run()
        case .bookmark(let bookmark): try bookmark.open()
        case .page: throw Failure.unavailable // Thermo's own pages are opened by the model.
        case .settings(let pane):
            guard let url = URL(string: "x-apple.systempreferences:" + pane), NSWorkspace.shared.open(url) else { throw Failure.unavailable }
        case .screenSaver:
            guard NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")) else { throw Failure.unavailable }
        case .displaySleep: try pmset("displaysleepnow")
        case .sleep: try pmset("sleepnow")
        case .lockScreen:
            typealias Lock = @convention(c) () -> Int32
            guard let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY),
                  let symbol = dlsym(library, "SACLockScreenImmediate"), unsafeBitCast(symbol, to: Lock.self)() == 0 else { throw Failure.unavailable }
        case .toggleAppearance:
            typealias Read = @convention(c) () -> Bool
            typealias Write = @convention(c) (Bool) -> Void
            guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
                  let get = dlsym(library, "SLSGetAppearanceThemeLegacy"), let set = dlsym(library, "SLSSetAppearanceThemeLegacy") else { throw Failure.unavailable }
            unsafeBitCast(set, to: Write.self)(!unsafeBitCast(get, to: Read.self)())
        case .ejectDisks:
            let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsLocalKey, .volumeIsBrowsableKey, .volumeLocalizedNameKey]
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
            var busy: [String] = []
            for volume in volumes {
                guard let values = try? volume.resourceValues(forKeys: Set(keys)), values.volumeIsLocal == true, values.volumeIsBrowsable == true,
                      values.volumeIsInternal != true, volume.path != "/", FileManager.default.fileExists(atPath: volume.path) else { continue }
                do { try NSWorkspace.shared.unmountAndEjectDevice(at: volume) }
                catch { busy.append(values.volumeLocalizedName ?? volume.lastPathComponent) }
            }
            if !busy.isEmpty { throw Failure.disks(busy) }
        }
    }
    private static func pmset(_ argument: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); process.arguments = [argument]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.unavailable }
    }
}
