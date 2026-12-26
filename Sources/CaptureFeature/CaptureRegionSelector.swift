import AppKit
import ScreenCaptureKit
import CaptureCore
import SwiftUI
import ThermoL10n

/// Selection is restricted to one display. Rectangles are display-local, top-left points.
@MainActor final class CaptureRegionSelector {
    struct Region { let displayID: CGDirectDisplayID; let rect: CGRect; let scale: CGFloat; var selectedDisplaySize:CGSize? = nil }
    private var panels: [NSPanel] = []
    private var displayObserver:NSObjectProtocol?
    private var completion: ((Region?) -> Void)?
    private final class Panel: NSPanel { override var canBecomeKey: Bool { true } }
    func select(completion: @escaping (Region?) -> Void) {
        guard panels.isEmpty else { return }
        self.completion = completion
        for screen in NSScreen.screens {
            let panel = Panel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.backgroundColor = .clear; panel.isOpaque = false; panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; panel.isReleasedWhenClosed = false
            let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            panel.title=tr("Select capture display")+" · "+screen.localizedName
            view.configure(displayName:screen.localizedName)
            view.done = { [weak self] rect in
                guard let rect, let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { self?.finish(nil); return }
                self?.finish(Region(displayID: displayID, rect: CGRect(x: rect.minX, y: screen.frame.height-rect.maxY, width: rect.width, height: rect.height), scale: screen.backingScaleFactor,selectedDisplaySize:screen.frame.size))
            }
            view.nextDisplay={ [weak self,weak panel] in
                guard let self,let panel,let index=self.panels.firstIndex(of:panel),!self.panels.isEmpty else{return}
                let next=self.panels[(index+1)%self.panels.count];next.makeKeyAndOrderFront(nil);next.makeFirstResponder(next.contentView)
            }
            panel.contentView = view; panels.append(panel)
            panel.orderFrontRegardless()
        }
        displayObserver=NotificationCenter.default.addObserver(forName:NSApplication.didChangeScreenParametersNotification,object:nil,queue:.main) { [weak self] _ in MainActor.assumeIsolated {self?.finish(nil)} }
        guard !panels.isEmpty else {finish(nil);return}
        let initial=panels.first(where:{$0.frame.contains(NSEvent.mouseLocation)}) ?? panels[0]
        initial.makeKeyAndOrderFront(nil);initial.makeFirstResponder(initial.contentView)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func finish(_ region: Region?) {
        if let displayObserver {NotificationCenter.default.removeObserver(displayObserver)};displayObserver=nil
        for panel in panels { panel.orderOut(nil); panel.close() }; panels.removeAll()
        let callback = completion; completion = nil; callback?(region)
    }
    func cancel() { finish(nil) }
    private final class SelectionView: NSView {
        var done: ((CGRect?) -> Void)?
        var nextDisplay:(()->Void)?
        var start: CGPoint?, current: CGPoint?
        func configure(displayName:String) {
            setAccessibilityLabel(tr("Select capture display")+" · "+displayName)
            let full=NSButton(title:tr("Select entire display")+" · "+displayName,target:self,action:#selector(selectDisplay));full.keyEquivalent="\r"
            let next=NSButton(title:tr("Next display"),target:self,action:#selector(nextScreen))
            let cancel=NSButton(title:tr("Cancel"),target:self,action:#selector(cancelSelection));cancel.keyEquivalent="\u{1b}"
            var x:CGFloat=30
            for button in [full,next,cancel] {button.bezelStyle = .rounded;button.sizeToFit();button.frame.origin=CGPoint(x:x,y:bounds.height-100);addSubview(button);x=button.frame.maxX+12}
        }
        @objc private func selectDisplay() {done?(bounds)}
        @objc private func nextScreen() {nextDisplay?()}
        @objc private func cancelSelection() {done?(nil)}
        override var acceptsFirstResponder: Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 {done?(nil)}
            else if event.keyCode == 36 || event.keyCode == 76 {done?(bounds)}
            else if event.keyCode == 48 {nextDisplay?()}
            else {super.keyDown(with:event)}
        }
        override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil); current = start; needsDisplay = true }
        override func mouseDragged(with event: NSEvent) { current = convert(event.locationInWindow, from: nil); needsDisplay = true }
        override func mouseUp(with event: NSEvent) {
            current = convert(event.locationInWindow, from: nil)
            guard let rect, rect.width >= 32, rect.height >= 32 else { return }
            done?(rect)
        }
        var rect: CGRect? {
            guard let a = start, let b = current else { return nil }
            return CGRect(x: min(a.x,b.x),y: min(a.y,b.y),width: abs(a.x-b.x),height: abs(a.y-b.y)).intersection(bounds)
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.25).setFill(); bounds.fill()
            if let rect { NSColor.white.setStroke(); let path = NSBezierPath(rect: rect); path.lineWidth = 2; path.stroke() }
            (tr("Drag a region. Esc cancels.") as NSString).draw(at: CGPoint(x: 30,y: bounds.height-60), withAttributes: [.font: NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.white])
        }
    }
}

@available(macOS 14, *)
@MainActor final class ScrollCaptureModel: ObservableObject {
    @Published var image: CGImage?
    @Published var running = false
    @Published var issue: String?
    @Published var frames = 0
    @Published var horizontal = false
    @Published var detectFixedEdges=true
    /// Thermo scrolls the selected content itself (needs Accessibility to post scroll events).
    @Published var autoScroll=false
    @Published var leadingInset=0
    @Published var trailingInset=0
    @Published private(set) var fixedLeading=0
    @Published private(set) var fixedTrailing=0
    /// True when automatic scrolling starts, false when any run ends.
    var onAutoScroll:((Bool)->Void)?
    /// True just before a scroll event is posted, false once it has been delivered.
    var onScrollEvent:((Bool)->Void)?
    private var captureTask: Task<Void, Never>?
    private var stitcher:CaptureScrollStitcher?
    private let region: CaptureRegionSelector.Region
    private let captureLoop:(@MainActor () async throws->Void)?
    init(region:CaptureRegionSelector.Region,captureLoop:(@MainActor () async throws->Void)? = nil){self.region=region;self.captureLoop=captureLoop}
    func start() {
        guard captureTask == nil else { return }
        running = true; issue = nil
        let direction: CaptureStitcher.Direction = horizontal ? .horizontal : .vertical
        let initial=stitcher ?? CaptureScrollStitcher(direction:direction,detectFixedEdges:detectFixedEdges,leadingInset:leadingInset,trailingInset:trailingInset)
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let captureLoop {try await captureLoop()} else {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == self.region.displayID }) else { throw CaptureFailure.captureFailed }
                try self.region.validateCurrentDisplay()
                try self.region.validate(displaySize:display.frame.size,scale:self.region.scale)
                let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
                let config = SCStreamConfiguration(); config.sourceRect = self.region.rect
                config.width = Int(self.region.rect.width*self.region.scale); config.height = Int(self.region.rect.height*self.region.scale)
                config.showsCursor = false
                var session=initial
                var pacing=CaptureAutoScroll()
                let automatic=self.autoScroll
                if automatic {
                    guard AXIsProcessTrusted() else {
                        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                        throw ScrollCaptureFailure.accessibility
                    }
                    self.onAutoScroll?(true)
                }
                // Scroll events go to the window under the pointer: put it in the middle of the region once.
                let area=self.region.rect.offsetBy(dx:CGDisplayBounds(self.region.displayID).minX,dy:CGDisplayBounds(self.region.displayID).minY)
                var placed=false
                while !Task.isCancelled {
                    try self.region.validateCurrentDisplay()
                    let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    guard !Task.isCancelled else { break }
                    let step=try await self.append(frame,to:session)
                    session=step.session
                    if automatic {
                        switch pacing.record(duplicate:step.duplicate,failed:step.failed) {
                        case .finished: break
                        case .gaveUp: self.issue=tr("Stopped scrolling: the new content could not be matched. Scroll back a little and try again, or scroll by hand.")
                        case .scroll:
                            // Wait rather than stop: the pointer may be on its way to the Stop button.
                            while CaptureAutoScroll.pointerLeft(CGEvent(source:nil)?.location,region:area,placed:placed) {
                                self.issue=tr("Scrolling is paused because the pointer left the selected area. Move it back to continue, or choose Stop.")
                                try await Task.sleep(nanoseconds: 150_000_000)
                            }
                            self.issue=step.failed ? self.issue : nil
                            let length=self.horizontal ? self.region.rect.width : self.region.rect.height
                            self.onScrollEvent?(true)
                            if !placed {CGWarpMouseCursorPosition(CGPoint(x:area.midX,y:area.midY));placed=true}
                            Self.postScroll(points:CaptureAutoScroll.step(viewport:length),horizontal:self.horizontal)
                            try await Task.sleep(nanoseconds: 120_000_000)
                            self.onScrollEvent?(false)
                            // Give the page time to repaint (and smooth scrolling to settle) before the next frame.
                            try await Task.sleep(nanoseconds: 330_000_000)
                            continue
                        }
                        break
                    }
                    try await Task.sleep(nanoseconds: 700_000_000)
                }
                }
            } catch is CancellationError { }
            catch { self.issue = tr(error.localizedDescription) }
            self.running = false; self.captureTask = nil
            self.onAutoScroll?(false)
        }
    }
    /// A frame that cannot be matched may still fit after a smaller scroll, so the session goes on
    /// without it. At the size limit no later frame can fit: that error ends the run, keeping the result.
    func append(_ frame:CGImage,to session:CaptureScrollStitcher) async throws -> (session:CaptureScrollStitcher,duplicate:Bool,failed:Bool) {
        do {
            let (next,result)=try await Task.detached(priority:.userInitiated) {var next=session;let result=try next.append(frame);return (next,result)}.value
            try Task.checkCancellation()
            stitcher=next;image=result.image
            fixedLeading=result.fixedLeading;fixedTrailing=result.fixedTrailing
            if !result.duplicate {frames+=1}
            issue=nil
            return (next,result.duplicate,false)
        } catch is CancellationError {throw CancellationError()}
        catch StitchFailure.tooLarge {throw StitchFailure.tooLarge}
        catch {issue=tr(error.localizedDescription);return (session,false,true)}
    }
    func stop() { captureTask?.cancel() }
    func finishStopping() async {await captureTask?.value}
    /// Negative deltas move the content towards its end (down, or right for horizontal pages).
    private static func postScroll(points:CGFloat,horizontal:Bool) {
        let delta=Int32(-points)
        let event=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:2,wheel1:horizontal ? 0 : delta,wheel2:horizontal ? delta : 0,wheel3:0)
        event?.post(tap:.cghidEventTap)
    }
}

@available(macOS 14, *)
@MainActor final class ScrollCaptureWindow: NSWindowController, NSWindowDelegate {
    let model: ScrollCaptureModel
    var captureRunning: Bool { model.running }
    /// Called once the window is closed and its last frame has finished.
    var onRetired:(()->Void)?
    private let region:CaptureRegionSelector.Region
    private var escapeMonitors:[Any]=[]
    init(region:CaptureRegionSelector.Region,captureLoop:(@MainActor () async throws->Void)? = nil,open:@escaping(CGImage)->Void) {
        self.region=region
        model = ScrollCaptureModel(region:region,captureLoop:captureLoop)
        let panel = NSPanel(contentRect: NSRect(x: 0,y: 0,width: 340,height: 480), styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
        panel.title = tr("Scrolling capture"); panel.level = .floating; panel.isReleasedWhenClosed = false; panel.center()
        super.init(window: panel); panel.delegate = self
        panel.contentView = NSHostingView(rootView: ScrollCaptureView(model:model,open:open))
        model.onAutoScroll={ [weak self] active in self?.autoScrollChanged(active) }
        model.onScrollEvent={ [weak self] posting in
            guard let self,let window=self.window else{return}
            window.ignoresMouseEvents=posting && self.regionFrame.map(window.frame.intersects) == true
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    private var regionScreen:NSScreen? {
        NSScreen.screens.first {($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == region.displayID}
    }
    private var regionFrame:CGRect? {regionScreen.map {region.screenFrame(displayFrame:$0.frame)}}
    /// The pointer sits in the region while Thermo scrolls, so the panel must not be under it.
    /// Accessibility, already required for scrolling, also lets Esc arrive from the scrolled app.
    private func autoScrollChanged(_ active:Bool) {
        for monitor in escapeMonitors {NSEvent.removeMonitor(monitor)};escapeMonitors=[]
        window?.ignoresMouseEvents=false
        guard active,let window else{return}
        if let screen=regionScreen,let regionFrame {
            let frames=[screen.visibleFrame]+NSScreen.screens.filter{$0 !== screen}.map(\.visibleFrame)
            if let origin=CaptureRegionSelector.Region.panelOrigin(window.frame,avoiding:regionFrame,visibleFrames:frames) {window.setFrameOrigin(origin)}
        }
        let local=NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
            guard event.keyCode == 53 else{return event}
            MainActor.assumeIsolated {self?.model.stop()};return nil
        }
        let global=NSEvent.addGlobalMonitorForEvents(matching:.keyDown) { [weak self] event in
            guard event.keyCode == 53 else{return}
            MainActor.assumeIsolated {self?.model.stop()}
        }
        escapeMonitors=[local,global].compactMap{$0}
    }
    func windowWillClose(_ notification: Notification) {
        model.stop();autoScrollChanged(false)
        Task { [weak self] in await self?.model.finishStopping();self?.onRetired?() }
    }
    func finishStopping() async{await model.finishStopping()}
}

@available(macOS 14, *)
private struct ScrollCaptureView: View {
    @ObservedObject var model: ScrollCaptureModel
    let open:(CGImage)->Void
    var body: some View {
        VStack(spacing: 12) {
            Text(tr("Scroll the selected content slowly. Thermo windows are excluded.")).font(.callout)
            Toggle(tr("Horizontal scrolling"), isOn: $model.horizontal).disabled(model.running || model.image != nil)
            Toggle(tr("Scroll automatically"), isOn: $model.autoScroll).disabled(model.running || model.image != nil)
                .help(tr("Thermo scrolls the selected area and stops at the end of the page. Requires Accessibility permission."))
            Toggle(tr("Detect fixed edges"),isOn:$model.detectFixedEdges).disabled(model.running || model.image != nil)
                .help(tr("Use manual edge pixels for changing headers or footers."))
            if !model.detectFixedEdges {
                HStack {
                    Text(tr("Leading edge")).font(.caption)
                    TextField(tr("Leading edge"),value:$model.leadingInset,format:.number).frame(width:65)
                    Text(tr("Trailing edge")).font(.caption)
                    TextField(tr("Trailing edge"),value:$model.trailingInset,format:.number).frame(width:65)
                }.disabled(model.running || model.image != nil)
                Text(tr("Top / bottom for vertical scrolling; left / right for horizontal scrolling.")).font(.caption)
            }
            if let image = model.image {
                Image(nsImage: NSImage(cgImage: image,size: .zero)).resizable().scaledToFit().frame(maxHeight: .infinity)
                Text("\(image.width) × \(image.height) · \(model.frames)").font(.caption)
                Text(String(format:tr("Fixed edges: %1$@ / %2$@ px"),String(model.fixedLeading),String(model.fixedTrailing))).font(.caption)
            } else { Spacer() }
            if model.running,model.autoScroll {Text(tr("Press Esc to stop and keep the result.")).font(.caption).foregroundStyle(.secondary)}
            if let issue = model.issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button(tr(model.running ? "Stop" : "Start")) { model.running ? model.stop() : model.start() }
                Button(tr("Edit / pin result")) { if let image = model.image { open(image) } }.disabled(model.running || model.image == nil)
            }
        }.padding(16).frame(minWidth: 260,minHeight: 320)
    }
}

enum ScrollCaptureFailure: LocalizedError {
    case accessibility
    var errorDescription: String? {
        "Automatic scrolling needs Accessibility permission. Allow Thermo in System Settings › Privacy & Security › Accessibility, then start again."
    }
}
