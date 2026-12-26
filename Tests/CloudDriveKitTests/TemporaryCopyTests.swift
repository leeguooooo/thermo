import XCTest
@testable import CloudDriveKit

/// Like URLSession, refuses to send from a cancelled task. Cancels the caller at `cancelAt`, as the
/// Cancel button does in the middle of a save.
private final class CancellingTransport: HTTPTransport, @unchecked Sendable {
    let inner: FakeTransport
    let cancelAt: String
    init(_ inner: FakeTransport, cancelAt: String) { self.inner = inner; self.cancelAt = cancelAt }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if request.url.absoluteString.contains(cancelAt) { withUnsafeCurrentTask { $0?.cancel() } }
        try Task.checkCancellation()
        return try await inner.send(request)
    }
}

/// A share saved into the account for its link must not stay there when no link comes back.
final class TemporaryCopyTests: XCTestCase {
    private func rules() -> [FakeTransport.Rule] {
        [("file/download", json(#"{"code":31001,"message":"denied"}"#)),
         ("file?pr=ucpro&fr=pc&pdir_fid=0&page=1&size=100", json(#"{"status":200,"data":{"list":[{"fid":"tmp","file_name":"Thermo临时转存","dir":true}]}}"#)),
         ("file?pr=ucpro&fr=pc", json(#"{"status":200,"data":{"fid":"sub"}}"#))]
    }

    private func deleted(_ transport: FakeTransport) throws -> [String]? {
        guard let index = transport.requests.lastIndex(where: { $0.url.path.hasSuffix("/file/delete") }) else { return nil }
        return try transport.body(index)["filelist"] as? [String]
    }

    func testQuarkRemovesItsDirectoryWhenTheSaveFails() async throws {
        let transport = FakeTransport(rules() + [("sharepage/save", json(#"{"code":32003,"message":"full"}"#))], fallback: json(#"{"status":200,"data":{}}"#))
        do {
            _ = try await provider(transport).resolveShareFile(session: session, file: sharedFile, credential: cookie, options: .init(skipSpaceCheck: true))
            XCTFail("expected a failure")
        } catch { XCTAssertEqual(error as? DriveError, .api(message: "full", code: 0)) }
        XCTAssertEqual(try deleted(transport), ["sub"])
    }

    func testQuarkRemovesItsDirectoryAfterACancel() async throws {
        let transport = FakeTransport(rules(), fallback: json(#"{"status":200,"data":{}}"#))
        let quark = QuarkProvider(api: QuarkAPI(transport: CancellingTransport(transport, cancelAt: "sharepage/save"), credentialUpdated: { _, _ in }, sleep: { _ in }))
        let resolving = Task { try await quark.resolveShareFile(session: session, file: sharedFile, credential: cookie, options: .init(skipSpaceCheck: true)) }
        do {
            _ = try await resolving.value
            XCTFail("expected a cancellation")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try deleted(transport), ["sub"])
    }
}
