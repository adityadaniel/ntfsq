import Foundation

/// `PrivilegedCommandRunning` that runs a command as root through the standard macOS
/// administrator password dialog: `/usr/bin/osascript` running
/// `do shell script … with administrator privileges`.
///
/// Quoting: the AppleScript layer never sees the command as source text. The shell
/// command line is handed to `osascript` as a separate argv element and read with
/// `on run argv`, so no AppleScript string escaping is involved and a hostile volume
/// label cannot break out of an AppleScript literal. The shell layer is handled by
/// `PrivilegedCommand.shellCommandLine`, which single-quotes every word.
///
/// Output: `do shell script` only reports stderr when the script fails, and it waits for
/// every holder of its output pipe to close it. The wrapper therefore sends the
/// command's stdout and stderr to a private temporary file (so a process the command
/// leaves running in the background cannot hold the pipe open), always exits 0, and
/// prints the file followed by a marker line carrying the real exit status. The
/// returned `CommandResult` carries the combined output in both `standardOutput` and
/// `standardError`.
public struct AdminPromptCommandRunner: PrivilegedCommandRunning {
    /// Marker that precedes the command's exit status on the last output line.
    static let exitMarker = "__NTFSQ_EXIT_STATUS__="

    /// AppleScript error number for "User canceled."
    static let userCancelledErrorNumber = -128

    private let processRunner: any CommandRunning
    private let timeout: Duration

    /// Default for `timeout`. It cannot exclude the time spent in the password dialog:
    /// the dialog runs inside `osascript`, and nothing tells NTFSQ when the root
    /// command starts. The limit is therefore only a backstop so a hung run cannot hold
    /// the per-disk lock forever, and it is long so a slow user is not cut off. A run
    /// that hits it is "outcome unknown" to the caller (killing `osascript` does not
    /// stop a root command that already started), never "failed".
    public static let defaultTimeout: Duration = .seconds(1800)

    /// - Parameters:
    ///   - processRunner: launches `/usr/bin/osascript`; tests pass a fake.
    ///   - timeout: upper bound for the whole operation, including the time the user
    ///     spends in the password dialog. See `defaultTimeout`.
    public init(processRunner: any CommandRunning = ProcessCommandRunner(), timeout: Duration = AdminPromptCommandRunner.defaultTimeout) {
        self.processRunner = processRunner
        self.timeout = timeout
    }

    public func run(_ command: PrivilegedCommand) async throws(MountError) -> CommandResult {
        guard command.executablePath.hasPrefix("/") else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "Refusing to run “\(command.executablePath)”: the path is not absolute."
            )
        }
        let osascript = Self.osascriptCommand(for: command)
        let result = try await processRunner.run(osascript, timeout: timeout)
        return try Self.interpret(result)
    }

    // MARK: - Pure string building and parsing (unit-tested)

    /// Template for the root-side temporary file. An explicit path under the sticky,
    /// root-owned `/private/tmp`, never `$TMPDIR`, which may be a directory the user
    /// (and so any process running as the user) can write to.
    static let temporaryFileTemplate = "/private/tmp/ntfsq.XXXXXX"

    /// The `sh` script run as root: the quoted command with output captured to a
    /// private temporary file, followed by the exit marker.
    static func wrappedShellScript(for command: PrivilegedCommand) -> String {
        [
            "ntfsq_out=$(/usr/bin/mktemp \(temporaryFileTemplate)) || exit 1",
            "\(command.shellCommandLine) </dev/null >\"$ntfsq_out\" 2>&1",
            "ntfsq_rc=$?",
            "/bin/cat \"$ntfsq_out\"",
            "/bin/rm -f \"$ntfsq_out\"",
            "/usr/bin/printf '\\n\(exitMarker)%d\\n' \"$ntfsq_rc\"",
            "exit 0",
        ].joined(separator: "\n")
    }

    /// The AppleScript program. It contains no user data: the shell script arrives as
    /// `item 1 of argv`.
    static let appleScriptLines = [
        "on run argv",
        "do shell script (item 1 of argv) with administrator privileges without altering line endings",
        "end run",
    ]

    /// The full `osascript` invocation. The environment is left unset so `osascript`
    /// inherits the app's; the privileged command sets its own via `/usr/bin/env -i`.
    static func osascriptCommand(for command: PrivilegedCommand) -> PrivilegedCommand {
        var arguments: [String] = []
        for line in appleScriptLines {
            arguments += ["-e", line]
        }
        arguments += ["--", wrappedShellScript(for: command)]
        return PrivilegedCommand(executablePath: "/usr/bin/osascript", arguments: arguments)
    }

    /// Turns the `osascript` result into the privileged command's result.
    static func interpret(_ result: CommandResult) throws(MountError) -> CommandResult {
        guard result.succeeded else {
            let message = result.standardError
            if message.contains("(\(userCancelledErrorNumber))") || message.localizedCaseInsensitiveContains("User canceled") {
                throw .cancelledByUser
            }
            throw .commandFailed(exitCode: nil, stderr: message)
        }
        var output = result.standardOutput
        // osascript appends one newline after the script's result.
        if output.hasSuffix("\n") { output.removeLast() }
        guard let markerRange = output.range(of: exitMarker, options: .backwards) else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "The administrator command returned no exit status. Output: \(output)"
            )
        }
        let statusText = output[markerRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let status = Int32(statusText) else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "The administrator command returned an unreadable exit status “\(statusText)”."
            )
        }
        var body = String(output[..<markerRange.lowerBound])
        // Remove the newline the wrapper prints before the marker.
        if body.hasSuffix("\n") { body.removeLast() }
        return CommandResult(exitCode: status, standardOutput: body, standardError: body)
    }
}
