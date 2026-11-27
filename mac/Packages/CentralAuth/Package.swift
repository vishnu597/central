// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralAuth",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CentralAuth", targets: ["CentralAuth"])],
    dependencies: [.package(path: "../CentralCore")],
    targets: [
        .target(name: "CentralAuth", dependencies: ["CentralCore"]),
        .testTarget(name: "CentralAuthTests", dependencies: ["CentralAuth"], resources: [.copy("Fixtures")])
    ],
    swiftLanguageModes: [.v6]
)
