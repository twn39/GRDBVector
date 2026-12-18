// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "GRDBVector",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "GRDBVector",
            targets: ["GRDBVector"]
        ),
        .library(
            name: "SQLiteVector",
            targets: ["SQLiteVector"]
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/groue/GRDB.swift.git",
            .upToNextMajor(from: "7.10.0")
        ),
    ],
    targets: [
        .target(
            name: "CSQLiteVector",
            path: "Sources/CSQLiteVector",
            publicHeadersPath: "include",
            cSettings: [
                .define("SQLITE_CORE"),
                .headerSearchPath("src"),
                .headerSearchPath("libs"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "SQLiteVector",
            dependencies: ["CSQLiteVector"],
            path: "Sources/SQLiteVector"
        ),
        .target(
            name: "GRDBVector",
            dependencies: [
                "SQLiteVector",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/GRDBVector"
        ),
        .testTarget(
            name: "SQLiteVectorTests",
            dependencies: ["SQLiteVector"],
            path: "Tests/SQLiteVectorTests"
        ),
        .testTarget(
            name: "GRDBVectorTests",
            dependencies: [
                "GRDBVector",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Tests/GRDBVectorTests"
        ),
    ]
)
