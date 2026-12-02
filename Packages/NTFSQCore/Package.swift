// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NTFSQCore",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "NTFSQCore", targets: ["NTFSQCore"]),
        // Terminal front end on the same real services as the app, for end-to-end tests.
        .executable(name: "ntfsq-cli", targets: ["ntfsq-cli"]),
    ],
    targets: [
        // Swift 6 language mode implies complete strict concurrency checking.
        .target(name: "NTFSQCore"),
        .executableTarget(
            name: "ntfsq-cli",
            dependencies: ["NTFSQCore"]
        ),
        .testTarget(
            name: "NTFSQCoreTests",
            dependencies: ["NTFSQCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
