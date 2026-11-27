// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralDesign",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CentralDesign", targets: ["CentralDesign"]),
    ],
    targets: [
        .target(
            name: "CentralDesign",
            swiftSettings: [.enableUpcomingFeature("ExistentialAny")]
        ),
        .testTarget(name: "CentralDesignTests", dependencies: ["CentralDesign"]),
    ],
    swiftLanguageModes: [.v6]
)
