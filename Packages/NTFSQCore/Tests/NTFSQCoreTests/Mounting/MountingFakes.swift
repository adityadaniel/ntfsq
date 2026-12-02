import Foundation
@testable import NTFSQCore

/// A scripted response: commands whose argv starts with `prefix` (executable first)
/// consume the next queued outcome; the last outcome repeats once the queue is down to it.
struct ScriptedOutcome: Sendable {
    var prefix: [String]
    var outcomes: [Result<CommandResult, MountError>]
}

/// Shared engine for both fake runners.
actor CommandScript {
    private(set) var commands: [PrivilegedCommand] = []
    private var scripts: [ScriptedOutcome] = []
    private var defaultResult = CommandResult(exitCode: 0)
    /// Runs after a matching command is recorded, before the outcome is returned.
    private var hooks: [(prefix: [String], action: @Sendable () async -> Void)] = []

    func on(_ prefix: [String], _ outcomes: [Result<CommandResult, MountError>]) {
        scripts.append(ScriptedOutcome(prefix: prefix, outcomes: outcomes))
    }

    func setDefault(_ result: CommandResult) { defaultResult = result }

    func onRun(_ prefix: [String], _ action: @escaping @Sendable () async -> Void) {
        hooks.append((prefix, action))
    }

    func handle(_ command: PrivilegedCommand) async -> Result<CommandResult, MountError> {
        commands.append(command)
        let argv = [command.executablePath] + command.arguments
        for hook in hooks where argv.starts(with: hook.prefix) {
            await hook.action()
        }
        // Most specific (longest) prefix wins.
        let index = scripts.indices
            .filter { argv.starts(with: scripts[$0].prefix) }
            .max { scripts[$0].prefix.count < scripts[$1].prefix.count }
        guard let index else { return .success(defaultResult) }
        let outcome = scripts[index].outcomes.first ?? .success(defaultResult)
        if scripts[index].outcomes.count > 1 { scripts[index].outcomes.removeFirst() }
        return outcome
    }

    func argvs() -> [[String]] { commands.map { [$0.executablePath] + $0.arguments } }
}

final class FakeCommandRunner: CommandRunning {
    let script = CommandScript()

    func run(_ command: PrivilegedCommand, timeout: Duration) async throws(MountError) -> CommandResult {
        try await script.handle(command).get()
    }

    var commands: [PrivilegedCommand] { get async { await script.commands } }
    func setDefault(_ result: CommandResult) async { await script.setDefault(result) }
}

final class FakePrivilegedRunner: PrivilegedCommandRunning {
    let script = CommandScript()

    func run(_ command: PrivilegedCommand) async throws(MountError) -> CommandResult {
        try await script.handle(command).get()
    }

    var commands: [PrivilegedCommand] { get async { await script.commands } }
}

/// Mount table whose rows tests change while the service runs.
final class FakeMountTable: MountTableReading, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [MountTableEntry]

    init(_ rows: [MountTableEntry] = []) { self.rows = rows }

    func entries() -> [MountTableEntry] { lock.withLock { rows } }
    func set(_ newRows: [MountTableEntry]) { lock.withLock { rows = newRows } }
}
