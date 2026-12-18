# GRDBVector

[![CI](https://github.com/twn39/GRDBVector/actions/workflows/ci.yml/badge.svg)](https://github.com/twn39/GRDBVector/actions/workflows/ci.yml)

A Swift 6 package for **iOS 16+** and **macOS 13+** that statically embeds [`sqliteai/sqlite-vector`](https://github.com/sqliteai/sqlite-vector) (v1.2.0) against Apple's system `libsqlite3`, along with a thin [GRDB 7](https://github.com/groue/GRDB.swift) integration layer.

## Features

- **Zero custom SQLite builds**: Compiles `sqlite-vector` statically (`-DSQLITE_CORE`) against Apple's system `libsqlite3`, with no `.unsafeFlags` in `Package.swift`.
- **Per-connection registration**: Registers on each SQLite connection via `SQLiteVector.register(on:)` (never process-global `sqlite3_auto_extension`), avoiding side effects on CoreData, WebKit, or other system frameworks.
- **Thread-safe for `DatabasePool`**: Synchronizes upstream global initialization with `OSAllocatedUnfairLock` for concurrent reader connections.
- **`Accelerate`-backed vector encoding**: Fast `Float32` and `Float16` encoding/decoding and L2 normalization (`VectorEncoding`), including `x86_64` macOS and `x86_64` iOS Simulator compatibility.
- **Two library products**:
  - `GRDBVector`: Direct extensions on GRDB `Configuration` and `Database` (re-exports `SQLiteVector`).
  - `SQLiteVector`: Standalone core library with zero external Swift dependencies.

## Requirements

- Swift 6.1+ (Xcode 16.3+)
- iOS 16.0+ / macOS 13.0+
- GRDB 7.10.0+ (when using the `GRDBVector` product)

## Installation

Add `GRDBVector` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/twn39/GRDBVector.git", branch: "main"),
]
```

Then add the product you need to your target:

```swift
// With GRDB integration (re-exports SQLiteVector)
.product(name: "GRDBVector", package: "GRDBVector")

// Or standalone without GRDB
.product(name: "SQLiteVector", package: "GRDBVector")
```

## Usage

### Quick Start with GRDB

```swift
import GRDB
import GRDBVector

var config = Configuration()
config.enableSQLiteVector()
let dbQueue = try DatabaseQueue(configuration: config)

try dbQueue.write { db in
    try db.create(table: "notes") { t in
        t.primaryKey("id", .text)
        t.column("category", .text).notNull()
        t.column("embedding", .blob).notNull()
    }

    let vector = VectorEncoding.encodeFloat32(VectorEncoding.normalized([1, 0, 0, 0]))
    try db.execute(
        sql: "INSERT INTO notes (id, category, embedding) VALUES (?, ?, ?)",
        arguments: ["n1", "work", vector]
    )

    try db.initVector(
        table: "notes",
        column: "embedding",
        options: VectorOptions(
            dimension: 4,
            type: .float32,
            distance: .cosine,
            normalized: true
        )
    )

    let query = VectorEncoding.encodeFloat32(VectorEncoding.normalized([1, 0, 0, 0]))
    let matches = try db.vectorFullScan(
        table: "notes",
        column: "embedding",
        query: query,
        limit: 5
    )
    // matches: [VectorMatch(rowid: 1, distance: 0.0)]
}
```

### Combining Vector Search with SQL Filtering

Pass any GRDB `TableRecord & FetchableRecord` type with an optional `where` predicate (`Column` expression or `SQL` interpolation) to fetch typed records sorted by ascending distance:

```swift
struct Note: Codable, FetchableRecord, PersistableRecord, TableRecord, Sendable {
    static let databaseTableName = "notes"
    var id: String
    var category: String
    var embedding: Data
}

let results = try db.vectorFullScan(
    Note.self,
    column: "embedding",
    query: query,
    where: Column("category") == "work",
    limit: 10
)
// results: [(record: Note, distance: Double)]
```

When writing raw SQL joins with the streaming 3-argument `vector_full_scan(table, column, query)` and `WHERE` + `LIMIT`, always include `ORDER BY v.distance`:

```swift
let filteredIds = try String.fetchAll(
    db,
    sql: """
        SELECT n.id
        FROM notes AS n
        JOIN vector_full_scan('notes', 'embedding', ?) AS v ON n.rowid = v.rowid
        WHERE n.category = 'work'
        ORDER BY v.distance
        LIMIT 10
        """,
    arguments: [query]
)
```

### Quantization (INT8 / TurboQuant)

```swift
// Quantize vectors (defaults to .int8; also supports .turbo2, .turbo3, .turbo4, .oneBit, .uint8)
let count = try db.quantizeVector(
    table: "docs",
    column: "embedding",
    options: QuantizeOptions(type: .turbo4, maxMemoryMB: 16)
)

// Optional preload into memory and estimate usage
try db.preloadQuantizedVector(table: "docs", column: "embedding")
let bytes = try db.quantizedVectorMemory(table: "docs", column: "embedding")

// Approximate nearest-neighbor search
let matches = try db.vectorQuantizeScan(
    table: "docs",
    column: "embedding",
    query: query,
    limit: 10
)

// Release quantized state when no longer needed
try db.cleanupQuantizedVector(table: "docs", column: "embedding")
```

### Concurrent Reads with `DatabasePool`

`vector_init` only inspects schema metadata and is idempotent per connection, so it can be called safely on `DatabasePool` read-only connections after migrations have created the table:

```swift
var config = Configuration()
config.enableSQLiteVector()
let pool = try DatabasePool(path: dbPath, configuration: config)

// Run DatabaseMigrator first so the target table exists, then initialize per connection:
let options = VectorOptions(dimension: 384, type: .float32, distance: .cosine, normalized: true)

let matches = try await pool.read { db in
    try db.initVector(table: "entries", column: "embedding", options: options)
    return try db.vectorFullScan(table: "entries", column: "embedding", query: query, limit: 10)
}
```

### Standalone `SQLiteVector` (Without GRDB)

```swift
import SQLite3
import SQLiteVector

var db: OpaquePointer?
sqlite3_open(":memory:", &db)
defer { sqlite3_close(db) }

try SQLiteVector.register(on: db)
```

## Supported Options

| Option | Values |
| --- | --- |
| `VectorType` | `.float32`, `.float16`, `.bfloat16`, `.int8`, `.uint8`, `.oneBit` |
| `DistanceMetric` | `.l2`, `.squaredL2`, `.l1`, `.cosine`, `.dot`, `.hamming` |
| `QuantizationType` | `.int8` (default), `.uint8`, `.oneBit`, `.turbo2`, `.turbo3`, `.turbo4` |

## Important Notes

- **Streaming scan ordering**: The 3-argument `vector_full_scan(table, column, query)` emits rows in scan order, not sorted by distance. Always add `ORDER BY v.distance` when filtering with `WHERE` and `LIMIT`.
- **Quantization default**: `QuantizeOptions` defaults to `.int8` because `UINT8` shifts non-negative vectors and degrades cosine similarity recall.
- **Initialization timing**: Call `initVector` after migrations create the target table, not inside `prepareDatabase` before migrations run.
- **`ValueObservation`**: Avoid wrapping `vector_full_scan` or `vector_quantize_scan` directly inside GRDB `ValueObservation`; SQLite virtual table region tracking falls back conservatively and may re-run scans on unrelated writes.

## Development & Verification

```bash
# macOS unit & concurrency tests
swift test

# iOS device cross-compilation (arm64)
xcodebuild build -scheme GRDBVector -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO

# iOS Simulator universal build (arm64 + x86_64)
xcodebuild build -scheme GRDBVector -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

## License

Apache License 2.0. See [LICENSE](LICENSE) for details.
