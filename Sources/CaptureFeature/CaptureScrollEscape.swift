import AppKit
import HotkeyCore

/// Esc while Thermo scrolls another app. Claimed as a hot key, so the scrolled app does not also act on it,
/// which could close the very page being captured. Held only while scrolling runs.
@MainActor final class CaptureScrollEscape {
    private static let binding=CleanScreenKeyBinding(keyCode:53,modifiers:0,keyLabel:"Esc")
    private let backend:any CleanScreenHotkeyBackend
    private var lease:(any CleanScreenHotkeyLease)?
    private var monitors:[Any]=[]
    init(backend:(any CleanScreenHotkeyBackend)?=nil) {
        self.backend=backend ?? CarbonCleanScreenHotkeys(validate:{$0.keyCode == 53},shared:{_ in true})
    }
    /// Esc could not be claimed, so it is only watched and still reaches the scrolled app.
    var watching:Bool {!monitors.isEmpty}
    func start(_ stop:@escaping @MainActor ()->Void) {
        end()
        lease=try? backend.register(Self.binding) { pressed in if pressed {stop()} }
        guard lease == nil else{return}
        let local=NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
            guard event.keyCode == 53 else{return event}
            MainActor.assumeIsolated {stop()};return nil
        }
        // Accessibility, already required for scrolling, also lets Esc arrive from the scrolled app.
        let global=NSEvent.addGlobalMonitorForEvents(matching:.keyDown) { event in
            guard event.keyCode == 53 else{return}
            MainActor.assumeIsolated {stop()}
        }
        monitors=[local,global].compactMap{$0}
    }
    func end() {
        for monitor in monitors {NSEvent.removeMonitor(monitor)};monitors=[]
        try? lease?.release();lease=nil
    }
}
