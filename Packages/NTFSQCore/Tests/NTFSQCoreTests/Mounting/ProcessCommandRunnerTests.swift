import Foundation
import Testing
@testable import NTFSQCore

/// Runs real, harmless child processes (`/bin/sh`, `sleep`, `echo`) without privileges
/// and without touching any disk.
@Suite("ProcessCommandRunner")
struct ProcessCommandRunnerTests {
    let runner = ProcessCommandRunner(killGracePeriod: .milliseconds(300), drainGracePeriod: .milliseconds(300))

    @Test func capturesOutputAndExitCode() async throws {
        let result = try await runner.run(
            PrivilegedCommand(executablePath: "/bin/sh", arguments: ["-c", "echo out; echo err >&2; exit 3"]),
            timeout: .seconds(10)
        )
        #expect(result.exitCode == 3)
        #expect(result.standardOutput == "out\n")
        #expect(result.standardError == "err\n")
    }

    @Test func largeOutputIsNotTruncated() async throws {
        // More than a pipe buffer, so the child blocks unless the reader keeps up.
        let result = try await runner.run(
            PrivilegedCommand(executablePath: "/bin/sh", arguments: ["-c", "i=0; while [ $i -lt 20000 ]; do echo 0123456789; i=$((i+1)); done"]),
            timeout: .seconds(20)
        )
        #expect(result.succeeded)
        #expect(result.standardOutput.count == 20000 * 11)
    }

    @Test func childIgnoringSIGTERMIsKilled() async throws {
        let start = ContinuousClock.now
        let result = try await runner.run(
            PrivilegedCommand(executablePath: "/bin/sh", arguments: ["-c", "trap '' TERM; while :; do sleep 0.1; done"]),
            timeout: .milliseconds(300)
        )
        let elapsed = ContinuousClock.now - start
        #expect(result.exitCode == ProcessCommandRunner.timedOutExitCode)
        #expect(result.standardError.contains("did not finish"))
        #expect(elapsed < .seconds(5))
    }

    @Test func grandchildHoldingThePipeDoesNotBlock() async throws {
        let start = ContinuousClock.now
        let result = try await runner.run(
            PrivilegedCommand(executablePath: "/bin/sh", arguments: ["-c", "sleep 4 & echo done"]),
            timeout: .seconds(10)
        )
        let elapsed = ContinuousClock.now - start
        #expect(result.succeeded)
        #expect(result.standardOutput == "done\n")
        #expect(elapsed < .seconds(3))
    }

    @Test func relativePathIsRefused() async {
        await #expect(throws: MountError.self) {
            try await runner.run(PrivilegedCommand(executablePath: "sh"), timeout: .seconds(1))
        }
    }
}
