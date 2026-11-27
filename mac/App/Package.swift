// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralApp",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Central", targets: ["Central"]),
    ],
    dependencies: [
        .package(path: "../Packages/CentralDesign"),
    ],
    targets: [
        .target(
            name: "CentralMail",
            path: "Sources/CentralMail"
        ),
        .executableTarget(
            name: "Central",
            dependencies: [
                "CentralMail",
                .product(name: "CentralDesign", package: "CentralDesign"),
            ],
            path: "Sources/Central"
        ),
        .testTarget(
            name: "CentralMailTests",
            dependencies: ["CentralMail"],
            path: "Tests/CentralMailTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
