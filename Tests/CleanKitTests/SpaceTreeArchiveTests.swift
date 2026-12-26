import XCTest
@testable import CleanKit

final class SpaceTreeArchiveTests: XCTestCase {
    private func json(_ tree: SpaceTree) throws -> Data { let e = JSONEncoder(); e.outputFormatting = .sortedKeys; return try e.encode(tree) }
    private func sample() -> SpaceTree {
        func entry(_ path: String, _ name: String, dir: Bool = false, bytes: Int64 = 5, state: AppSizeState? = .complete, newest: Date? = nil) -> SpaceEntry {
            var e = SpaceEntry(path: path, name: name, isDir: dir, bytes: bytes, files: 3, newest: newest); e.sizeState = state; return e
        }
        let root = SpaceFolder(entry: entry("/", "Macintosh HD", dir: true, bytes: .max, state: .incomplete, newest: Date(timeIntervalSinceReferenceDate: 820_000_000.123456)), children: [
            entry("/Users", "用户", dir: true), entry("/caf\u{e9}", "cafe\u{301}", state: nil), entry("/a:b", "a:b", bytes: 0, state: .unavailable), entry("/x", "x", state: .unmeasured)], otherBytes: 1 << 40, otherCount: 300)
        return SpaceTree(root: "/", scanned: Date(timeIntervalSinceReferenceDate: 819_999_595.055243), folders: ["/": root, "/Users": SpaceFolder(entry: entry("/Users", "用户", dir: true), children: [entry("/Users/me", "me", dir: true)], otherBytes: 0, otherCount: 0)],
                         large: [LargeFile(path: "/x", bytes: 1 << 33, modified: Date(timeIntervalSinceReferenceDate: -5))], unreadable: ["/a:b"], complete: false, duration: 44.25, language: "zh-Hans", sizeVersion: 1, cancelled: false)
    }
    func testEveryFieldComesBack() throws {
        var tree = sample(), trees = [tree]
        tree.language = nil; tree.sizeVersion = nil; tree.cancelled = nil; tree.complete = true; trees.append(tree)
        tree.cancelled = true; tree.folders = [:]; tree.large = []; tree.unreadable = []; trees.append(tree)
        for tree in trees {
            let back = try XCTUnwrap(SpaceTreeArchive.decode(SpaceTreeArchive.encode(tree)))
            XCTAssertEqual(try json(back), try json(tree))
        }
        // Two Unicode spellings of one name stay what they were on disk.
        let back = try XCTUnwrap(SpaceTreeArchive.decode(SpaceTreeArchive.encode(sample()))?.folders["/"]?.children[1])
        XCTAssertEqual(Array(back.path.utf8), Array("/caf\u{e9}".utf8)); XCTAssertEqual(Array(back.name.utf8), Array("cafe\u{301}".utf8))
    }
    func testADamagedFileIsRefused() throws {
        let data = SpaceTreeArchive.encode(sample())
        for length in 0..<data.count { XCTAssertNil(SpaceTreeArchive.decode(data.prefix(length)), "\(length)") }
        XCTAssertNil(SpaceTreeArchive.decode(data + [0])); XCTAssertNil(SpaceTreeArchive.decode(try json(sample())))
        for index in data.indices { for value: UInt8 in [0x00, 0x7f, 0x80, 0xff] { var bad = data; bad[index] = value; _ = SpaceTreeArchive.decode(bad) } }
    }
    func testAMapSavedByAnEarlierVersionIsStillRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        try Data(count: 2_000_000).write(to: dir.appendingPathComponent("file.bin"))
        let tree = SpaceLens.scan(dir.path), url = dir.appendingPathComponent("cache.json")
        try JSONEncoder().encode(tree).write(to: url)
        XCTAssertEqual(try json(XCTUnwrap(SpaceLens.cached(root: dir.path, from: url))), try json(tree))
        SpaceLens.save(tree, to: url); XCTAssertTrue(try Data(contentsOf: url).starts(with: SpaceTreeArchive.magic))
        XCTAssertEqual(try json(XCTUnwrap(SpaceLens.cached(root: dir.path, from: url))), try json(tree))
    }
    /// Set THERMO_SPACE_CACHE to a saved map to compare both formats on it.
    func testRealMap() throws {
        guard let path = ProcessInfo.processInfo.environment["THERMO_SPACE_CACHE"] else { throw XCTSkip("needs a saved map") }
        func timed<T>(_ label: String, _ work: () throws -> T) rethrows -> T { let start = Date(); defer { print("SPACE \(label) \(Date().timeIntervalSince(start))") }; return try work() }
        let old = try Data(contentsOf: URL(fileURLWithPath: path)), tree = try timed("json decode") { try JSONDecoder().decode(SpaceTree.self, from: old) }
        let new = timed("encode") { SpaceTreeArchive.encode(tree) }, back = try XCTUnwrap(timed("decode") { SpaceTreeArchive.decode(new) })
        print("SPACE bytes \(old.count) \(new.count)")
        XCTAssertEqual(try json(back), try json(tree))
        try new.write(to: URL(fileURLWithPath: path + ".compact"))
    }
}
