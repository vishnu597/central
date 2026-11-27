// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralSync",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CentralSync", targets: ["CentralSync"]),
        // Fakes (scripted provider, manual clock, crash-injecting persistence) for
        // tests in this and other packages, and for SwiftUI previews.
        .library(name: "CentralSyncTesting", targets: ["CentralSyncTesting"]),
    ],
    dependencies: [.package(path: "../CentralCore")],
    targets: [
        .target(
            name: "CentralSync",
            dependencies: ["CentralCore"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "CentralSyncTesting",
            dependencies: ["CentralSync"]
        ),
        .testTarget(
            name: "CentralSyncTests",
            dependencies: ["CentralSync", "CentralSyncTesting"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
