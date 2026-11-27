// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "CentralOutlook",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CentralOutlook", targets: ["CentralOutlook"])],
    targets: [
        .target(name: "CentralOutlook"),
        .testTarget(name: "CentralOutlookTests", dependencies: ["CentralOutlook"],
                    resources: [.process("Fixtures")])
    ],
    swiftLanguageModes: [.v6]
)
