// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CentralStore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CentralStore", targets: ["CentralStore"]),
        .executable(name: "CentralStoreBenchmark", targets: ["CentralStoreBenchmark"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.6.0"),
    ],
    targets: [
        .target(
            name: "CentralStore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .executableTarget(
            name: "CentralStoreBenchmark",
            dependencies: ["CentralStore"]
        ),
        .testTarget(
            name: "CentralStoreTests",
            dependencies: ["CentralStore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
