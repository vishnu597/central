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
        .package(path: "../Packages/CentralCore"),
        .package(path: "../Packages/CentralStore"),
        .package(path: "../Packages/CentralSync"),
        .package(path: "../Packages/CentralAuth"),
        .package(path: "../Packages/CentralGmail"),
        .package(path: "../Packages/CentralOutlook"),
    ],
    targets: [
        // UI-facing models, the MailboxDataSource seam and the mock data source.
        .target(
            name: "CentralMail",
            dependencies: [.product(name: "CentralCore", package: "CentralCore")],
            path: "Sources/CentralMail"
        ),
        // Composition: store + sync engine + providers + auth behind MailboxDataSource.
        .target(
            name: "CentralMailLive",
            dependencies: [
                "CentralMail",
                .product(name: "CentralCore", package: "CentralCore"),
                .product(name: "CentralStore", package: "CentralStore"),
                .product(name: "CentralSync", package: "CentralSync"),
                .product(name: "CentralAuth", package: "CentralAuth"),
                .product(name: "CentralGmail", package: "CentralGmail"),
                .product(name: "CentralOutlook", package: "CentralOutlook"),
            ],
            path: "Sources/CentralMailLive"
        ),
        .executableTarget(
            name: "Central",
            dependencies: [
                "CentralMail",
                "CentralMailLive",
                .product(name: "CentralDesign", package: "CentralDesign"),
            ],
            path: "Sources/Central"
        ),
        // Performance benchmark: synthetic 100k-message store, p50/p95 vs the brief (scripts/bench.sh).
        .executableTarget(
            name: "CentralBench",
            dependencies: [
                "CentralMail",
                "CentralMailLive",
                .product(name: "CentralStore", package: "CentralStore"),
                .product(name: "CentralSync", package: "CentralSync"),
                .product(name: "CentralAuth", package: "CentralAuth"),
            ],
            path: "Sources/CentralBench"
        ),
        .testTarget(
            name: "CentralMailTests",
            dependencies: ["CentralMail"],
            path: "Tests/CentralMailTests"
        ),
        .testTarget(
            name: "CentralMailLiveTests",
            dependencies: [
                "CentralMail",
                "CentralMailLive",
                .product(name: "CentralCore", package: "CentralCore"),
                .product(name: "CentralStore", package: "CentralStore"),
                .product(name: "CentralSync", package: "CentralSync"),
                .product(name: "CentralAuth", package: "CentralAuth"),
                .product(name: "CentralSyncTesting", package: "CentralSync"),
                .product(name: "CentralGmail", package: "CentralGmail"),
            ],
            path: "Tests/CentralMailLiveTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
