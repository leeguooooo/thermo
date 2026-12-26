import Darwin
import Foundation

enum TrafficEvent: Sendable {
    /// A sample and when it arrived, in uptime nanoseconds.
    case block(TrafficBlock, at: UInt64)
    /// The reader ended by itself or never answered.
    case failed
}

/// Where samples come from; tests use their own.
protocol TrafficSampling: AnyObject, Sendable {
    func start(_ receive: @escaping @Sendable (TrafficEvent) -> Void)
    func stop()
    /// Returns once every process it started has exited.
    func finish() async
}

/// One long-running `/usr/bin/nettop`, which needs no administrator rights.
///
/// Measured on macOS 27 (2-second samples): 0.06 s of CPU in 8 s, under 1% of one core, and about 4 MB.
/// Three things about nettop shape this code:
/// - It holds back piped output until 16 KB have collected (20 s and more), so its output is a pseudo-terminal.
/// - When its input closes it spins at over 100% CPU and never exits. If Thermo crashed, it would stay like that,
///   so a small shell holds it: the shell waits for a pipe only Thermo keeps open and ends nettop when that closes.
/// - Without `-t external` it also counts traffic that never leaves this Mac.
final class NettopSource: TrafficSampling, @unchecked Sendable {
    static let interval = 2
    static let script = """
        /usr/bin/nettop -P -L 0 -s \(interval) -x -n -t external -J bytes_in,bytes_out <&1 &
        child=$!
        exec >/dev/null
        read -r _
        kill "$child" 2>/dev/null
        wait "$child" 2>/dev/null
        """

    /// Everything below is confined to this queue.
    private let queue = DispatchQueue(label: "dev.thermo.network.traffic", qos: .utility)
    private let script: String
    private let firstAnswer: TimeInterval
    private var current: Run?
    private var running: [ObjectIdentifier: Run] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(script: String = NettopSource.script, firstAnswer: TimeInterval = 10) {
        self.script = script; self.firstAnswer = firstAnswer
    }

    func start(_ receive: @escaping @Sendable (TrafficEvent) -> Void) {
        queue.async { [self] in
            guard current == nil else { return }
            let run = Run(queue: queue, receive: receive)
            run.failed = { [weak self, weak run] in
                if let self, let run, self.current === run { self.current = nil }
            }
            guard run.launch(script, firstAnswer: firstAnswer, exited: { [weak self] in self?.exited($0) }) else { receive(.failed); return }
            current = run
            running[ObjectIdentifier(run)] = run
        }
    }

    func stop() {
        queue.async { [self] in current?.close(); current = nil }
    }

    func finish() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if running.isEmpty { continuation.resume() } else { waiting.append(continuation) }
            }
        }
    }

    private func exited(_ run: Run) {
        running[ObjectIdentifier(run)] = nil
        guard running.isEmpty else { return }
        let done = waiting
        waiting = []
        done.forEach { $0.resume() }
    }

    private final class Run: @unchecked Sendable {
        private let queue: DispatchQueue
        private let receive: @Sendable (TrafficEvent) -> Void
        private let process = Process()
        /// The shell ends nettop when this pipe closes, whether by `close()` or because Thermo is gone.
        private let lifeline = Pipe()
        private var reader: DispatchSourceRead?
        private var parser = NettopParser()
        private var quiet: DispatchWorkItem?
        private var deadline: DispatchWorkItem?
        private var closed = false
        var failed: () -> Void = {}

        init(queue: DispatchQueue, receive: @escaping @Sendable (TrafficEvent) -> Void) { self.queue = queue; self.receive = receive }

        func launch(_ script: String, firstAnswer: TimeInterval, exited: @escaping (Run) -> Void) -> Bool {
            var master: Int32 = -1, slave: Int32 = -1
            var raw = termios()
            cfmakeraw(&raw)
            guard openpty(&master, &slave, nil, &raw, nil) == 0 else { return false }
            for descriptor in [master, slave] { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
            _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
            process.standardInput = lifeline
            process.standardOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
            process.standardError = FileHandle.nullDevice
            // This can arrive before the reader sees the end of the output. Unless a stop was asked for, it is a failure too.
            process.terminationHandler = { [queue] _ in queue.async { self.fail(); exited(self) } }
            do { try process.run() } catch {
                process.terminationHandler = nil
                Darwin.close(slave); Darwin.close(master)
                return false
            }
            Darwin.close(slave)
            try? lifeline.fileHandleForReading.close()
            let reader = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
            reader.setEventHandler { [weak self] in self?.read(master) }
            reader.setCancelHandler { Darwin.close(master) }
            self.reader = reader
            reader.resume()
            let deadline = DispatchWorkItem { [weak self] in self?.fail() }
            self.deadline = deadline
            queue.asyncAfter(deadline: .now() + firstAnswer, execute: deadline)
            return true
        }

        private func read(_ descriptor: Int32) {
            guard !closed else { return }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EAGAIN || errno == EINTR { return }
            guard count > 0 else { fail(); return }
            for block in parser.feed(buffer.prefix(count)) { deliver(block) }
            // A sample arrives in one burst; the next header would only close it two seconds later.
            quiet?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, let block = self.parser.flush() else { return }
                self.deliver(block)
            }
            quiet = item
            queue.asyncAfter(deadline: .now() + 0.15, execute: item)
        }

        private func deliver(_ block: TrafficBlock) {
            // Only unreadable lines: the format is not one this parser knows.
            if block.rows.isEmpty, block.skipped > 0 { fail(); return }
            deadline?.cancel(); deadline = nil
            receive(.block(block, at: DispatchTime.now().uptimeNanoseconds))
        }

        private func fail() {
            guard !closed else { return }
            close()
            failed()
            receive(.failed)
        }

        func close() {
            guard !closed else { return }
            closed = true
            quiet?.cancel(); deadline?.cancel()
            reader?.cancel(); reader = nil
            try? lifeline.fileHandleForWriting.close()
        }
    }
}
