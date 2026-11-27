// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "CentralOutlook",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CentralOutlook", targets: ["CentralOutlook"])],
    dependencies: [.package(path: "../CentralCore"), .package(path: "../CentralAuth")],
    targets: [
        .target(name: "CentralOutlook", dependencies: ["CentralCore", "CentralAuth"]),
        .testTarget(name: "CentralOutlookTests", dependencies: ["CentralOutlook"],
                    resources: [.process("Fixtures")])
    ],
    swiftLanguageModes: [.v6]
)
