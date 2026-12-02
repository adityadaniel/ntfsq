/// A parsed `ntfsq-cli` invocation. Parsing is pure: it never touches a service, so a
/// usage error exits before anything is queried.
enum Command: Equatable {
    case help
    case status
    case list(json: Bool)
    case mounts
    case enable(bsdName: String)
    case readOnly(bsdName: String)
    case eject(bsdName: String)
    case watch

    struct UsageError: Error {
        let message: String
    }

    static let usage = """
        Usage: ntfsq-cli <command> [arguments]

        Read-only commands:
          status              Show whether the NTFS driver (anylinuxfs) is ready, and how to
                              install anything that is missing. Exits 1 when something is missing.
          list [--json]       List NTFS volumes with their access and mount point. "held" means
                              anylinuxfs still has the disk (finishing writes, or a mount NTFSQ
                              cannot tie to this connection): do not unplug it.
          mounts              Print the raw kernel mount table (every mounted file system).
          watch               Print every NTFS volume snapshot as it arrives. Stop with Control-C.

        Commands that change a disk (they may ask for your administrator password):
          enable <disk>       Make an NTFS volume writable, for example: ntfsq-cli enable disk4s1
          readonly <disk>     Unmount NTFSQ's writable mount and let macOS mount it read-only.
          eject <disk>        Unmount every volume on the disk and eject it.

          help                Show this text.

        <disk> is a BSD name as shown by `ntfsq-cli list` (disk4s1 or /dev/disk4s1).
        Exit status: 0 success, 1 operation failed, 2 usage error.
        """

    init(arguments: [String]) throws(UsageError) {
        guard let name = arguments.first else {
            throw UsageError(message: "missing command")
        }
        let rest = Array(arguments.dropFirst())
        switch name {
        case "help", "-h", "--help":
            try Self.expectNoArguments(rest, for: name)
            self = .help
        case "status":
            try Self.expectNoArguments(rest, for: name)
            self = .status
        case "list":
            if rest.isEmpty {
                self = .list(json: false)
            } else if rest == ["--json"] {
                self = .list(json: true)
            } else {
                throw UsageError(message: "list accepts only --json, got: \(rest.joined(separator: " "))")
            }
        case "mounts":
            try Self.expectNoArguments(rest, for: name)
            self = .mounts
        case "watch":
            try Self.expectNoArguments(rest, for: name)
            self = .watch
        case "enable":
            self = .enable(bsdName: try Self.diskArgument(rest, for: name))
        case "readonly":
            self = .readOnly(bsdName: try Self.diskArgument(rest, for: name))
        case "eject":
            self = .eject(bsdName: try Self.diskArgument(rest, for: name))
        default:
            throw UsageError(message: "unknown command “\(name)”")
        }
    }

    private static func expectNoArguments(_ rest: [String], for command: String) throws(UsageError) {
        guard rest.isEmpty else {
            throw UsageError(message: "\(command) takes no arguments, got: \(rest.joined(separator: " "))")
        }
    }

    /// Exactly one BSD name, with an optional `/dev/` prefix removed. Whether it names
    /// an NTFS volume is checked later against the monitor, never assumed.
    private static func diskArgument(_ rest: [String], for command: String) throws(UsageError) -> String {
        guard rest.count == 1 else {
            throw UsageError(message: "\(command) needs exactly one disk, for example: ntfsq-cli \(command) disk4s1")
        }
        var name = Substring(rest[0])
        if name.hasPrefix("/dev/") { name = name.dropFirst("/dev/".count) }
        let isPlausible = name.hasPrefix("disk") && name.count > 4
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        guard isPlausible else {
            throw UsageError(message: "“\(rest[0])” is not a disk name such as disk4s1")
        }
        return String(name)
    }
}
