import Foundation

/// The saved disk map. A whole disk has hundreds of thousands of items; as JSON with every full path the file took
/// seconds to read and could outgrow the size limit, so the next visit walked the disk again. Here an item stores
/// its name, and its path only when that is not its folder's path plus the name.
enum SpaceTreeArchive {
    static let magic = Array("THSPACE1".utf8)

    static func encode(_ tree: SpaceTree) -> Data {
        var out = Writer(); out.bytes = magic
        out.text(tree.root); out.date(tree.scanned); out.double(tree.duration)
        out.byte((tree.complete ? 1 : 0) | (tree.cancelled.map { $0 ? 6 : 2 } ?? 0) | (tree.language != nil ? 8 : 0) | (tree.sizeVersion != nil ? 16 : 0))
        if let language = tree.language { out.text(language) }
        if let version = tree.sizeVersion { out.number(Int64(version)) }
        out.number(Int64(tree.unreadable.count)); tree.unreadable.forEach { out.text($0) }
        out.number(Int64(tree.large.count))
        for file in tree.large { out.text(file.path); out.number(file.bytes); out.date(file.modified) }
        out.number(Int64(tree.folders.count))
        for (path, folder) in tree.folders {
            out.text(path)
            entry(folder.entry, expected: path, to: &out)
            out.number(folder.otherBytes); out.number(Int64(folder.otherCount)); out.number(Int64(folder.children.count))
            let prefix = inside(path)
            for child in folder.children { entry(child, expected: prefix + child.name, to: &out) }
        }
        return Data(out.bytes)
    }

    /// Nil for anything that is not a whole, well-formed archive.
    static func decode(_ data: Data) -> SpaceTree? {
        guard data.starts(with: magic) else { return nil }
        return data.withUnsafeBytes { raw in
            var input = Reader(raw: raw, at: magic.count)
            return try? tree(&input)
        }
    }

    private static func inside(_ folder: String) -> String { folder == "/" ? "/" : folder + "/" }

    private static let states: [AppSizeState] = [.unmeasured, .complete, .incomplete, .unavailable]

    private static func entry(_ e: SpaceEntry, expected: String, to out: inout Writer) {
        // Byte for byte: Swift's == also accepts another Unicode spelling of the same name.
        let implied = e.path.utf8.elementsEqual(expected.utf8)
        let state = e.sizeState.flatMap { states.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        out.byte((e.isDir ? 1 : 0) | (e.newest != nil ? 2 : 0) | (implied ? 0 : 4) | UInt8(state) << 3)
        out.text(e.name)
        if !implied { out.text(e.path) }
        out.number(e.bytes); out.number(Int64(e.files))
        if let newest = e.newest { out.date(newest) }
    }

    private static func entry(_ input: inout Reader, folder: String? = nil, prefix: String = "") throws -> SpaceEntry {
        let flags = try input.byte(), state = Int(flags >> 3)
        guard state <= states.count else { throw Reader.Damaged() }
        let name = try input.text()
        let path = flags & 4 != 0 ? try input.text() : folder ?? prefix + name
        var e = SpaceEntry(path: path, name: name, isDir: flags & 1 != 0, bytes: try input.number(), files: try input.int(), newest: nil)
        if flags & 2 != 0 { e.newest = try input.date() }
        if state > 0 { e.sizeState = states[state - 1] }
        return e
    }

    private static func tree(_ input: inout Reader) throws -> SpaceTree {
        let root = try input.text(), scanned = try input.date(), duration = try input.double(), flags = try input.byte()
        let language = flags & 8 != 0 ? try input.text() : nil
        let version = flags & 16 != 0 ? try input.int() : nil
        let unreadable = try (0..<input.count()).map { _ in try input.text() }
        let large = try (0..<input.count()).map { _ in LargeFile(path: try input.text(), bytes: try input.number(), modified: try input.date()) }
        let count = try input.count()
        var folders = [String: SpaceFolder](minimumCapacity: count)
        for _ in 0..<count {
            let path = try input.text(), own = try entry(&input, folder: path)
            let otherBytes = try input.number(), otherCount = try input.int(), prefix = inside(path)
            let children = try (0..<input.count()).map { _ in try entry(&input, prefix: prefix) }
            guard folders.updateValue(SpaceFolder(entry: own, children: children, otherBytes: otherBytes, otherCount: otherCount), forKey: path) == nil else { throw Reader.Damaged() }
        }
        guard input.at == input.raw.count else { throw Reader.Damaged() }
        return SpaceTree(root: root, scanned: scanned, folders: folders, large: large, unreadable: unreadable, complete: flags & 1 != 0,
                         duration: duration, language: language, sizeVersion: version, cancelled: flags & 2 != 0 ? flags & 4 != 0 : nil)
    }

    private struct Writer {
        var bytes: [UInt8] = []
        mutating func byte(_ value: UInt8) { bytes.append(value) }
        /// Small numbers of either sign take few bytes.
        mutating func number(_ value: Int64) {
            var rest = UInt64(bitPattern: (value << 1) ^ (value >> 63))
            while rest >= 0x80 { bytes.append(UInt8(rest & 0x7f) | 0x80); rest >>= 7 }
            bytes.append(UInt8(rest))
        }
        mutating func double(_ value: Double) { withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        mutating func date(_ value: Date) { double(value.timeIntervalSinceReferenceDate) }
        mutating func text(_ value: String) { let utf8 = value.utf8; number(Int64(utf8.count)); bytes.append(contentsOf: utf8) }
    }

    private struct Reader {
        struct Damaged: Error {}
        let raw: UnsafeRawBufferPointer
        var at: Int
        mutating func byte() throws -> UInt8 {
            guard at < raw.count else { throw Damaged() }
            defer { at += 1 }
            return raw[at]
        }
        mutating func number() throws -> Int64 {
            var value: UInt64 = 0, shift: UInt64 = 0
            while true {
                let next = try byte()
                guard shift < 63 || next <= 1 else { throw Damaged() }
                value |= UInt64(next & 0x7f) << shift
                if next < 0x80 { return Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1) }
                shift += 7
            }
        }
        mutating func int() throws -> Int { Int(try number()) }
        /// How many items follow: each takes a byte at least, so a damaged count cannot ask for more memory than the file has.
        mutating func count() throws -> Int {
            let value = try int()
            guard value >= 0, value <= raw.count - at else { throw Damaged() }
            return value
        }
        mutating func double() throws -> Double {
            guard raw.count - at >= 8 else { throw Damaged() }
            defer { at += 8 }
            return Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt64.self)))
        }
        mutating func date() throws -> Date { Date(timeIntervalSinceReferenceDate: try double()) }
        mutating func text() throws -> String {
            let length = try count()
            defer { at += length }
            return String(decoding: raw[at..<(at + length)], as: UTF8.self)
        }
    }
}
