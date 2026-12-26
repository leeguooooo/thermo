import Foundation

/// One process line of `nettop -P -x -L`: bytes its open and past connections moved so far.
struct TrafficRow: Equatable, Sendable {
    var pid: Int32
    /// nettop cuts names to 15 characters.
    var name: String
    var bytesIn: UInt64
    var bytesOut: UInt64
}

/// One sample: the lines between two headers.
struct TrafficBlock: Equatable, Sendable {
    var rows: [TrafficRow] = []
    /// Lines that did not read as a process with two counters.
    var skipped = 0
}

/// Turns nettop's CSV into samples as the bytes arrive. Columns are found by the header's names, so an
/// extra column on another macOS version does not shift the counters.
struct NettopParser {
    private struct Columns { var count: Int; var name: Int; var bytesIn: Int; var bytesOut: Int }
    private static let longestLine = 65_536
    private var carry: [UInt8] = []
    private var dropping = false
    private var columns: Columns?
    private var current: TrafficBlock?

    /// Samples closed by the header that follows them.
    mutating func feed<Bytes: Sequence>(_ bytes: Bytes) -> [TrafficBlock] where Bytes.Element == UInt8 {
        var done: [TrafficBlock] = []
        for byte in bytes {
            guard byte == 0x0A else {
                if dropping { continue }
                carry.append(byte)
                if carry.count > Self.longestLine { carry = []; dropping = true }
                continue
            }
            if dropping { dropping = false; current?.skipped += 1; continue }
            if let block = line(String(decoding: carry, as: UTF8.self)) { done.append(block) }
            carry.removeAll(keepingCapacity: true)
        }
        return done
    }

    /// The sample read so far, once the output has gone quiet. Nil in the middle of a line.
    mutating func flush() -> TrafficBlock? {
        guard carry.isEmpty, !dropping, let block = current else { return nil }
        current = nil
        return block
    }

    private mutating func line(_ raw: String) -> TrafficBlock? {
        let text = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        guard !text.isEmpty else { return nil }
        let fields = text.split(separator: ",", omittingEmptySubsequences: false)
        if let bytesIn = fields.firstIndex(of: "bytes_in"), let bytesOut = fields.firstIndex(of: "bytes_out"),
           let name = fields.firstIndex(of: ""), name < min(bytesIn, bytesOut) {
            defer { columns = Columns(count: fields.count, name: name, bytesIn: bytesIn, bytesOut: bytesOut); current = TrafficBlock() }
            return current
        }
        guard columns != nil, current != nil else { return nil }
        if let row = row(fields) { current?.rows.append(row) } else { current?.skipped += 1 }
        return nil
    }

    private func row(_ fields: [Substring]) -> TrafficRow? {
        guard let columns else { return nil }
        // A program name may contain commas; everything after it is counted from the right.
        let extra = fields.count - columns.count
        guard extra >= 0, let bytesIn = Self.counter(fields[columns.bytesIn + extra]),
              let bytesOut = Self.counter(fields[columns.bytesOut + extra]) else { return nil }
        let label = fields[columns.name...(columns.name + extra)].joined(separator: ",")
        guard let dot = label.lastIndex(of: "."), let pid = Self.counter(label[label.index(after: dot)...]).flatMap(Int32.init(exactly:)),
              dot > label.startIndex else { return nil }
        return TrafficRow(pid: pid, name: String(label[..<dot]), bytesIn: bytesIn, bytesOut: bytesOut)
    }

    private static func counter(_ text: Substring) -> UInt64? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return UInt64(text)
    }
}
