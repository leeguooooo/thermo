import AgentCore
import Foundation
import ThermoL10n

/// A shortcut the user made in Apple's Shortcuts app. The list lives in memory while the search panel is up.
struct AppleShortcut: Equatable, Sendable {
    let name: String
    /// Names need not be unique; the identifier is.
    let identifier: String?

    private static let tool = "/usr/bin/shortcuts"

    /// Runs Apple's command line tool; call off the main thread. No shortcuts and no tool look the same: an empty list.
    static func list() -> [AppleShortcut] {
        let result = CommandRunner.run(tool, arguments: ["list", "--show-identifiers"], timeout: 5)
        guard result.status == 0, !result.timedOut, !result.truncated else { return [] }
        return parse(result.output)
    }
    /// One "Name (IDENTIFIER)" a line. A name may itself end in brackets.
    static func parse(_ output: String) -> [AppleShortcut] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            if line.last == ")", let open = line.lastIndex(of: "("), UUID(uuidString: String(line[line.index(after: open)...].dropLast())) != nil {
                let name = line[..<open].trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : .init(name: name, identifier: String(line[line.index(after: open)...].dropLast()))
            }
            let name = line.trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : .init(name: name, identifier: nil)
        }
    }

    /// A shortcut may take minutes or ask questions, so this only waits long enough to notice one that cannot start.
    func run(tool: String = AppleShortcut.tool, patience: TimeInterval = 2) throws {
        let process = Process(), finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: tool); process.arguments = ["run", identifier ?? name]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + patience) == .success, process.terminationStatus != 0 { throw SearchCommand.Failure.shortcut(name) }
    }

    static func matches(_ query: String, in shortcuts: [AppleShortcut], limit: Int = 3) -> [SearchCommand] {
        var exact: [SearchCommand] = [], begun: [SearchCommand] = []
        for command in shortcuts.map(SearchCommand.shortcut) {
            switch command.fit(query) {
            case .exact?: exact.append(command)
            case .prefix?: begun.append(command)
            case nil: break
            }
        }
        return Array((exact + begun).prefix(limit))
    }
}

extension SearchCommand {
    static func shortcut(_ shortcut: AppleShortcut) -> SearchCommand {
        .init(id: "shortcut." + (shortcut.identifier ?? shortcut.name), title: shortcut.name, symbol: "square.stack.3d.up", action: .shortcut(shortcut), words: [])
    }
}
