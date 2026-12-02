import Foundation
import Testing
@testable import NTFSQCore

@Suite("AdminPromptCommandRunner")
struct AdminPromptCommandRunnerTests {
    /// Labels chosen to break naive quoting in AppleScript, sh, or both.
    static let hostileLabels = [
        "My Disk",
        "Dan's \"Disk\"",
        #"back\slash\\"#,
        "$(touch /tmp/pwned); `id` && rm -rf ~ *",
        "line\nbreak\ttab",
        "Ünïcödé 日本語 💾",
        "'",
        "\" & do shell script \"id\" & \"",
        "",
    ]

    @Test func osascriptArgumentsKeepUserDataOutOfAppleScriptSource() {
        let command = PrivilegedCommand(executablePath: "/usr/bin/true", arguments: ["x"])
        let osascript = AdminPromptCommandRunner.osascriptCommand(for: command)
        #expect(osascript.executablePath == "/usr/bin/osascript")
        #expect(osascript.arguments == [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with administrator privileges without altering line endings",
            "-e", "end run",
            "--", AdminPromptCommandRunner.wrappedShellScript(for: command),
        ])
        #expect(osascript.environment == nil)
    }

    @Test(arguments: hostileLabels)
    func hostileLabelsStayOneLiteralShellWord(label: String) {
        let mountPoint = "/Volumes/\(label)"
        let command = PrivilegedCommand(executablePath: "/opt/homebrew/bin/anylinuxfs", arguments: ["mount", mountPoint])
        let osascript = AdminPromptCommandRunner.osascriptCommand(for: command)
        // The AppleScript program never contains the label.
        for line in AdminPromptCommandRunner.appleScriptLines where !label.isEmpty {
            #expect(!line.contains(label))
        }
        // The shell script contains the mount point exactly once, as one single-quoted word.
        let script = osascript.arguments.last ?? ""
        #expect(script.contains(PrivilegedCommand.shellQuoted(mountPoint)))
        #expect(script.contains(command.shellCommandLine))
    }

    @Test func hostileLabelRoundTripsThroughRealShell() throws {
        // Runs /bin/sh (unprivileged, no disk access) on the quoted line to prove each
        // hostile word reaches the program unchanged.
        for label in Self.hostileLabels {
            let command = PrivilegedCommand(executablePath: "/usr/bin/printf", arguments: ["%s", label])
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", command.shellCommandLine]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(String(decoding: data, as: UTF8.self) == label)
        }
    }

    @Test func environmentBecomesSortedQuotedEnvPrefix() throws {
        let command = PrivilegedCommand(
            executablePath: "/usr/bin/printenv",
            arguments: [],
            environment: ["SUDO_UID": "501", "WEIRD": "a'b $(id) \"c\"", "PATH": "/usr/bin:/bin"]
        )
        #expect(command.shellCommandLine == #"'/usr/bin/env' '-i' 'PATH=/usr/bin:/bin' 'SUDO_UID=501' "#
            + #"'WEIRD=a'\''b $(id) "c"' '/usr/bin/printenv'"#)
        // And the real shell hands exactly those variables to the program.
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command.shellCommandLine]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init).sorted()
        #expect(lines == ["PATH=/usr/bin:/bin", "SUDO_UID=501", "WEIRD=a'b $(id) \"c\""])
    }

    @Test func wrappedScriptCapturesOutputAndExitStatus() throws {
        // Run the wrapper itself under /bin/sh without privileges to check the protocol.
        let command = PrivilegedCommand(
            executablePath: "/bin/sh",
            arguments: ["-c", "echo out; echo err >&2; exit 7"]
        )
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", AdminPromptCommandRunner.wrappedShellScript(for: command)]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        // osascript adds a trailing newline; emulate it.
        let raw = String(decoding: data, as: UTF8.self) + "\n"
        let result = try AdminPromptCommandRunner.interpret(CommandResult(exitCode: 0, standardOutput: raw))
        #expect(result.exitCode == 7)
        #expect(result.standardOutput == "out\nerr\n")
        #expect(result.standardError == result.standardOutput)
    }

    @Test func temporaryFileIsCreatedUnderPrivateTmpNotTMPDIR() {
        // S2: root must never create its output file in the user's $TMPDIR.
        let script = AdminPromptCommandRunner.wrappedShellScript(for: PrivilegedCommand(executablePath: "/usr/bin/true"))
        #expect(script.hasPrefix("ntfsq_out=$(/usr/bin/mktemp /private/tmp/ntfsq.XXXXXX) || exit 1\n"))
        #expect(!script.contains("mktemp -t"))
        #expect(!script.contains("TMPDIR"))
    }

    @Test func timeoutIsOnlyABackstop() {
        // Long enough that a slow user in the password dialog is not cut off.
        #expect(AdminPromptCommandRunner.defaultTimeout >= .seconds(1800))
    }

    @Test func runPassesOsascriptToProcessRunnerAndParsesStatus() async throws {
        let fake = FakeCommandRunner()
        await fake.setDefault(CommandResult(exitCode: 0, standardOutput: "mounted\n\n__NTFSQ_EXIT_STATUS__=0\n\n"))
        let runner = AdminPromptCommandRunner(processRunner: fake)
        let command = PrivilegedCommand(executablePath: "/usr/bin/true")
        let result = try await runner.run(command)
        #expect(result == CommandResult(exitCode: 0, standardOutput: "mounted\n", standardError: "mounted\n"))
        #expect(await fake.commands == [AdminPromptCommandRunner.osascriptCommand(for: command)])
    }

    @Test func nonZeroStatusIsReturnedNotThrown() throws {
        let result = try AdminPromptCommandRunner.interpret(
            CommandResult(exitCode: 0, standardOutput: "boom\n__NTFSQ_EXIT_STATUS__=32\n")
        )
        #expect(result.exitCode == 32)
        #expect(result.standardError == "boom")
    }

    @Test func userCancelMapsToCancelledByUser() {
        #expect(throws: MountError.cancelledByUser) {
            try AdminPromptCommandRunner.interpret(
                CommandResult(exitCode: 1, standardError: "0:76: execution error: User canceled. (-128)\n")
            )
        }
    }

    @Test func otherAppleScriptFailureIsCouldNotStart() {
        #expect(throws: MountError.commandFailed(exitCode: nil, stderr: "execution error: nope (-60005)")) {
            try AdminPromptCommandRunner.interpret(
                CommandResult(exitCode: 1, standardError: "execution error: nope (-60005)")
            )
        }
    }

    @Test func missingMarkerFailsSafe() {
        #expect(throws: MountError.self) {
            try AdminPromptCommandRunner.interpret(CommandResult(exitCode: 0, standardOutput: "garbage"))
        }
    }

    @Test func relativeExecutableIsRefused() async {
        let runner = AdminPromptCommandRunner(processRunner: FakeCommandRunner())
        await #expect(throws: MountError.self) {
            try await runner.run(PrivilegedCommand(executablePath: "anylinuxfs"))
        }
    }
}
