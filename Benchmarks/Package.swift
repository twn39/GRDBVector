// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "GRDBVectorBenchmarks",
    platforms: [
        .macOS(.v13),
    ],
    dependencies: [
        .package(path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "GRDBVectorBench",
            dependencies: [
                .product(name: "GRDBVector", package: "GRDBVector"),
            ],
            path: "Sources/GRDBVectorBench"
        ),
    ]
)
