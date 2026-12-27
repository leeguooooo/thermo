import Foundation

/// Built-in command declarations are shared by the App, CLI help/validation and MCP tools.
public enum BuiltinModuleManifests {
    private typealias P = ModuleManifest.Command.Parameter
    private static func flag(_ name: String, _ summary: String) -> P { .init(name:name,kind:.boolean,summary:summary) }
    private static let json = flag("json", "Return JSON instead of human-readable text.")
    private static let dryRun = flag("dry-run", "Review what would change without applying changes.")
    private static let yes = flag("yes", "Confirm the reviewed operation. Required for changes without an interactive terminal.")
    private static let budget = P(name:"budget",kind:.string,summary:"Positive time budget in seconds, for example 30 or 0.5.")
    private static let roots = P(name:"root",kind:.path,summary:"Project roots to scan.",repeats:true)
    private static let selectors = P(name:"targets",kind:.string,required:true,summary:"safe, a category or exact item IDs from a reviewed scan.",repeats:true)
    private static let mode = [flag("trash","Move supported items to Trash."), flag("permanent","Permanently remove eligible selected items after confirmation.")]
    private static let scanOptions = [roots,P(name:"older-than",kind:.string,summary:"Retention such as 30, 2w, 6m or 1y."),budget,flag("exact","Measure exact sizes.")]

    public static let disk = ModuleManifest(
        id:"dev.thermo.disk",name:"Disk Cleanup",summary:"Finds caches, leftovers and old files that can go, and removes what you pick.",
        symbol:"sparkles",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"scan",kind:.page,title:"Smart Scan",symbol:"sparkles",scene:"disk",navigationKey:"5"),
                 .init(id:"overview",kind:.page,title:"Where the space is",symbol:"chart.pie",scene:"disk:overview",parent:"scan"),
                 .init(id:"ai-sessions",kind:.page,title:"AI sessions",symbol:"bubble.left.and.text.bubble.right.fill",scene:"disk:ai-sessions",parent:"scan"),
                 .init(id:"agent-worktrees",kind:.page,title:"Agent worktrees",symbol:"arrow.triangle.branch",scene:"disk:agent-worktrees",parent:"scan"),
                 .init(id:"ai-models",kind:.page,title:"AI models",symbol:"cpu.fill",scene:"disk:ai-models",parent:"scan"),
                 .init(id:"ai-caches",kind:.page,title:"AI tool caches",symbol:"sparkles",scene:"disk:ai-caches",parent:"scan"),
                 .init(id:"dev-caches",kind:.page,title:"Developer caches",symbol:"hammer.fill",scene:"disk:dev-caches",parent:"scan"),
                 .init(id:"xcode",kind:.page,title:"Xcode",symbol:"swift",scene:"disk:xcode",parent:"scan"),
                 .init(id:"projects",kind:.page,title:"Project build artifacts",symbol:"folder.fill",scene:"disk:projects",parent:"scan"),
                 .init(id:"browsers",kind:.page,title:"Browser caches",symbol:"globe",scene:"disk:browsers",parent:"scan"),
                 .init(id:"system",kind:.page,title:"System & apps",symbol:"gearshape.fill",scene:"disk:system",parent:"scan"),
                 .init(id:"protection",kind:.settingsItem,title:"Disk Cleanup protected locations",symbol:"shield.checkered",scene:"disk-protection")],
        commands:[
            .init(id:"scan",title:"Scan disk cleanup",summary:"Find cleanable categories and item IDs without removing anything.",parameters:
                [P(name:"categories",kind:.string,summary:"Category names or ai.",repeats:true)] + scanOptions +
                [flag("all","Include all categories."),flag("csv","Return CSV."),flag("stream","Return newline-delimited scan events."),json],cli:["clean"]),
            .init(id:"overview",title:"Measure disk space",summary:"Measure where disk space is used within a time budget.",parameters:[budget,flag("stream","Return newline-delimited events."),json],cli:["clean","overview"]),
            .init(id:"run",title:"Clean selected items",summary:"Clean exact selected items with existing protection, confirmation and history rules.",mutates:true,parameters:
                [selectors] + scanOptions + [flag("rescan","Make a new scan instead of using the reviewed cache.")] + mode + [dryRun,yes,json],cli:["clean","run"]),
            .init(id:"plan",title:"Save cleanup plan",summary:"Save a one-shot, time-limited plan for review. Does not clean files.",mutates:true,parameters:
                [selectors,roots,budget,flag("rescan","Create a new scan.")] + mode + [json],cli:["clean","plan"]),
            .init(id:"apply",title:"Apply cleanup plan",summary:"Apply a reviewed plan once. Its file scope and removal mode cannot be changed.",mutates:true,parameters:
                [P(name:"plan",kind:.string,required:true,summary:"Reviewed cleanup plan UUID."),dryRun,yes,json],cli:["clean","apply"]),
            .init(id:"log",title:"Read cleanup history",summary:"Read recorded cleanup operations.",parameters:[flag("all","Include every record."),json],cli:["clean","log"]),
            .init(id:"whitelist",title:"Manage protected paths",summary:"List protected paths, or explicitly add/remove paths from cleanup protection.",mutates:true,parameters:
                [P(name:"action",kind:.string,summary:"list, add or remove; defaults to list."),P(name:"paths",kind:.path,summary:"Paths to protect or unprotect.",repeats:true),dryRun,json],cli:["clean","whitelist"]),
            .init(id:"restore",title:"Restore cleanup batch",summary:"Restore one reviewed Trash batch with ownership and identity checks.",mutates:true,parameters:
                [P(name:"batch",kind:.string,required:true,summary:"Trash batch ID."),dryRun,yes,json],cli:["clean","restore"]),
            .init(id:"empty-trash",title:"Empty cleanup batch",summary:"Permanently remove only one reviewed Trash batch after confirmation.",mutates:true,parameters:
                [P(name:"batch",kind:.string,required:true,summary:"Trash batch ID."),dryRun,yes,json],cli:["clean","empty-trash"]),
            .init(id:"repair-worktrees",title:"Repair worktree registrations",summary:"Review or repair Git worktree registrations for one repository.",mutates:true,parameters:
                [P(name:"root",kind:.path,required:true,summary:"Repository path."),dryRun,yes,json],cli:["clean","repair-worktrees"])
        ])
    public static let capture = ModuleManifest(
        id: "dev.thermo.capture", name: "Screenshots and pins",
        summary: "Screenshots, pins, scrolling capture, recording and capture scripts.",
        symbol: "viewfinder", version: "1.0.0", launch: .prewarm, enabledByDefault: true,
        entries: [
            .init(id: "tools", kind: .menuBarItem, title: "Screenshots and pins", symbol: "viewfinder", scene: "capture-menu"),
            .init(id: "saving", kind: .settingsItem, title: "Capture saving and after-actions", symbol: "square.and.arrow.down", scene: "capture-saving"),
            .init(id: "shortcuts", kind: .settingsItem, title: "Capture shortcuts and actions", symbol: "keyboard", scene: "capture-shortcuts")])

    public static let menuBar = ModuleManifest(
        id: "dev.thermo.menu-bar", name: "Manage menu bar",
        summary: "Groups menu bar icons and restores them when switched off.",
        symbol: "menubar.rectangle", version: "1.0.0", launch: .always, enabledByDefault: true,
        entries: [.init(id: "management", kind: .settingsItem, title: "Manage menu bar", symbol: "menubar.rectangle", scene: "menu-bar-management"),
                  .init(id: "tools", kind: .menuBarItem, title: "Manage menu bar…", symbol: "menubar.rectangle", scene: "menu-bar-management")])

    public static let performance = ModuleManifest(
        id: "dev.thermo.performance", name: "Performance",
        summary: "Overview, memory, CPU, GPU, sensors, fan controls and slowdown history.",
        symbol: "gauge.with.dots.needle.67percent", version: "1.0.0", launch: .always, enabledByDefault: true,
        entries: [
            .init(id: "overview", kind: .page, title: "Overview", symbol: "gauge.with.dots.needle.67percent", scene: "overview", navigationKey: "1"),
            .init(id: "sensors", kind: .page, title: "Sensors", symbol: "thermometer.medium", scene: "sensors", navigationKey: "2"),
            .init(id: "fans", kind: .page, title: "Fans", symbol: "fan", scene: "fans", navigationKey: "3"),
            .init(id: "cpu", kind: .page, title: "CPU usage", symbol: "cpu", scene: "cpu", navigationKey: "9"),
            .init(id: "gpu", kind: .page, title: "GPU usage", symbol: "square.stack.3d.up", scene: "gpu", navigationKey: "0"),
            .init(id: "memory", kind: .page, title: "Memory usage", symbol: "memorychip", scene: "memory", navigationKey: "8")])

    public static let search = ModuleManifest(
        id: "dev.thermo.search", name: "Search apps and files",
        summary: "Local app and file search, aliases, shortcuts and isolated file previews.",
        symbol: "magnifyingglass", version: "1.0.0", launch: .prewarm, enabledByDefault: true,
        entries: [.init(id: "settings", kind: .settingsItem, title: "Search apps and files", symbol: "magnifyingglass", scene: "search-settings"),
                  .init(id: "search", kind: .menuBarItem, title: "Search apps and files", symbol: "magnifyingglass", scene: "search-panel")])

    public static let apps = ModuleManifest(
        id:"dev.thermo.apps",name:"Software",summary:"Installed apps, leftovers, startup items and reviewed software updates.",
        symbol:"square.grid.2x2",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"installed",kind:.page,title:"Software",symbol:"square.grid.2x2",scene:"apps",navigationKey:"7"),
                 .init(id:"leftovers",kind:.page,title:"Leftovers",scene:"apps:leftovers",parent:"installed"),
                 .init(id:"startup",kind:.page,title:"Startup items",scene:"apps:startup",parent:"installed"),
                 .init(id:"updates",kind:.page,title:"Updates",scene:"apps:updates",parent:"installed"),
                 .init(id:"store",kind:.page,title:"Store",scene:"apps:store",parent:"installed")])
    public static let space = ModuleManifest(
        id:"dev.thermo.space",name:"Space Lens",summary:"Folder sizes, large files and duplicate comparisons with reviewed removal.",
        symbol:"square.grid.3x3.topleft.filled",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"browse",kind:.page,title:"Space Lens",symbol:"square.grid.3x3.topleft.filled",scene:"space"),
                 .init(id:"large",kind:.page,title:"Large files",scene:"space:large",parent:"browse"),
                 .init(id:"duplicates",kind:.page,title:"Duplicates",scene:"space:duplicates",parent:"browse")])
    public static let browser=ModuleManifest(
        id:"dev.thermo.tabs",name:"Tab organizer",summary:"Browser tab checks, reviewed closing, saved batches and native grouping.",
        symbol:"rectangle.stack",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"Tab organizer",symbol:"rectangle.stack",scene:"pages",navigationKey:"4"),
                 .init(id:"archive",kind:.menuBarItem,title:"Save and close background tabs",symbol:"archivebox",scene:"archive-tabs")])
    public static let connections=ModuleManifest(
        id:"dev.thermo.connections",name:"Connections",summary:"Wi-Fi status, nearby Bluetooth computers and reviewed device and sound controls.",
        symbol:"wifi",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"Connections",symbol:"wifi",scene:"connections")])
    public static let displays=ModuleManifest(
        id:"dev.thermo.displays",name:"Displays & sound",summary:"Monitor brightness, contrast and volume, sound devices, and the volume of each app.",
        symbol:"display",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"Displays & sound",symbol:"display",scene:"displays")])
    public static let network=ModuleManifest(
        id:"dev.thermo.network",name:"Network activity",summary:"Traffic of each program while the page is open, and the ports your programs hold open.",
        symbol:"arrow.up.arrow.down",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"Network activity",symbol:"arrow.up.arrow.down",scene:"network"),
                 .init(id:"ports",kind:.page,title:"Open ports",symbol:"powerplug",scene:"network:ports",parent:"home")])
    public static let history=ModuleManifest(
        id:"dev.thermo.history",name:"History",summary:"Review recorded operations and restore verified Trash batches; the kernel keeps the recovery journal.",
        symbol:"clock.arrow.circlepath",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"History",symbol:"clock.arrow.circlepath",scene:"history")])
    public static let agents=ModuleManifest(
        id:"dev.thermo.agents",name:"AI Agent Diagnostics",summary:"Agent configuration checks, reviewed repairs, MCP inspection and local tool-use analysis.",
        symbol:"stethoscope",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"Smart Check",symbol:"stethoscope",scene:"agents",navigationKey:"6"),
                 .init(id:"hooks",kind:.page,title:"Hooks",symbol:"arrow.triangle.branch",scene:"agents:hooks",parent:"home"),
                 .init(id:"mcp",kind:.page,title:"MCP servers",symbol:"server.rack",scene:"agents:mcp",parent:"home"),
                 .init(id:"plugins",kind:.page,title:"Plugins",symbol:"puzzlepiece.extension",scene:"agents:plugins",parent:"home"),
                 .init(id:"skills",kind:.page,title:"Skills",symbol:"book.closed",scene:"agents:skills",parent:"home"),
                 .init(id:"statusline",kind:.page,title:"Status line",symbol:"menubar.rectangle",scene:"agents:statusline",parent:"home"),
                 .init(id:"launchd",kind:.page,title:"Launch agents",symbol:"gearshape.2",scene:"agents:launchd",parent:"home"),
                 .init(id:"processes",kind:.page,title:"Agent processes",symbol:"cpu",scene:"agents:processes",parent:"home"),
                 .init(id:"worktrees",kind:.page,title:"Worktrees",symbol:"arrow.triangle.pull",scene:"agents:worktrees",parent:"home")])
    public static let checkup=ModuleManifest(
        id:"dev.thermo.checkup",name:"AI Check-up",summary:"Review a local health snapshot before sending it to the selected AI.",
        symbol:"waveform.path.ecg",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"AI Check-up",symbol:"waveform.path.ecg",scene:"checkup")])
    public static let plugins=ModuleManifest(
        id:"dev.thermo.plugins",name:"Plugin marketplace",summary:"Browse, install and update Claude Code plugins with reviewed commands.",
        symbol:"puzzlepiece.extension",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"Plugin marketplace",symbol:"puzzlepiece.extension",scene:"plugins")])
    public static let claude=ModuleManifest(
        id:"dev.thermo.claude",name:"Claude tools",summary:"Local account profiles, reviewed data reset and privacy controls.",
        symbol:"person.2",version:"1.0.0",launch:.onDemand,enabledByDefault:true,
        entries:[.init(id:"accounts",kind:.page,title:"Claude tools",symbol:"person.2",scene:"claude:accounts"),
                 .init(id:"reset",kind:.page,title:"Reset",symbol:"arrow.counterclockwise.circle",scene:"claude:reset",parent:"accounts"),
                 .init(id:"privacy",kind:.page,title:"Privacy & network",symbol:"hand.raised",scene:"claude:privacy",parent:"accounts")])
    public static let download=ModuleManifest(
        id:"dev.thermo.download",name:"YunX Download",summary:"Cloud and media downloads, account sign-in and reviewed media tool installation.",
        symbol:"arrow.down.circle",version:"1.0.0",launch:.prewarm,enabledByDefault:true,
        entries:[.init(id:"home",kind:.page,title:"YunX Download",symbol:"arrow.down.circle",scene:"yunx")])
    public static let meetings=ModuleManifest(
        id:"dev.thermo.meetings",name:"Meeting reminders",summary:"Show the next meeting and join it from the menu bar.",
        symbol:"calendar",version:"1.0.0",launch:.prewarm,enabledByDefault:false,
        entries:[.init(id:"home",kind:.page,title:"Meeting reminders",symbol:"calendar",scene:"meetings"),
                 .init(id:"join",kind:.menuBarItem,title:"Upcoming meeting",symbol:"video",scene:"meetings-menu")])
    public static let mouse=ModuleManifest(
        id:"dev.thermo.mouse",name:"Mouse and trackpad",summary:"Adjust scrolling, pointer speed and side buttons.",
        symbol:"computermouse",version:"1.0.0",launch:.prewarm,enabledByDefault:false,
        entries:[.init(id:"home",kind:.page,title:"Mouse and trackpad",symbol:"computermouse",scene:"mouse")])
    public static let inputSource=ModuleManifest(
        id:"dev.thermo.input-source",name:"Input sources by app",summary:"Choose a keyboard or input method for each app.",
        symbol:"keyboard",version:"1.0.0",launch:.prewarm,enabledByDefault:false,
        entries:[.init(id:"home",kind:.page,title:"Input sources by app",symbol:"keyboard",scene:"input-source")])
    public static let windowLayouts=ModuleManifest(
        id:"dev.thermo.window-layouts",name:"Window layouts",summary:"Moves and resizes the front window to halves, quarters, thirds or another display.",
        symbol:"rectangle.split.2x1",version:"1.0.0",launch:.prewarm,enabledByDefault:false,
        entries:[.init(id:"home",kind:.page,title:"Window layouts",symbol:"rectangle.split.2x1",scene:"windows"),
                 .init(id:"tools",kind:.menuBarItem,title:"Window layouts",symbol:"rectangle.split.2x1",scene:"window-layouts-menu")])
    // The menu bar tools. Each is its own switch; their one entry is the row that opens the tool's panel.
    private static func tool(_ id:String,_ name:String,_ summary:String,_ symbol:String,_ scene:String)->ModuleManifest {
        ModuleManifest(id:id,name:name,summary:summary,symbol:symbol,version:"1.0.0",launch:.always,enabledByDefault:true,
                       entries:[.init(id:"options",kind:.settingsItem,title:name,symbol:symbol,scene:scene)])
    }
    public static let cleanScreen=tool("dev.thermo.clean-screen","Clean Screen","Blocks the keyboard and covers the screen while you wipe it; a hold of Esc ends it.","sparkles.tv","tool-clean-screen")
    public static let keepAwake=tool("dev.thermo.keep-awake","Keep awake","Keeps the display or running tasks awake for a set time or until you stop it.","cup.and.saucer","tool-keep-awake")
    public static let focus=tool("dev.thermo.focus","Focus timer","Focus and break rounds with a countdown in the menu bar and a full-screen break.","timer","tool-focus")
    public static let lowLatency=tool("dev.thermo.low-latency","Network low latency","Pauses AWDL for a set time to steady Wi-Fi latency, then restores it.","network","tool-low-latency")
    public static let batteryCare=tool("dev.thermo.battery-care","Battery charging protection","Holds charging at 80% while Thermo runs; normal charging returns when it stops.","battery.75","tool-battery-care")
    public static let tools=[cleanScreen, keepAwake, focus, lowLatency, batteryCare]
    // Local web apps bundled with Thermo (from HeyPuter/everything). Each runs offline in its own web view.
    private static func webApp(_ id:String,_ name:String,_ summary:String,_ symbol:String,_ scene:String)->ModuleManifest {
        ModuleManifest(id:id,name:name,summary:summary,symbol:symbol,version:"1.0.0",launch:.onDemand,enabledByDefault:true,
                       entries:[.init(id:"home",kind:.page,title:name,symbol:symbol,scene:scene)])
    }
    public static let pdf=webApp("dev.thermo.pdf","PDF","View, annotate, merge, split and recognize text in PDFs on this Mac.","doc.richtext","webapp:pdf")
    public static let photoStudio=webApp("dev.thermo.photo-studio","Photo Studio","Layered image editing on this Mac; nothing is uploaded.","paintbrush","webapp:photo-studio")
    public static let timeTracking=webApp("dev.thermo.time-tracking","Time Tracking","Timesheets by client, project and task, stored on this Mac.","clock.badge.checkmark","webapp:time-tracking")
    public static let webApps=[pdf, photoStudio, timeTracking]
    public static let all = [disk, search, capture, menuBar, performance, apps, space, browser, connections, displays, network, history, agents, checkup, plugins, claude, download, windowLayouts, inputSource, meetings, mouse] + tools + webApps
}

public enum ModulePreferences {
    public static let appDomain = "dev.thermo.app"
    public static func key(_ id: String) -> String { "module.enabled." + id }
    public static func isEnabled(_ manifest: ModuleManifest, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey:key(manifest.id)) == nil ? FeatureLaunchPolicy.defaultEnabled(manifest, in: defaults) : defaults.bool(forKey:key(manifest.id))
    }
}
