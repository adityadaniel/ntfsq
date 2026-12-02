import Foundation

/// Runs an unprivileged external tool (for example `/usr/sbin/diskutil` or
/// `anylinuxfs status`) as the current user and waits for it to exit.
///
/// Every external command the mount service needs goes through this protocol or
/// through `PrivilegedCommandRunning`, so unit tests substitute fakes and never touch
/// real disks.
public protocol CommandRunning: Sendable {
    /// Runs `command` once and waits for it to exit, or kills it after `timeout`.
    ///
    /// A command that runs and exits non-zero is **not** an error: the result is
    /// returned. A command killed by the timeout is returned with exit code
    /// `ProcessCommandRunner.timedOutExitCode`.
    ///
    /// - Throws: `MountError.commandFailed(exitCode: nil, …)` if the executable path is
    ///   not absolute or the process could not be started. Nothing else.
    func run(_ command: PrivilegedCommand, timeout: Duration) async throws(MountError) -> CommandResult
}

/// `CommandRunning` backed by Foundation's `Process`.
///
/// Executables must be absolute paths: a GUI app's `PATH` is minimal and is never
/// searched. The child inherits this process's environment unless
/// `PrivilegedCommand.environment` is set, in which case exactly those variables are
/// passed.
///
/// Bounded: a child still running at the timeout gets SIGTERM, and SIGKILL after
/// `killGracePeriod`. Output is read as it arrives; once the child has exited, the
/// pipes are drained for at most `drainGracePeriod`, so a grandchild that keeps the
/// pipe open cannot block the caller (or the per-disk lock it holds).
public struct ProcessCommandRunner: CommandRunning {
    /// Exit code reported when the command was killed because it exceeded its timeout.
    /// Matches the conventional `timeout(1)` status.
    public static let timedOutExitCode: Int32 = 124

    let killGracePeriod: Duration
    let drainGracePeriod: Duration

    public init(killGracePeriod: Duration = .seconds(5), drainGracePeriod: Duration = .seconds(2)) {
        self.killGracePeriod = killGracePeriod
        self.drainGracePeriod = drainGracePeriod
    }

    public func run(_ command: PrivilegedCommand, timeout: Duration) async throws(MountError) -> CommandResult {
        guard command.executablePath.hasPrefix("/") else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "Refusing to run “\(command.executablePath)”: the path is not absolute."
            )
        }

        let process = Process()
        process.executableURL = URL(filePath: command.executablePath)
        process.arguments = command.arguments
        if let environment = command.environment {
            process.environment = environment
        }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        let box = ProcessBox(process)
        let exited = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in
            exited.continuation.yield()
            exited.continuation.finish()
        }

        // Read both pipes as data arrives so a chatty child never blocks on a full pipe.
        let outCollector = PipeCollector(stdout.fileHandleForReading)
        let errCollector = PipeCollector(stderr.fileHandleForReading)

        do {
            try process.run()
        } catch {
            outCollector.stop()
            errCollector.stop()
            throw .commandFailed(exitCode: nil, stderr: "Could not start \(command.executablePath): \(error.localizedDescription)")
        }

        let timedOut = TimeoutFlag()
        let killGracePeriod = killGracePeriod
        let watchdog = Task.detached {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, box.process.isRunning else { return }
            timedOut.set()
            box.process.terminate()
            // A child that ignores SIGTERM is killed.
            try? await Task.sleep(for: killGracePeriod)
            guard !Task.isCancelled, box.process.isRunning else { return }
            kill(box.process.processIdentifier, SIGKILL)
        }

        for await _ in exited.stream {}
        watchdog.cancel()

        let outData = await outCollector.collect(within: drainGracePeriod)
        let errData = await errCollector.collect(within: drainGracePeriod)
        let exitCode = timedOut.isSet ? Self.timedOutExitCode : box.process.terminationStatus
        var errorText = String(decoding: errData, as: UTF8.self)
        if timedOut.isSet {
            errorText += (errorText.isEmpty ? "" : "\n")
                + "\(command.executablePath) did not finish within \(timeout) and was stopped."
        }
        return CommandResult(
            exitCode: exitCode,
            standardOutput: String(decoding: outData, as: UTF8.self),
            standardError: errorText
        )
    }
}

/// `Process` is not `Sendable`; it is only touched for `isRunning`, `terminate()` and
/// `terminationStatus`, which Foundation documents as thread-safe after launch.
private final class ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

/// Accumulates one pipe's output through `readabilityHandler` (never a blocking read),
/// so the caller decides how long to wait for end-of-file.
private final class PipeCollector: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var data = Data()
    private var finished = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(_ handle: FileHandle) {
        self.handle = handle
        handle.readabilityHandler = { [weak self] handle in
            self?.receive(handle.availableData)
        }
    }

    /// Waits for end-of-file, but no longer than `grace`, then stops reading and
    /// returns everything received.
    func collect(within grace: Duration) async -> Data {
        let timer = Task.detached { [weak self] in
            try? await Task.sleep(for: grace)
            self?.finish()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyFinished: Bool = lock.withLock {
                if finished { return true }
                waiter = continuation
                return false
            }
            if alreadyFinished { continuation.resume() }
        }
        timer.cancel()
        stop()
        return lock.withLock { data }
    }

    /// Stops reading.
    func stop() {
        handle.readabilityHandler = nil
        finish()
    }

    private func receive(_ chunk: Data) {
        if chunk.isEmpty {
            handle.readabilityHandler = nil
            finish()
        } else {
            lock.withLock { data.append(chunk) }
        }
    }

    private func finish() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            finished = true
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume()
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
