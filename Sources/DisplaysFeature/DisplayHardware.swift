import CoreGraphics
import Foundation
import IOKit
import IOKit.graphics
import IOKit.i2c

struct DisplayIdentity: Equatable, Sendable, Identifiable {
    let id: CGDirectDisplayID
    var name: String
    let builtIn: Bool
}

struct DisplayReading: Equatable, Sendable {
    enum Problem: Equatable, Sendable {
        /// macOS offers no control channel to it: a virtual, AirPlay or USB-adapter display, or an unknown port.
        case noChannel
        /// The channel exists, but the monitor never answered.
        case silent
        /// It answers, but has none of the controls shown here.
        case noControls
        /// The built-in display refused brightness control.
        case builtInUnavailable
    }
    enum Method: Equatable, Sendable { case system, ddc }
    var method: Method = .ddc
    var levels: [DisplayControl: Double] = [:]
    var problem: Problem?
}

/// What the page needs from the display hardware. Every call blocks and runs on one serial queue.
protocol DisplayHardware: Sendable {
    func online() -> [DisplayIdentity]
    func read(_ display: DisplayIdentity) -> DisplayReading
    /// Only displays macOS itself dims; cheap enough to repeat, as the brightness keys change it too.
    func systemBrightness(_ id: CGDirectDisplayID) -> Double?
    func write(_ control: DisplayControl, fraction: Double, to id: CGDirectDisplayID) -> Bool
    /// Forgets open channels.
    func release()
}

final class MacDisplayHardware: DisplayHardware, @unchecked Sendable {
    // Touched only on the display queue.
    private var links: [CGDirectDisplayID: DDCLink] = [:]
    private var ranges: [CGDirectDisplayID: [DisplayControl: UInt16]] = [:]
    private var system = Set<CGDirectDisplayID>()

    func online() -> [DisplayIdentity] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        let list = ids.prefix(Int(count)).map { DisplayIdentity(id: $0, name: "", builtIn: CGDisplayIsBuiltin($0) != 0) }
        release()
        let external = list.filter { !$0.builtIn }.map(\.id)
        if !external.isEmpty { links = DDCChannels.open(external) }
        return list
    }

    func read(_ display: DisplayIdentity) -> DisplayReading {
        if let level = systemBrightness(display.id) {
            system.insert(display.id)
            return .init(method: .system, levels: [.brightness: level])
        }
        if display.builtIn { return .init(method: .system, problem: .builtInUnavailable) }
        guard let link = links[display.id] else { return .init(problem: .noChannel) }
        var reading = DisplayReading(), answered = false
        for control in DisplayControl.allCases {
            switch link.read(control) {
            case let .value(current, max):
                answered = true
                ranges[display.id, default: [:]][control] = max
                reading.levels[control] = DDCPacket.fraction(current: current, max: max)
            case .unsupported: answered = true
            case .invalid:
                // A monitor that ignores the first question would only make the page wait for the others.
                if !answered { return .init(problem: .silent) }
            }
        }
        if reading.levels.isEmpty { reading.problem = .noControls }
        return reading
    }

    func systemBrightness(_ id: CGDirectDisplayID) -> Double? { SystemBrightness.get(id) }

    func write(_ control: DisplayControl, fraction: Double, to id: CGDirectDisplayID) -> Bool {
        if control == .brightness, system.contains(id) { return SystemBrightness.set(id, fraction) }
        guard let link = links[id], let max = ranges[id]?[control] else { return false }
        return link.write(control, raw: DDCPacket.raw(fraction, max: max))
    }

    func release() { links = [:]; ranges = [:]; system = [] }
}

/// macOS keeps these functions out of its public headers. Each is looked up when first needed, and a
/// missing one reads as "not available" instead of stopping the app from opening.
enum PrivateSymbol {
    static func find<T>(_ library: String, _ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen(library, RTLD_LAZY), let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }
}

/// Brightness of displays macOS dims itself: the built-in one and Apple's own monitors.
enum SystemBrightness {
    private static let library = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    private typealias Can = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let canChange = PrivateSymbol.find(library, "DisplayServicesCanChangeBrightness", as: Can.self)
    private static let getter = PrivateSymbol.find(library, "DisplayServicesGetBrightness", as: Get.self)
    private static let setter = PrivateSymbol.find(library, "DisplayServicesSetBrightness", as: Set.self)

    static func get(_ id: CGDirectDisplayID) -> Double? {
        guard let canChange, let getter, setter != nil, canChange(id) else { return nil }
        var value: Float = -1
        guard getter(id, &value) == 0, value.isFinite, value >= 0 else { return nil }
        return Double(min(1, value))
    }
    static func set(_ id: CGDirectDisplayID, _ fraction: Double) -> Bool {
        guard let setter, fraction.isFinite else { return false }
        return setter(id, Float(min(1, max(0, fraction)))) == 0
    }
}

enum DDCChannels {
    static func open(_ displays: [CGDirectDisplayID]) -> [CGDirectDisplayID: DDCLink] {
        #if arch(arm64)
        return AppleSiliconDDC.open(displays)
        #else
        return displays.reduce(into: [:]) { result, id in
            if let transport = IntelDDC(display: id) { result[id] = DDCLink(transport: transport) }
        }
        #endif
    }
}

// MARK: - Apple silicon

/// What identifies a monitor on both sides: as a display, and as a port in the I/O registry.
struct DisplayFingerprint: Equatable, Sendable {
    var vendor = 0, product = 0, week = 0, year = 0, widthCM = 0, heightCM = 0, serial = 0
    var name = "", location = ""
}
struct DisplayPort: Equatable, Sendable {
    var edid = "", name = "", location = "", serial = 0
}

/// Pairs displays with ports, as MonitorControl (MIT) does: the strongest matches first, each side used once.
enum DisplayPortMatch {
    static func score(_ d: DisplayFingerprint, _ p: DisplayPort) -> Int {
        func hex(_ value: Int, _ digits: Int) -> String {
            let top = digits == 4 ? 0xFFFF : 0xFF, text = String(min(max(0, value), top), radix: 16, uppercase: true)
            return String(repeating: "0", count: digits - text.count) + text
        }
        let product = min(max(0, d.product), 0xFFFF), edid = Array(p.edid.uppercased())
        // Pieces of the port's EDID UUID: vendor, product (low byte first), week and year, size.
        let pieces = [(0, hex(d.vendor, 4)), (4, hex(product & 0xFF, 2) + hex(product >> 8, 2)),
                      (19, hex(d.week, 2) + hex(d.year - 1990, 2)), (30, hex(d.widthCM, 2) + hex(d.heightCM, 2))]
        var score = 0
        for (at, key) in pieces where key != "0000" && edid.count >= at + 4 && String(edid[at..<at + 4]) == key { score += 1 }
        if !p.location.isEmpty, p.location == d.location { score += 10 }
        if !p.name.isEmpty, p.name.lowercased() == d.name.lowercased() { score += 1 }
        if p.serial != 0, p.serial == d.serial { score += 1 }
        return score
    }

    /// Display index to port index. A display that matches nothing stays out: guessing could dim the wrong monitor.
    static func pair(_ displays: [DisplayFingerprint], _ ports: [DisplayPort]) -> [Int: Int] {
        var found: [(score: Int, display: Int, port: Int)] = []
        for (i, d) in displays.enumerated() {
            for (j, p) in ports.enumerated() {
                let s = score(d, p)
                if s > 0 { found.append((s, i, j)) }
            }
        }
        found.sort { ($1.score, $0.display, $0.port) < ($0.score, $1.display, $1.port) }
        var result: [Int: Int] = [:], used = Set<Int>()
        for item in found where result[item.display] == nil && !used.contains(item.port) {
            result[item.display] = item.port
            used.insert(item.port)
        }
        return result
    }
}

/// I2C through the display coprocessor.
final class AppleSiliconDDC: DDCTransport {
    private static let kit = "/System/Library/Frameworks/IOKit.framework/IOKit"
    private typealias Create = @convention(c) (UnsafeRawPointer?, io_service_t) -> UnsafeMutableRawPointer?
    private typealias Transfer = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias Info = @convention(c) (CGDirectDisplayID) -> UnsafeMutableRawPointer?
    private static let create = PrivateSymbol.find(kit, "IOAVServiceCreateWithService", as: Create.self)
    private static let reader = PrivateSymbol.find(kit, "IOAVServiceReadI2C", as: Transfer.self)
    private static let writer = PrivateSymbol.find(kit, "IOAVServiceWriteI2C", as: Transfer.self)
    private static let info = PrivateSymbol.find("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", "CoreDisplay_DisplayCreateInfoDictionary", as: Info.self)

    let framing = DDCPacket.Framing.appleSilicon
    private let service: AnyObject
    private init(service: AnyObject) { self.service = service }
    private var pointer: UnsafeMutableRawPointer { Unmanaged.passUnretained(service).toOpaque() }

    func write(_ packet: [UInt8]) -> Bool {
        guard let writer = Self.writer else { return false }
        var bytes = packet
        return writer(pointer, UInt32(DDCPacket.chip), UInt32(DDCPacket.host), &bytes, UInt32(bytes.count)) == kIOReturnSuccess
    }
    func exchange(_ request: [UInt8], replyLength: Int) -> [UInt8]? {
        guard let reader = Self.reader, write(request) else { return nil }
        Thread.sleep(forTimeInterval: 0.05)
        var reply = [UInt8](repeating: 0, count: replyLength)
        return reader(pointer, UInt32(DDCPacket.chip), 0, &reply, UInt32(replyLength)) == kIOReturnSuccess ? reply : nil
    }

    static func open(_ displays: [CGDirectDisplayID]) -> [CGDirectDisplayID: DDCLink] {
        guard create != nil, reader != nil, writer != nil else { return [:] }
        let ports = self.ports(), pairs = DisplayPortMatch.pair(displays.map(fingerprint), ports.map(\.port))
        return pairs.reduce(into: [:]) { $0[displays[$1.key]] = DDCLink(transport: AppleSiliconDDC(service: ports[$1.value].service)) }
    }

    private static func fingerprint(_ id: CGDirectDisplayID) -> DisplayFingerprint {
        guard let raw = info?(id), let d = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? [String: Any] else { return .init() }
        func int(_ key: String) -> Int { (d[key] as? NSNumber)?.intValue ?? 0 }
        let names = d["DisplayProductName"] as? [String: String]
        return .init(vendor: int(kDisplayVendorID), product: int(kDisplayProductID), week: int(kDisplayWeekOfManufacture),
                     year: int(kDisplayYearOfManufacture), widthCM: int(kDisplayHorizontalImageSize) / 10,
                     heightCM: int(kDisplayVerticalImageSize) / 10, serial: int(kDisplaySerialNumber),
                     name: names?["en_US"] ?? names?.first?.value ?? "", location: d[kIODisplayLocationKey] as? String ?? "")
    }

    /// The registry lists a framebuffer, then the bus that belongs to it.
    private static func ports() -> [(port: DisplayPort, service: AnyObject)] {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        var iterator = io_iterator_t()
        guard IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [(DisplayPort, AnyObject)] = [], port = DisplayPort()
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var buffer = [CChar](repeating: 0, count: MemoryLayout<io_name_t>.size)
            guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else { continue }
            let name = String(cString: buffer)
            if name.contains("AppleCLCD2") || name.contains("IOMobileFramebufferShim") {
                port = framebuffer(entry)
            } else if name == "DCPAVServiceProxy", property(entry, "Location") as? String == "External",
                      let raw = create?(nil, entry) {
                result.append((port, Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()))
            }
        }
        return result
    }
    private static func property(_ entry: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    private static func framebuffer(_ entry: io_service_t) -> DisplayPort {
        var port = DisplayPort()
        port.edid = property(entry, "EDID UUID") as? String ?? ""
        if let path = IORegistryEntryCopyPath(entry, kIOServicePlane)?.takeRetainedValue() { port.location = path as String }
        if let product = (property(entry, "DisplayAttributes") as? [String: Any])?["ProductAttributes"] as? [String: Any] {
            port.name = product["ProductName"] as? String ?? ""
            port.serial = (product["SerialNumber"] as? NSNumber)?.intValue ?? 0
        }
        return port
    }
}

// MARK: - Intel

/// I2C through the graphics driver's framebuffer.
final class IntelDDC: DDCTransport {
    private typealias ServiceForDisplay = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<io_service_t>) -> Void
    private static let serviceForDisplay = PrivateSymbol.find("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", "CGSServiceForDisplayNumber", as: ServiceForDisplay.self)

    let framing = DDCPacket.Framing.intel
    private let framebuffer: io_service_t
    private let replyType: IOOptionBits

    init?(display: CGDirectDisplayID) {
        guard let type = Self.replyType(), let port = Self.framebuffer(display) else { return nil }
        framebuffer = port; replyType = type
    }
    deinit { IOObjectRelease(framebuffer) }

    func write(_ packet: [UInt8]) -> Bool { send(packet, replyLength: 0) != nil }
    func exchange(_ request: [UInt8], replyLength: Int) -> [UInt8]? { send(request, replyLength: replyLength) }

    private func send(_ packet: [UInt8], replyLength: Int) -> [UInt8]? {
        var packet = packet, reply = [UInt8](repeating: 0, count: max(1, replyLength))
        let ok = packet.withUnsafeMutableBufferPointer { out in
            reply.withUnsafeMutableBufferPointer { back in
                var request = IOI2CRequest()
                request.commFlags = 0
                request.sendAddress = 0x6E
                request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                request.sendBuffer = vm_address_t(bitPattern: out.baseAddress)
                request.sendBytes = UInt32(out.count)
                request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
                if replyLength > 0 {
                    request.minReplyDelay = 10
                    request.replyAddress = 0x6F
                    request.replySubAddress = DDCPacket.host
                    request.replyTransactionType = replyType
                    request.replyBuffer = vm_address_t(bitPattern: back.baseAddress)
                    request.replyBytes = UInt32(replyLength)
                }
                return transact(&request)
            }
        }
        return ok ? Array(reply.prefix(replyLength)) : nil
    }

    private func transact(_ request: inout IOI2CRequest) -> Bool {
        var buses: IOItemCount = 0
        guard IOFBGetI2CInterfaceCount(framebuffer, &buses) == KERN_SUCCESS else { return false }
        for bus in 0..<buses {
            var interface = io_service_t()
            guard IOFBCopyI2CInterfaceForBus(framebuffer, IOOptionBits(bus), &interface) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(interface) }
            var connection: IOI2CConnectRef?
            guard IOI2CInterfaceOpen(interface, 0, &connection) == KERN_SUCCESS, let connection else { continue }
            defer { IOI2CInterfaceClose(connection, 0) }
            if IOI2CSendRequest(connection, 0, &request) == KERN_SUCCESS, request.result == KERN_SUCCESS { return true }
        }
        return false
    }

    private static func replyType() -> IOOptionBits? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching("IOFramebufferI2CInterface"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let types = (IORegistryEntryCreateCFProperty(service, kIOI2CTransactionTypesKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint64Value else { continue }
            for type in [kIOI2CDDCciReplyTransactionType, kIOI2CSimpleTransactionType] where types & (1 << UInt64(type)) != 0 {
                return IOOptionBits(type)
            }
        }
        return nil
    }

    private static func framebuffer(_ display: CGDirectDisplayID) -> io_service_t? {
        var service: io_service_t = 0
        serviceForDisplay?(display, &service)
        if service != 0 { IOObjectRetain(service); return service }
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOFramebuffer"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var matches: [io_service_t] = []
        while case let port = IOIteratorNext(iterator), port != 0 {
            let info = IODisplayCreateInfoDictionary(port, IOOptionBits(kIODisplayOnlyPreferredName)).takeRetainedValue() as NSDictionary
            func number(_ key: String) -> UInt32 { (info[key] as? NSNumber)?.uint32Value ?? 0 }
            var buses: IOItemCount = 0
            if number(kDisplayVendorID) == CGDisplayVendorNumber(display), number(kDisplayProductID) == CGDisplayModelNumber(display),
               number(kDisplaySerialNumber) == CGDisplaySerialNumber(display),
               IOFBGetI2CInterfaceCount(port, &buses) == KERN_SUCCESS, buses > 0 { matches.append(port) } else { IOObjectRelease(port) }
        }
        // Two identical monitors without serial numbers cannot be told apart here; controlling neither beats controlling the wrong one.
        guard matches.count == 1 else { matches.forEach { IOObjectRelease($0) }; return nil }
        return matches[0]
    }
}
