import CloudDriveKit
@testable import DownloadKit
@testable import MediaToolsKit
import ThermoL10n
import VideoKit
import XCTest
@testable import DownloadFeature

private final class CountingBackend: YunXSecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var _writes: [Data] = []
    var writes: [Data] { lock.withLock { _writes } }
    func read() throws -> Data? { lock.withLock { data } }
    func write(_ data: Data) throws { lock.withLock { self.data = data; _writes.append(data) } }
}

private final class StubDrive: CloudDriveProvider, @unchecked Sendable {
    let platform = DrivePlatform.quark
    let capabilities: DriveCapabilities = [.shareListing, .guestShareAccess, .ownFiles, .saveToDrive]
    private let lock = NSLock()
    private var _files: [DriveFile]
    private var _openError: DriveError?
    private var _shareError: DriveError?
    private var _ownError: DriveError?
    private var _cleaned: [String] = []
    private var _passcodes: [String?] = []
    init(_ names: [String]) { _files = names.map { DriveFile(id: $0, name: $0, size: 4, isDirectory: false, parentId: "") } }
    var openError: DriveError? { get { lock.withLock { _openError } } set { lock.withLock { _openError = newValue } } }
    var shareError: DriveError? { get { lock.withLock { _shareError } } set { lock.withLock { _shareError = newValue } } }
    var ownError: DriveError? { get { lock.withLock { _ownError } } set { lock.withLock { _ownError = newValue } } }
    /// Directories whose clean-up request could really be sent.
    var cleaned: [String] { lock.withLock { _cleaned } }
    var passcodes: [String?] { lock.withLock { _passcodes } }

    func isWellFormed(credential: DriveCredential) -> Bool { true }
    func accountState(credential: DriveCredential?) async -> DriveAccountState { .signedIn(nickname: "n") }
    func openShare(_ link: ParsedShareLink, passcode: String?, credential: DriveCredential?) async throws -> ShareSession {
        lock.withLock { _passcodes.append(passcode) }
        if let openError { throw openError }
        return ShareSession(platform: platform, shareId: link.shareId, accessToken: "t", title: "share")
    }
    func listShareFiles(session: ShareSession, directoryId: String?, credential: DriveCredential?) async throws -> [DriveFile] {
        if let shareError { throw shareError }
        return lock.withLock { _files }
    }
    func listFiles(directoryId: String?, credential: DriveCredential) async throws -> [DriveFile] {
        if let ownError { throw ownError }
        return [DriveFile(id: "mine", name: "mine", size: 0, isDirectory: true, parentId: "")]
    }
    func resolveShareFile(session: ShareSession, file: DriveFile, credential: DriveCredential?, options: ShareResolveOptions) async throws -> ResolvedLink {
        ResolvedLink(url: URL(string: "https://dl.example/\(file.id)")!, headers: [:], fileId: file.id, filename: file.name, size: 4, cleanupDirectoryId: "tmp-\(file.id)")
    }
    func cleanup(directoryId: String, credential: DriveCredential) async {
        // URLSession refuses to send from a cancelled task.
        if !Task.isCancelled { lock.withLock { _cleaned.append(directoryId) } }
    }
}

/// Answers the probe, then sends `first` and holds the body open until released.
private final class HeldTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [AsyncThrowingStream<Data, Error>.Continuation] = []
    private var released = false
    private var _started = 0
    private let first: [Data]
    private let length: Int
    var started: Int { lock.withLock { _started } }
    init(first: [Data] = [], length: Int = 4) { self.first = first; self.length = length }

    func fetch(_ request: FetchRequest) async throws -> FetchResponse {
        let info = HTTPResponseInfo(statusCode: 200, headers: ["content-length": "\(length)"])
        let probe = request.range != nil
        let first = self.first
        return FetchResponse(info: info, body: AsyncThrowingStream { continuation in
            if probe { continuation.finish(); return }
            let open = self.lock.withLock { () -> Bool in
                self._started += 1
                if !self.released { self.bodies.append(continuation) }
                return self.released
            }
            if open { continuation.yield(Data("data".utf8)); continuation.finish(); return }
            Task {
                for chunk in first {
                    continuation.yield(chunk)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
        })
    }

    func release() {
        let waiting = lock.withLock { () -> [AsyncThrowingStream<Data, Error>.Continuation] in
            released = true
            defer { bodies = [] }
            return bodies
        }
        for body in waiting { body.yield(Data("data".utf8)); body.finish() }
    }
}

/// Every body ends short of the announced length.
private struct ShortTransport: DownloadTransport {
    func fetch(_ request: FetchRequest) async throws -> FetchResponse {
        FetchResponse(info: HTTPResponseInfo(statusCode: 200, headers: ["content-length": "100"]), body: AsyncThrowingStream {
            $0.yield(Data("data".utf8)); $0.finish()
        })
    }
}

@MainActor
final class YunXTransferTests: XCTestCase {
    private var temp: URL!
    private var store: DownloadStore { DownloadStore(root: temp.appendingPathComponent("store")) }

    override func setUp() async throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: temp) }

    private func model(_ drive: StubDrive, transport: any DownloadTransport = HeldTransport(), jobs: CountingBackend = CountingBackend(), signedIn: Bool = false) throws -> YunXDownloadModel {
        let vault = YunXVault(backend: CountingBackend())
        if signedIn { try vault.add(platform: "quark", fields: ["cookie": "c", "nickname": "n"], key: "cookie") }
        let store = self.store
        let made = YunXDownloadModel(
            vault: vault, settingsStore: YunXSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!, trackers: CountingBackend()),
            jobStore: YunXJobStore(backend: jobs), drives: CloudDriveRegistry(providers: [drive]), downloadStore: store,
            toolsRoot: { [temp] in MediaToolsRoot(url: temp!.appendingPathComponent("tools")) },
            makeEngine: { DownloadEngine(configuration: $0, transport: transport, store: store, sleep: { _ in }) })
        made.settings.saveDirectory = temp.appendingPathComponent("out").path
        return made
    }

    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<800 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out: \(what)", line: line)
    }

    private func opened(_ drive: StubDrive, transport: any DownloadTransport = HeldTransport(), jobs: CountingBackend = CountingBackend(), signedIn: Bool = false) async throws -> YunXDownloadModel {
        let made = try model(drive, transport: transport, jobs: jobs, signedIn: signedIn)
        made.link = "https://pan.quark.cn/s/abc123"
        await made.open()
        return made
    }

    // MARK: Transfers

    func testCancellingStillRemovesTheTemporaryCopyFromTheDrive() async throws {
        let drive = StubDrive(["a"]), transport = HeldTransport()
        let model = try await opened(drive, transport: transport, signedIn: true)
        model.downloadSelected(only: model.files[0])
        await wait("transfer") { transport.started == 1 }
        model.cancel(model.jobs[0])
        await wait("cancelled") { model.jobs[0].state == .cancelled }
        await wait("clean-up") { drive.cleaned == ["tmp-a"] }
        XCTAssertEqual(model.jobs[0].heldBytes, 0, "nothing of a cancelled download is left to free")
    }

    func testAFolderQueuesInOneWriteAndSlotsAreHandedOnInOrder() async throws {
        let names = (0..<7).map { "f\($0)" }
        let transport = HeldTransport(), jobs = CountingBackend()
        let model = try await opened(StubDrive(names), transport: transport, jobs: jobs)
        model.selected = Set(names)
        model.downloadSelected()
        XCTAssertEqual(jobs.writes.count, 1)
        XCTAssertEqual(try JSONDecoder().decode([YunXJobRecord].self, from: try XCTUnwrap(jobs.writes.first)).count, 7)
        await wait("four running") { transport.started == YunXDownloadModel.maxTransfers }
        XCTAssertEqual(model.jobs.filter { $0.state == .running }.count, YunXDownloadModel.maxTransfers)
        let queued = model.jobs.filter { $0.state == .queued }
        XCTAssertEqual(queued.count, 3)
        model.cancel(queued[0])
        await wait("queued cancel") { model.jobs.first { $0.id == queued[0].id }?.state == .cancelled }
        XCTAssertEqual(transport.started, YunXDownloadModel.maxTransfers, "a cancelled wait must not start")
        // One slot frees: exactly one waiting job takes it.
        model.cancel(try XCTUnwrap(model.jobs.first { $0.state == .running }))
        await wait("next one") { transport.started == YunXDownloadModel.maxTransfers + 1 }
        XCTAssertEqual(model.jobs.filter { $0.state == .running }.count, YunXDownloadModel.maxTransfers)
        transport.release()
        await wait("all done") { model.jobs.allSatisfy { !$0.state.isActive } }
        XCTAssertEqual(model.jobs.filter { if case .finished = $0.state { return true } else { return false } }.count, 5)
    }

    func testAStalledConnectionStopsShowingItsLastSpeed() async throws {
        let transport = HeldTransport(first: Array(repeating: Data(repeating: 1, count: 50), count: 6), length: 100_000)
        let model = try model(StubDrive(["a"]), transport: transport)
        model.stallAfter = .milliseconds(700)
        model.link = "https://pan.quark.cn/s/abc123"
        await model.open()
        model.downloadSelected(only: model.files[0])
        await wait("speed") { model.jobs[0].speed > 0 }
        await wait("stall") { model.jobs[0].speed == 0 }
        XCTAssertEqual(model.jobs[0].state, .running)
        model.cancel(model.jobs[0])
        await wait("end") { !model.jobs[0].state.isActive }
    }

    /// A share can be retried from its parts; a video cannot, so its parts must not stay for ever.
    func testOnlyARetryableFailureKeepsItsParts() async throws {
        let share = try await opened(StubDrive(["a"]), transport: ShortTransport())
        share.downloadSelected(only: share.files[0])
        await wait("share failure") { !share.jobs[0].state.isActive }
        XCTAssertTrue(share.jobs[0].canRetry)
        XCTAssertEqual(share.jobs[0].heldBytes, 4)
        XCTAssertEqual(store.list().count, 1)
        share.discard(share.jobs[0])
        XCTAssertEqual(store.list().count, 0)

        let video = try model(StubDrive([]), transport: ShortTransport())
        let media = VideoMedia(url: "https://v.example/a.mp4", kind: .video)
        video.loadVideoForTesting(VideoParseResult(platform: .bilibili, title: "clip", medias: [media]))
        video.download(media)
        await wait("video failure") { !video.jobs[0].state.isActive }
        guard case .failed = video.jobs[0].state else { return XCTFail("\(video.jobs[0].state)") }
        XCTAssertFalse(video.jobs[0].canRetry)
        XCTAssertEqual(video.jobs[0].heldBytes, 0)
        XCTAssertEqual(store.list().count, 0)
    }

    func testAWaitingVideoKeepsItsOwnTitleWhenAnotherIsOpened() async throws {
        let model = try model(StubDrive([]))
        let media = VideoMedia(url: "https://v.example/a.m4s", kind: .video, audioUrl: "https://v.example/b.m4s")
        model.loadVideoForTesting(VideoParseResult(platform: .bilibili, title: "first", medias: [media]))
        model.download(media)
        XCTAssertNotNil(model.pendingFfmpeg)
        model.loadVideoForTesting(VideoParseResult(platform: .bilibili, title: "second", medias: []))
        model.declineFfmpeg()
        XCTAssertEqual(model.jobs.map(\.name), ["first.mp4"])
        model.cancel(model.jobs[0])
        await wait("end") { !model.jobs[0].state.isActive }
    }

    func testDownloadingOneRowKeepsTheTickedFiles() async throws {
        let transport = HeldTransport()
        let model = try await opened(StubDrive(["a", "b", "c"]), transport: transport)
        model.selected = ["a", "b"]
        model.downloadSelected(only: model.files[2])
        XCTAssertEqual(model.selected, ["a", "b"])
        transport.release()
        await wait("end") { !model.jobs[0].state.isActive }
    }

    // MARK: Opening

    func testAPasscodeIsNotSentToTheNextShare() async throws {
        let drive = StubDrive(["a"])
        let model = try model(drive)
        model.link = "https://pan.quark.cn/s/first1"
        model.passcode = "aaaa"
        await model.open()
        model.link = " https://pan.quark.cn/s/first1"
        XCTAssertEqual(model.passcode, "aaaa", "the same share keeps its passcode")
        model.link = "https://pan.quark.cn/s/second2?pwd=bbbb"
        XCTAssertEqual(model.passcode, "")
        await model.open()
        XCTAssertEqual(drive.passcodes, ["aaaa", "bbbb"])
    }

    func testBeingOfflineDoesNotAskForAPasscode() async throws {
        let drive = StubDrive(["a"])
        drive.openError = .transport(code: -1009)
        let model = try await opened(drive)
        XCTAssertFalse(model.passcodeAsked)
        XCTAssertNotNil(model.error)
        drive.openError = .api(message: "need code", code: 41008)
        await model.open()
        XCTAssertTrue(model.passcodeAsked)
    }

    func testAFailedFirstListingIsNotShownAsAnEmptyFolder() async throws {
        let drive = StubDrive(["a"])
        drive.shareError = .transport(code: -1001)
        let model = try await opened(drive)
        XCTAssertFalse(model.browsing)
        XCTAssertTrue(model.path.isEmpty)
        XCTAssertNotNil(model.error)
        drive.shareError = nil
        await model.open()
        XCTAssertTrue(model.browsing)
        XCTAssertEqual(model.files.count, 1)
    }

    func testTheFolderPickerSaysWhenItCouldNotLoad() async throws {
        let drive = StubDrive(["a"])
        let model = try await opened(drive, signedIn: true)
        model.reloadAccounts()
        model.selected = ["a"]
        await model.beginSave()
        XCTAssertEqual(model.savePicker?.folders.map(\.id), ["mine"])
        XCTAssertEqual(model.savePicker?.loading, false)
        drive.ownError = .transport(code: -1009)
        await model.pickerEnter(try XCTUnwrap(model.savePicker?.folders.first))
        XCTAssertEqual(model.savePicker?.listingFailed, true)
        XCTAssertEqual(model.savePicker?.folders, [])
        drive.ownError = nil
        await model.pickerUp(to: 1)
        XCTAssertEqual(model.savePicker?.listingFailed, false)
        XCTAssertEqual(model.savePicker?.trail.map(\.id), ["", "mine"])
        // saveToDrive is not supported by this stub: the ticks must survive the failure.
        await model.confirmSave()
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.selected, ["a"])
    }

    func testAPreviewThatCannotPlayRemovesItsTemporaryCopy() async throws {
        let drive = StubDrive(["a.mkv"])
        let model = try await opened(drive, signedIn: true)
        await model.preview(model.files[0])
        XCTAssertNil(model.preview)
        XCTAssertNotNil(model.error)
        await wait("clean-up") { drive.cleaned == ["tmp-a.mkv"] }
    }

    // MARK: P2P

    func testP2PNamesAndLocations() {
        let saved = L10n.override
        defer { L10n.override = saved }
        L10n.override = .english
        let bare = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        XCTAssertEqual(YunXDownloadModel.p2pName(bare, resolvedName: ""), "Magnet 01234567")
        XCTAssertEqual(YunXDownloadModel.p2pName("magnet:?tr=x", resolvedName: ""), "Magnet download")
        XCTAssertEqual(YunXDownloadModel.p2pName(bare + "&dn=A/B", resolvedName: ""), "A_B")
        XCTAssertEqual(YunXDownloadModel.p2pName(bare, resolvedName: " Real name "), "Real name")
        let out = URL(fileURLWithPath: "/tmp/out", isDirectory: true)
        func location(_ names: [String]) -> String { YunXDownloadModel.p2pLocation(names.map { out.appendingPathComponent($0) }, in: out).path }
        XCTAssertEqual(location(["movie.mkv"]), "/tmp/out/movie.mkv")
        XCTAssertEqual(location(["Show/1.mkv", "Show/Subs/1.srt"]), "/tmp/out/Show")
        XCTAssertEqual(location(["a", "b"]), "/tmp/out")
        XCTAssertEqual(location([]), "/tmp/out")
    }
}
