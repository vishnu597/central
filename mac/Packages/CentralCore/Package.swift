// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CentralCore", targets: ["CentralCore"])],
    targets: [
        .target(name: "CentralCore"),
        .testTarget(name: "CentralCoreTests", dependencies: ["CentralCore"]),
    ],
    swiftLanguageModes: [.v6]
)
