import AppKit
import WebKit
import XCTest
@testable import WebAppsFeature

@MainActor final class WebExportWorkflowTests: XCTestCase {
    func testClearingAndTrimmingTheShelfNeverDropsRunningTransfersOrDeletesFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("original".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let history = WebExportHistory()
        let live = history.begin(url, progress: Progress(totalUnitCount: -1))
        for _ in 0..<12 {
            let token = history.begin(url, progress: Progress(totalUnitCount: 1))
            history.update(token, .saved)
        }
        XCTAssertEqual(history.items.count, 9)
        history.clearFinished()
        XCTAssertEqual(history.items.map(\.id), [live])
        history.update(live, .stopping)
        history.clearFinished()
        XCTAssertEqual(history.items.count, 1)
        history.update(live, .cancelled)
        history.update(live, .saved)
        guard case .cancelled? = history.items.first?.state else { return XCTFail("Cancellation is terminal") }
        history.clearFinished()
        XCTAssertTrue(history.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), Data("original".utf8))
    }

    func testWebKitExportPublishesReceiptOnlyAfterTheRealFileIsWritten() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("<!doctype html><title>Export fixture</title><body>Ready</body>".utf8)
            .write(to: dir.appendingPathComponent("index.html"))
        let destination = dir.appendingPathComponent("receipt.txt")
        let host = WebAppHost(app: .pdf, root: dir, dataStore: .nonPersistent(), chooseExport: { _ in destination })
        defer { host.close() }
        let ready = expectation(description: "WebKit loaded the local page")
        let observer = host.$loadState.sink { value in if value == .ready { ready.fulfill() } }
        defer { observer.cancel() }
        await fulfillment(of: [ready], timeout: 20)
        let saved = expectation(description: "Export committed before receipt")
        let receipt = host.exports.$items.sink { items in
            if let first = items.first, case .saved = first.state { saved.fulfill() }
        }
        defer { receipt.cancel() }
        _ = try await host.webView.evaluateJavaScript("""
            (() => { const link = document.createElement('a');
              link.download = 'receipt.txt'; link.href = URL.createObjectURL(new Blob(['Thermo workflow fixture']));
              document.body.appendChild(link); link.click(); })()
            """)
        await fulfillment(of: [saved], timeout: 15)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "Thermo workflow fixture")
        XCTAssertEqual(host.exports.items.first?.url, destination)
        XCTAssertFalse(host.exporting)
        host.exports.clearFinished()
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }
}
