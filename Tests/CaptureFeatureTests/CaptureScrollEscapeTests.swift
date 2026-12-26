import AppKit
import HotkeyCore
import XCTest
@testable import CaptureFeature

@MainActor final class CaptureScrollEscapeTests:XCTestCase {
    private final class Backend:CleanScreenHotkeyBackend {
        final class Lease:CleanScreenHotkeyLease {
            let done:()->Void
            init(_ done:@escaping()->Void) {self.done=done}
            func release() throws {done()}
        }
        enum Refused:Error {case fixture}
        var refuses=false,held=0,binding:CleanScreenKeyBinding?,event:((Bool)->Void)?
        func register(_ binding:CleanScreenKeyBinding,event:@escaping(Bool)->Void) throws -> CleanScreenHotkeyLease {
            if refuses {throw Refused.fixture}
            held+=1;self.binding=binding;self.event=event
            return Lease {self.held-=1}
        }
    }
    func testEscIsClaimedOnlyWhileScrolling() {
        let backend=Backend(),escape=CaptureScrollEscape(backend:backend);var stops=0
        escape.start {stops+=1}
        XCTAssertEqual(backend.held,1);XCTAssertEqual(backend.binding?.keyCode,53);XCTAssertEqual(backend.binding?.modifiers,0)
        XCTAssertFalse(escape.watching,"a watched Esc would also reach the scrolled app")
        backend.event?(true);backend.event?(false);XCTAssertEqual(stops,1)
        escape.start {stops+=1};XCTAssertEqual(backend.held,1)
        escape.end();XCTAssertEqual(backend.held,0)
    }
    func testARefusedClaimStillWatchesEsc() {
        let backend=Backend();backend.refuses=true
        let escape=CaptureScrollEscape(backend:backend)
        escape.start {};XCTAssertTrue(escape.watching)
        escape.end();XCTAssertFalse(escape.watching)
    }
}
