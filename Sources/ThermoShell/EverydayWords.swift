import ModuleKit

/// What people call the things a page shows when that is not in its title, in English and Chinese:
/// a Chinese system is often searched with English terms and the other way round.
enum EverydayWords {
    private typealias Module = BuiltinModuleManifests
    private static let byPage: [String: [String]] = [
        Module.performance.id + ":overview": ["temperature", "health", "status", "温度", "状态", "发热"],
        Module.performance.id + ":sensors": ["temperature", "heat", "battery", "power", "watt", "SSD health", "TBW", "USB-C", "charger", "温度", "发热", "电池", "功率", "功耗", "瓦", "硬盘健康", "硬盘寿命", "充电器", "接口"],
        Module.performance.id + ":fans": ["fan speed", "RPM", "noise", "转速", "噪音", "散热"],
        Module.performance.id + ":cpu": ["processor", "slow", "lag", "GHz", "frequency", "cores", "Activity Monitor", "process", "处理器", "卡顿", "变慢", "频率", "核心", "活动监视器", "进程"],
        Module.performance.id + ":gpu": ["graphics", "video card", "显卡", "图形"],
        Module.performance.id + ":memory": ["RAM", "swap", "pressure", "运行内存", "交换", "内存不足", "内存压力"],
        Module.disk.id + ":scan": ["clean", "junk", "storage", "free up space", "disk full", "清理", "垃圾", "存储空间", "磁盘满", "释放空间"],
        Module.disk.id + ":overview": ["System Data", "storage", "swap files", "系统数据", "存储空间", "交换文件"],
        Module.space.id + ":browse": ["folder size", "big files", "文件夹大小", "大文件"],
        Module.space.id + ":duplicates": ["duplicate files", "same photos", "重复文件"],
        Module.apps.id + ":installed": ["uninstall", "remove app", "卸载", "应用", "程序"],
        Module.apps.id + ":startup": ["login items", "launch at login", "background items", "登录项", "开机启动", "自启动", "后台程序"],
        Module.apps.id + ":updates": ["upgrade", "new version", "升级", "新版本"],
        Module.browser.id + ":home": ["browser", "Chrome", "Safari", "tabs", "浏览器", "标签页", "网页"],
        Module.connections.id + ":home": ["Wi-Fi", "WiFi", "Bluetooth", "AirPods", "signal", "无线", "蓝牙", "耳机", "信号"],
        Module.displays.id + ":home": ["brightness", "contrast", "volume", "speaker", "microphone", "mute", "monitor", "亮度", "对比度", "音量", "扬声器", "麦克风", "静音", "外接屏"],
        Module.network.id + ":home": ["bandwidth", "traffic", "upload", "download speed", "网速", "流量", "上传", "下载速度"],
        Module.network.id + ":ports": ["localhost", "listening", "port in use", "占用端口", "端口占用", "监听"],
        Module.history.id + ":home": ["undo", "restore", "deleted", "log", "撤销", "恢复", "已删除", "日志"],
        Module.mouse.id + ":home": ["mouse", "trackpad", "scroll", "pointer", "鼠标", "触控板", "滚动", "侧键", "加速"],
        Module.inputSource.id + ":home": ["input method", "keyboard", "输入法", "键盘", "拼音"],
        Module.meetings.id + ":home": ["calendar", "join meeting", "Zoom", "会议", "日历", "入会"],
        Module.windowLayouts.id + ":home": ["split screen", "tile", "snap", "half screen", "分屏", "半屏", "平铺", "窗口管理"]
    ]
    private static let byModule: [String: [String]] = [
        Module.capture.id: ["screen recording", "OCR", "annotate", "scrolling", "color picker", "录屏", "屏幕录制", "长截图", "滚动截图", "标注", "识别文字", "取色", "马赛克"],
        Module.menuBar.id: ["hide icons", "notch", "icon spacing", "隐藏图标", "刘海", "图标间距"],
        Module.search.id: ["launcher", "calculator", "启动器", "计算器", "找文件"],
        Module.cleanScreen.id: ["wipe", "clean keyboard", "擦屏幕", "擦键盘"],
        Module.keepAwake.id: ["caffeine", "prevent sleep", "不休眠", "防休眠", "不睡眠", "常亮"],
        Module.focus.id: ["pomodoro", "break", "番茄钟", "休息"],
        Module.lowLatency.id: ["AirDrop", "ping", "gaming", "延迟", "游戏"],
        Module.batteryCare.id: ["charge limit", "80%", "充电上限", "电池健康"]
    ]
    static func page(_ id: String) -> [String] { byPage[id] ?? [] }
    /// Everything a feature is known for, for the row that stands for all of it.
    static func module(_ id: String) -> [String] {
        (byModule[id] ?? []) + byPage.filter { $0.key.hasPrefix(id + ":") }.sorted { $0.key < $1.key }.flatMap(\.value)
    }
    static var pageIDs: [String] { Array(byPage.keys) }
}
