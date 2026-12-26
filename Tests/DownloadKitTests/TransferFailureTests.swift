import Foundation
import XCTest
@testable import DownloadKit

final class TransferFailureTests: XCTestCase {
    private struct SignInFirst: Error, Equatable {}
    private var directory: URL!
    private let source = URL(string: "https://example.test/file.bin")!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TransferFailure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private var store: DownloadStore { DownloadStore(root: directory.appendingPathComponent("state")) }
    private var destination: URL { directory.appendingPathComponent("out/file.bin") }

    func testAFullDiskIsToldApartFromOtherFileErrors() {
        XCTAssertEqual(DownloadError.file(CocoaError(.fileWriteOutOfSpace)), .diskFull)
        XCTAssertEqual(DownloadError.file(POSIXError(.ENOSPC)), .diskFull)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])
        XCTAssertEqual(DownloadError.file(wrapped), .diskFull)
        XCTAssertEqual(DownloadError.posix(ENOSPC), .diskFull)
        XCTAssertEqual(DownloadError.posix(EACCES), .io("Permission denied"))
        guard case .io = DownloadError.file(CocoaError(.fileWriteNoPermission)) else { return XCTFail("a permission error is not a full disk") }
    }

    /// The refresher signs in to a drive, so its own reason must reach the page.
    func testTheRefreshersErrorIsNotTurnedIntoAFileError() async throws {
        let transport = FakeTransport(content: Data(repeating: 1, count: 100), override: { _, _ in throw DownloadError.httpStatus(403) })
        let engine = DownloadEngine(transport: transport, store: store, sleep: { _ in })
        let task = try engine.makeTask(DownloadRequest(url: source, destination: destination, refreshLink: { _ in throw SignInFirst() }))
        await task.start()
        do {
            _ = try await task.result()
            XCTFail("expected a failure")
        } catch { XCTAssertEqual(error as? SignInFirst, SignInFirst(), "\(error)") }
    }

    func testAPausedDownloadReportsNoSpeed() async throws {
        let ticks = LockedTicks()
        let transport = FakeTransport(content: Data(repeating: 1, count: 100), override: { _, _ in
            let body = AsyncThrowingStream<Data, Error> { continuation in
                Task {
                    for _ in 0..<99 { continuation.yield(Data([1])); try? await Task.sleep(for: .milliseconds(20)) }
                }
            }
            return FetchResponse(info: HTTPResponseInfo(statusCode: 206, headers: ["Content-Range": "bytes 0-99/100"]), body: body)
        })
        let engine = DownloadEngine(
            configuration: DownloadConfiguration(concurrency: 1, progressInterval: 0), transport: transport, store: store,
            sleep: { _ in }, clock: { ticks.next() }, watchdogSleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let task = try engine.makeTask(DownloadRequest(url: source, destination: destination))
        await task.start()
        var moving = 0.0
        for await progress in task.progress where progress.bytesPerSecond > 0 { moving = progress.bytesPerSecond; break }
        XCTAssertGreaterThan(moving, 0)
        await task.pause()
        var paused: DownloadProgress?
        for await progress in task.progress { paused = progress; break }
        XCTAssertEqual(paused?.phase, .paused)
        XCTAssertEqual(paused?.bytesPerSecond, 0)
        await task.cancel()
    }
}

private final class LockedTicks: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    func next() -> TimeInterval { lock.withLock { value += 0.5; return value } }
}
