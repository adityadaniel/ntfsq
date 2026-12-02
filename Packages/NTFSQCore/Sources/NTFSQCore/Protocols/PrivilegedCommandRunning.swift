/// Runs commands as root. The only component allowed to execute privileged commands;
/// everything else builds `PrivilegedCommand` values and hands them here, so tests
/// substitute a fake that records commands and returns canned results.
public protocol PrivilegedCommandRunning: Sendable {
    /// Runs `command` once as root and waits for it to exit. May show the system
    /// administrator-password prompt.
    ///
    /// A command that runs and exits non-zero is **not** an error: the result is
    /// returned with its exit code, stdout and stderr, and the caller decides what the
    /// exit code means.
    ///
    /// - Throws: `MountError.cancelledByUser` if the user cancels or dismisses the
    ///   password prompt (the command did not run). `MountError.commandFailed` with a
    ///   `nil` exit code when no exit status came back: the command could not be
    ///   started, **or** the run timed out or was killed after it may have started.
    ///   Callers must treat that case as "outcome unknown". Nothing else.
    func run(_ command: PrivilegedCommand) async throws(MountError) -> CommandResult
}
