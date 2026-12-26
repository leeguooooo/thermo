import XCTest
@testable import CleanKit

final class LocalAITests: XCTestCase {
    func testPicksSmallChatModel() {
        XCTAssertEqual(LocalAI.pickModel(["claude/claude-opus-5-5", "claude/claude-haiku-5-5", "codex/gpt-6-luna"]), "claude/claude-haiku-5-5")
        XCTAssertEqual(LocalAI.pickModel(["gpt-image-2", "text-embedding-3", "codex/gpt-6-luna"]), "codex/gpt-6-luna")
        XCTAssertEqual(LocalAI.pickModel(["llama3:8b"]), "llama3:8b")
        XCTAssertNil(LocalAI.pickModel(["nomic-embed-text"]))
    }

    func testParsesJSONEvenInsideFences() {
        let a = LocalAI.parse("```json\n{\"verdict\":\"keep\",\"reason\":\"Photos library.\",\"how\":\"\"}\n```", source: "x")
        XCTAssertEqual(a?.verdict, .keep)
        XCTAssertEqual(a?.reason, "Photos library.")
        XCTAssertNil(a?.how)
        let b = LocalAI.parse(#"{"verdict":"DELETE","reason":"Rebuilt.","how":"xcrun simctl delete unavailable"}"#, source: "x")
        XCTAssertEqual(b?.verdict, .delete)
        XCTAssertEqual(b?.how, "xcrun simctl delete unavailable")
    }

    func testPlainTextOrUnknownVerdictIsCautious() {
        XCTAssertEqual(LocalAI.parse("It depends on whether you still use it.", source: "x")?.verdict, .careful)
        XCTAssertEqual(LocalAI.parse(#"{"verdict":"maybe","reason":"?"}"#, source: "x")?.verdict, .careful)
        XCTAssertNil(LocalAI.parse("  \n", source: "x"))
    }

    func testFactsUseTildeAndCapNames() {
        let q = LocalAIQuestion(title: "Devices", path: "/Users/u/Library/Developer/CoreSimulator/Devices", bytes: 1_000_000,
                                note: "Old simulators", children: (1...25).map { "d\($0)" }, blocked: "in use", home: "/Users/u")
        let f = q.facts
        XCTAssertTrue(f.contains("Path: ~/Library/Developer/CoreSimulator/Devices"))
        XCTAssertFalse(f.contains("/Users/u/"))
        XCTAssertTrue(f.contains("d20, … (5 more)"))
        XCTAssertFalse(f.contains("d21"))
        XCTAssertTrue(f.contains("Thermo will not remove it: in use"))
    }

    func testDiscoveryOnlyAsksLoopback() async {
        StubProtocol.seen = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let found = await LocalAI.discover(home: "/nonexistent", session: URLSession(configuration: config))
        XCTAssertEqual(found, .http(name: "Ollama", base: URL(string: "http://127.0.0.1:11434/v1")!, model: "qwen3:4b"))
        XCTAssertFalse(StubProtocol.seen.isEmpty)
        XCTAssertTrue(StubProtocol.seen.allSatisfy { $0.host == "127.0.0.1" })
    }

    func testFolderReviewMatchesNamesAndDropsInventedOnes() {
        let home = "/Users/x"
        let q = LocalAIFolderQuestion(path: home + "/p", items: [
            .init(name: "target", path: home + "/p/target", isDir: true, bytes: 6_000_000_000, files: 26735),
            .init(name: ".git", path: home + "/p/.git", isDir: true, bytes: 242_000_000, locked: "git metadata"),
            .init(name: "docs", path: home + "/p/docs", isDir: true, bytes: 164_000_000),
        ], home: home)
        XCTAssertTrue(q.facts.contains("Folder: ~/p"))
        // Which kind of space macOS puts before the unit depends on its version and region.
        let facts = String(q.facts.map { $0.isWhitespace && !$0.isNewline ? " " : $0 })
        XCTAssertTrue(facts.contains("- .git (folder, 242 MB"), q.facts)
        XCTAssertTrue(q.facts.contains("locked: git metadata"))
        let raw = #"Sure: {"summary":"Rust project.","items":[{"name":"target","verdict":"delete","reason":"Build output.","how":"cargo clean"},{"name":"docs/","verdict":"keep","reason":"Docs."},{"name":"secret","verdict":"delete","reason":"made up"}]}"#
        let a = LocalAI.parseFolder(raw, question: q, source: "x")
        XCTAssertEqual(a?.summary, "Rust project.")
        XCTAssertEqual(a?.verdicts[home + "/p/target"]?.verdict, .delete)
        XCTAssertEqual(a?.verdicts[home + "/p/target"]?.how, "cargo clean")
        XCTAssertEqual(a?.verdicts[home + "/p/docs"]?.verdict, .keep)
        XCTAssertNil(a?.verdicts[home + "/p/.git"])
        XCTAssertEqual(a?.verdicts.count, 2)
        XCTAssertNil(LocalAI.parseFolder("no json here", question: q, source: "x"))
        XCTAssertNil(LocalAI.parseFolder(#"{"items":[{"name":"nope","verdict":"delete","reason":"?"}]}"#, question: q, source: "x"))
    }

    func testFolderQuestionListsTheBiggestAndCountsTheRest() {
        let items = (0..<50).map { LocalAIFolderQuestion.Item(name: "f\($0)", path: "/h/f\($0)", isDir: false, bytes: Int64($0)) }
        let q = LocalAIFolderQuestion(path: "/h", items: items, otherCount: 3, otherBytes: 100, home: "/h")
        XCTAssertEqual(q.items.count, LocalAIFolderQuestion.limit)
        XCTAssertEqual(q.items.first?.name, "f49")
        XCTAssertEqual(q.otherCount, 13)
        XCTAssertEqual(q.otherBytes, 100 + (0..<10).reduce(0) { $0 + Int64($1) })
    }
}

/// magpie is not running; Ollama answers with one model.
private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var seen: [URL] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.seen.append(url)
        guard url.port == 11434 else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        let body = Data(#"{"data":[{"id":"nomic-embed-text"},{"id":"qwen3:4b"}]}"#.utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
