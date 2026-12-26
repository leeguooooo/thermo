import Foundation

// DDC/CI framing and timing follow MonitorControl (MIT, © 2017 MonitorControl contributors), Arm64DDC.swift and
// IntelDDC.swift. Reply checks are stricter: the operation, result and control code are all verified.

/// The monitor settings this page offers, by their VCP code.
enum DisplayControl: UInt8, CaseIterable, Sendable, Hashable {
    case brightness = 0x10, contrast = 0x12, volume = 0x62
}

/// One "Get/Set VCP feature" message. Pure bytes, so it can be tested without a monitor.
enum DDCPacket {
    /// 7-bit bus address of every DDC/CI display, and the sub-address messages are sent to.
    static let chip: UInt8 = 0x37
    static let host: UInt8 = 0x51
    static let replyLength = 11
    private static let displayWrite: UInt8 = 0x6E

    /// How the bus takes a message: Apple silicon passes the host address separately, Intel sends it as the first byte.
    enum Framing: Sendable { case appleSilicon, intel }

    enum Reply: Equatable, Sendable {
        case value(current: UInt16, max: UInt16)
        /// The monitor answered and says it does not have this control.
        case unsupported
        /// Nothing usable came back: noise, a null message, or an answer to another question.
        case invalid
    }

    static func checksum(_ bytes: some Sequence<UInt8>, seed: UInt8) -> UInt8 { bytes.reduce(seed, ^) }

    static func get(_ code: UInt8, framing: Framing) -> [UInt8] {
        let body: [UInt8] = [0x82, 0x01, code]
        switch framing {
        // Read requests leave the host address out of the checksum here; it is what monitors behind Apple's bridge accept.
        case .appleSilicon: return body + [checksum(body, seed: displayWrite)]
        case .intel: return [host] + body + [checksum([host] + body, seed: displayWrite)]
        }
    }

    static func set(_ code: UInt8, value: UInt16, framing: Framing) -> [UInt8] {
        let body: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]
        let sum = checksum([host] + body, seed: displayWrite)
        return framing == .intel ? [host] + body + [sum] : body + [sum]
    }

    static func parse(_ reply: [UInt8], code: UInt8) -> Reply {
        guard reply.count == replyLength, checksum(reply.dropLast(), seed: 0x50) == reply[10],
              reply[1] == 0x88, reply[2] == 0x02, reply[4] == code else { return .invalid }
        guard reply[3] == 0 else { return .unsupported }
        let max = UInt16(reply[6]) << 8 | UInt16(reply[7]), current = UInt16(reply[8]) << 8 | UInt16(reply[9])
        // A control without a range cannot be shown as a level.
        guard max > 0 else { return .unsupported }
        return .value(current: Swift.min(current, max), max: max)
    }

    static func fraction(current: UInt16, max: UInt16) -> Double { max == 0 ? 0 : Swift.min(1, Double(current) / Double(max)) }
    static func raw(_ fraction: Double, max: UInt16) -> UInt16 {
        guard fraction.isFinite else { return 0 }
        return UInt16((Swift.min(1, Swift.max(0, fraction)) * Double(max)).rounded())
    }
}

/// One monitor's bus. Calls block and must stay on the display queue.
protocol DDCTransport: AnyObject {
    var framing: DDCPacket.Framing { get }
    func write(_ packet: [UInt8]) -> Bool
    /// Sends a request and reads the reply.
    func exchange(_ request: [UInt8], replyLength: Int) -> [UInt8]?
}

/// Retries and pauses around a transport: monitors drop messages that arrive too close together.
struct DDCLink {
    let transport: any DDCTransport
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var attempts = 4

    func read(_ control: DisplayControl) -> DDCPacket.Reply {
        for attempt in 0..<attempts {
            pause(attempt == 0 ? 0.01 : 0.03)
            guard let bytes = transport.exchange(DDCPacket.get(control.rawValue, framing: transport.framing), replyLength: DDCPacket.replyLength) else { continue }
            let reply = DDCPacket.parse(bytes, code: control.rawValue)
            if reply != .invalid { return reply }
        }
        return .invalid
    }

    /// Two write cycles, as some monitors miss the first; true when the bus accepted at least one.
    func write(_ control: DisplayControl, raw: UInt16) -> Bool {
        let packet = DDCPacket.set(control.rawValue, value: raw, framing: transport.framing)
        for attempt in 0..<attempts {
            var sent = false
            for _ in 0..<2 {
                pause(0.01)
                if transport.write(packet) { sent = true }
            }
            if sent { return true }
            if attempt < attempts - 1 { pause(0.02) }
        }
        return false
    }
}

/// Keeps only the newest value per key and spaces sends, so dragging a slider cannot flood a monitor
/// (each write may also be stored in its memory). Keys go out in the order they were first changed.
struct WriteThrottle<Key: Hashable, Value> {
    enum Next { case send(Key, Value), wait(TimeInterval), idle }
    let interval: TimeInterval
    private var order: [Key] = []
    private var values: [Key: Value] = [:]
    private var lastSent: TimeInterval?

    init(interval: TimeInterval) { self.interval = interval }
    var isEmpty: Bool { order.isEmpty }

    mutating func offer(_ key: Key, _ value: Value) {
        if values.updateValue(value, forKey: key) == nil { order.append(key) }
    }
    mutating func next(now: TimeInterval) -> Next {
        guard let key = order.first else { return .idle }
        if let lastSent, now - lastSent < interval { return .wait(interval - (now - lastSent)) }
        order.removeFirst()
        lastSent = now
        return .send(key, values.removeValue(forKey: key)!)
    }
    mutating func removeAll() { order = []; values = [:] }
}
