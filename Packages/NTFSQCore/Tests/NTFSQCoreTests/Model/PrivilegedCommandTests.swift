import Foundation
import Testing
@testable import NTFSQCore

@Suite("PrivilegedCommand")
struct PrivilegedCommandTests {
    @Test func quotesEveryWord() {
        let command = PrivilegedCommand(executablePath: "/usr/sbin/diskutil", arguments: ["unmount", "disk4s1"])
        #expect(command.shellCommandLine == "'/usr/sbin/diskutil' 'unmount' 'disk4s1'")
    }

    @Test func keepsSpacesAndEmptyArguments() {
        let command = PrivilegedCommand(executablePath: "/bin/echo", arguments: ["/Volumes/My Disk", ""])
        #expect(command.shellCommandLine == "'/bin/echo' '/Volumes/My Disk' ''")
    }

    @Test func escapesEmbeddedSingleQuotes() {
        #expect(PrivilegedCommand.shellQuoted("Dan's Disk") == #"'Dan'\''s Disk'"#)
        #expect(PrivilegedCommand.shellQuoted("'") == #"''\'''"#)
    }

    @Test func neutralisesShellMetacharacters() {
        let quoted = PrivilegedCommand.shellQuoted("$(rm -rf /); `x` * ~ \\ \" \n")
        #expect(quoted == "'$(rm -rf /); `x` * ~ \\ \" \n'")
    }

    @Test func noArgumentsMeansJustTheExecutable() {
        #expect(PrivilegedCommand(executablePath: "/usr/bin/true").shellCommandLine == "'/usr/bin/true'")
    }

    @Test func codableRoundTrip() throws {
        let command = PrivilegedCommand(executablePath: "/a b/c", arguments: ["x", "", "y'z"])
        let decoded = try JSONDecoder().decode(PrivilegedCommand.self, from: JSONEncoder().encode(command))
        #expect(decoded == command)
    }
}

@Suite("CommandResult")
struct CommandResultTests {
    @Test func successIsExitCodeZero() {
        #expect(CommandResult(exitCode: 0).succeeded)
        #expect(!CommandResult(exitCode: 1, standardError: "nope").succeeded)
        #expect(CommandResult(exitCode: 0).standardOutput.isEmpty)
    }
}
