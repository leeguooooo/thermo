import AppKit
import SwiftUI
import ThermoL10n
import UniformTypeIdentifiers
import WebKit

/// One web app's web view. Pages come only from the app's own folder through `thermo-webapp://`;
/// every http(s) load is blocked, so analytics and the Puter SDK never leave the Mac.
@MainActor final class WebAppHost: NSObject, ObservableObject {
    enum LoadState: Equatable {
        case loading, ready, failed(String)
    }
    @Published private(set) var loadState: LoadState = .loading
    private var offlineRulesInstalled = false
    private var entryNavigation: WKNavigation?
    static let scheme = "thermo-webapp"
    let app: WebApp
    let webView: WKWebView
    private let files: WebAppSchemeHandler
    private var store: WebAppLocalStore?
    private enum DownloadState {
        case choosingDestination
        case writing(UUID, WebAppExport)
        case cancelling(UUID, WebAppExport)
    }
    private var downloads: [WKDownload: DownloadState] = [:]
    let exports = WebExportHistory()
    private let chooseExport: (String) -> URL?
    private var closed = false
    var exporting: Bool { !downloads.isEmpty }

    init(app: WebApp, root: URL, dataStore: WKWebsiteDataStore? = nil, chooseExport: ((String) -> URL?)? = nil) {
        self.chooseExport = chooseExport ?? { filename in
            let panel = NSSavePanel()
            panel.nameFieldStringValue = filename
            panel.canCreateDirectories = true
            return panel.runModal() == .OK ? panel.url : nil
        }
        self.app = app
        files = WebAppSchemeHandler(root: root)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(files, forURLScheme: Self.scheme)
        // Separate storage per app: one app cannot read another's local data.
        config.websiteDataStore = dataStore ?? .dedicated(for: app)
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let controller = config.userContentController
        controller.addUserScript(.init(source: app.offlineScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if app.needsLocalStore {
            let store = WebAppLocalStore(directory: WebAppResources.dataDirectory(for: app))
            controller.addScriptMessageHandler(store, contentWorld: .page, name: WebAppLocalStore.handlerName)
            controller.addUserScript(.init(source: WebAppLocalStore.shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            self.store = store
        }
        webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        super.init()
        webView.uiDelegate = self
        webView.navigationDelegate = self
        loadPage()
    }

    func loadPage() {
        guard !closed else { return }
        loadState = .loading
        if offlineRulesInstalled {
            entryNavigation = webView.load(URLRequest(url: URL(string: "\(Self.scheme)://\(app.slug)/index.html")!))
        } else {
            Task { [weak self] in
                do {
                    let rules = try await Self.offlineRules()
                    guard let self, !self.closed else { return }
                    self.webView.configuration.userContentController.add(rules)
                    self.offlineRulesInstalled = true
                    self.loadPage()
                } catch {
                    guard let self, !self.closed else { return }
                    self.loadState = .failed(error.localizedDescription)
                }
            }
        }
    }

    func close() {
        closed = true
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
        store = nil
    }

    // Each enabled app uses the same rules. Compile once even when several pages open together.
    private static var pendingRules: Task<WKContentRuleList, Error>?

    private static func offlineRules() async throws -> WKContentRuleList {
        if let pendingRules { return try await pendingRules.value }
        let task = Task { @MainActor in
            guard let store = WKContentRuleListStore.default() else { throw URLError(.resourceUnavailable) }
            let identifier = "dev.thermo.webapps.offline.v2"
            if let existing = try? await store.contentRuleList(forIdentifier: identifier) { return existing }
            let json = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]"#
            do {
                guard let compiled = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) else {
                    throw WKError(.contentRuleListStoreCompileFailed)
                }
                return compiled
            } catch {
                // Another Thermo process may have finished compiling the same list.
                if let existing = try? await store.contentRuleList(forIdentifier: identifier) { return existing }
                throw error
            }
        }
        pendingRules = task
        do { return try await task.value }
        catch {
            pendingRules = nil
            throw error
        }
    }
}

private extension WKWebsiteDataStore {
    /// A persistent store of its own per app (macOS 14+). On older systems the default store is shared,
    /// but each app is still its own origin (`thermo-webapp://<app>`), so their data stays apart.
    @MainActor static func dedicated(for app: WebApp) -> WKWebsiteDataStore {
        if #available(macOS 14.0, *) {
            return WKWebsiteDataStore(forIdentifier: app.storeIdentifier)
        }
        return .default()
    }
}

extension WebApp {
    /// Stable per app; changing it would lose the app's saved browser data.
    var storeIdentifier: UUID {
        switch self {
        case .pdf: return UUID(uuidString: "6B2F7C1E-4A0D-4E57-9A1B-0C5D2E8F3A01")!
        case .photoStudio: return UUID(uuidString: "6B2F7C1E-4A0D-4E57-9A1B-0C5D2E8F3A02")!
        case .timeTracking: return UUID(uuidString: "6B2F7C1E-4A0D-4E57-9A1B-0C5D2E8F3A03")!
        }
    }
}

extension WebAppHost: WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation, navigation === entryNavigation else { return }
        entryNavigation = nil
        loadState = .ready
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard let navigation, navigation === entryNavigation else { return }
        entryNavigation = nil
        loadState = .failed(error.localizedDescription)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        entryNavigation = nil
        loadState = .failed(WKError(.webContentProcessTerminated).localizedDescription)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        switch url.scheme {
        case Self.scheme, "blob", "data", "about":
            decisionHandler(action.shouldPerformDownload ? .download : .allow)
        case "http", "https", "mailto":
            // A link the person clicked opens in their browser; nothing loads inside the app.
            if action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        default:
            decisionHandler(.cancel)
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { adopt(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { adopt(download) }

    private func adopt(_ download: WKDownload) {
        guard !closed else { download.cancel(nil); return }
        downloads[download] = .choosingDestination
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard !closed, case .choosingDestination? = downloads[download],
              let url = chooseExport(suggestedFilename), !closed else {
            downloads[download] = nil
            return completionHandler(nil)
        }
        let id = exports.begin(url, progress: download.progress)
        do {
            let export = try WebAppExport(destination: url)
            downloads[download] = .writing(id, export)
            completionHandler(export.stagedFile)
        } catch {
            downloads[download] = nil
            exports.update(id, .failed(error.localizedDescription))
            completionHandler(nil)
        }
    }

    func cancelExport(_ id: UUID) {
        guard let (download, state) = downloads.first(where: { entry in
            if case let .writing(token, _) = entry.value { return token == id }
            return false
        }), case let .writing(_, export) = state else { return }
        downloads[download] = .cancelling(id, export)
        exports.update(id, .stopping)
        download.cancel { [weak self] _ in
            guard let self, case .cancelling? = self.downloads.removeValue(forKey: download) else { return }
            self.exports.update(id, .cancelled)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        switch downloads.removeValue(forKey: download) {
        case let .writing(id, export):
            do { try export.finish(); exports.update(id, .saved) }
            catch { exports.update(id, .failed(error.localizedDescription)) }
        case let .cancelling(id, _): exports.update(id, .cancelled)
        default: break
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        switch downloads.removeValue(forKey: download) {
        case let .writing(id, _): exports.update(id, .failed(error.localizedDescription))
        case let .cancelling(id, _): exports.update(id, .cancelled)
        case .choosingDestination: NSApp.presentError(error)
        case nil: break
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        completionHandler(panel.runModal() == .OK ? panel.urls : nil)
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert(); alert.messageText = message; alert.runModal(); completionHandler()
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        completionHandler(Self.confirmation(message).runModal() == .alertFirstButtonReturn)
    }
    static func confirmation(_ message: String) -> NSAlert {
        let alert = NSAlert(); alert.messageText = message
        alert.addButton(withTitle: tr("Continue")); alert.addButton(withTitle: tr("Cancel"))
        // AppKit gives Escape only to a button titled "Cancel" in English.
        alert.buttons[1].keyEquivalent = "\u{1b}"
        return alert
    }
    /// `window.open` (e.g. a print preview) stays inside the same view instead of a new window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, url.scheme == "http" || url.scheme == "https" { NSWorkspace.shared.open(url) }
        else if action.request.url != nil { webView.load(action.request) }
        return nil
    }
}

/// WebKit requires a new file. Keep the user's previous copy in place until the export completes.
final class WebAppExport {
    private let destination: URL
    private let directory: URL
    private let original: FileState?
    let stagedFile: URL

    init(destination: URL) throws {
        self.destination = destination
        original = try FileState.read(destination)
        directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: destination, create: true)
        stagedFile = directory.appendingPathComponent("download")
    }

    func finish() throws {
        guard let original else {
            try FileManager.default.moveItem(at: stagedFile, to: destination)
            return
        }
        // File coordination serializes cooperating writers; verify the same version the user chose.
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing, error: &coordinationError) { url in
            do {
                guard try FileState.read(url) == original else { throw CocoaError(.fileWriteFileExists) }
                _ = try FileManager.default.replaceItemAt(url, withItemAt: stagedFile)
            } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError { throw error }
    }

    private struct FileState: Equatable {
        let device: dev_t, inode: ino_t, size: off_t
        let changedSeconds: Int, changedNanoseconds: Int

        static func read(_ url: URL) throws -> Self? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return .init(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                         changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// Serves the app's built files. Paths cannot leave the app's folder.
final class WebAppSchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL
    init(root: URL) { self.root = root.standardizedFileURL }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let file = Self.file(for: url, in: root),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            let response = HTTPURLResponse(url: task.request.url ?? root, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!
            task.didReceive(response); task.didReceive(Data()); task.didFinish()
            return
        }
        let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? Self.fallbackType(file.pathExtension)
        let headers = ["Content-Type": type, "Content-Length": String(data.count),
                       // Lets pdf.js and OCR use shared memory and workers as on the web.
                       "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp",
                       "Cross-Origin-Resource-Policy": "same-origin", "Cache-Control": "no-cache"]
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    static func file(for url: URL, in root: URL) -> URL? {
        var path = url.path.removingPercentEncoding ?? url.path
        if path.isEmpty || path.hasSuffix("/") { path += "index.html" }
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        return file
    }
    static func fallbackType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "js", "mjs": return "text/javascript"
        case "wasm": return "application/wasm"
        case "traineddata", "bcmap", "pfb": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}

/// Full-bleed page; the title bar area above stays draggable.
struct WebAppPage: View {
    @ObservedObject var host: WebAppHost

    var body: some View {
        WebAppContainer(host: host)
            .overlay {
                switch host.loadState {
                case .ready:
                    EmptyView()
                case .loading:
                    ProgressView(tr("Loading")).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                case let .failed(message):
                    VStack(spacing: 10) {
                        Label(tr(host.app.manifest.name), systemImage: host.app.manifest.symbol)
                            .font(.headline).accessibilityAddTraits(.isHeader)
                        Text(message).multilineTextAlignment(.center).textSelection(.enabled)
                            .foregroundStyle(.secondary).frame(maxWidth: 420)
                        Button(tr("Retry")) { host.loadPage() }.keyboardShortcut(.defaultAction)
                    }
                    .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                WebExportShelf(history: host.exports, cancel: host.cancelExport)
            }
    }
}

private struct WebAppContainer: NSViewRepresentable {
    let host: WebAppHost
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }
    func updateNSView(_ container: NSView, context: Context) {
        if host.webView.superview !== container { attach(to: container) }
    }
    private func attach(to container: NSView) {
        let web = host.webView
        web.removeFromSuperview()
        web.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            web.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
        ])
    }
}
