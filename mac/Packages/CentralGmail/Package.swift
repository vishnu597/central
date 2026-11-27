// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralGmail",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CentralGmail", targets: ["CentralGmail"])],
    dependencies: [.package(path: "../CentralCore"), .package(path: "../CentralAuth")],
    targets: [
        .target(name: "CentralGmail", dependencies: ["CentralCore", "CentralAuth"]),
        .testTarget(name: "CentralGmailTests", dependencies: ["CentralGmail", "CentralAuth"], resources: [.copy("Fixtures")])
    ],
    swiftLanguageModes: [.v6]
)
