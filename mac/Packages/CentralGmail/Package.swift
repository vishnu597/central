// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralGmail",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CentralGmail", targets: ["CentralGmail"])],
    dependencies: [.package(path: "../CentralAuth")],
    targets: [
        .target(name: "CentralGmail", dependencies: ["CentralAuth"]),
        .testTarget(name: "CentralGmailTests", dependencies: ["CentralGmail", "CentralAuth"], resources: [.copy("Fixtures")])
    ],
    swiftLanguageModes: [.v6]
)
