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

- **Streaming scan ordering**: The 3-argument `vector_full_scan(table, column, query)` emits rows in scan order, not sorted by distance. Prefer `db.vectorFullScan(Record.self, ..., where: ..., limit: ...)` or explicitly add `ORDER BY v.distance` when filtering with `WHERE` and `LIMIT`.
- **Quantization default**: `QuantizeOptions` defaults to `.int8` because `UINT8` shifts non-negative vectors and degrades cosine similarity recall.
- **Initialization timing**: Call `initVector` after migrations create the target table, not inside `prepareDatabase` before migrations run.
- **Changing quantization type on a live `DatabasePool`**: `vector_init` caches per-connection metadata idempotently. If you re-quantize a table with a different `QuantizationType` (for example `.int8` to `.turbo4`), reopen pooled reader connections before calling `preloadQuantizedVector` or `vectorQuantizeScan`.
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

## Benchmarks

A standalone zero-dependency benchmark package lives in [Benchmarks/](Benchmarks/) so downstream consumers of `GRDBVector` incur no extra dependencies. Run it in Release mode:

```bash
# Default run (10,000 × 384-dim vectors, file-backed WAL, Recall@10, DatabasePool concurrency)
swift run --package-path Benchmarks -c release GRDBVectorBench

# Custom scale, JSON export, and baseline comparison
swift run --package-path Benchmarks -c release GRDBVectorBench --rows 50000 --dim 384 --json baseline.json
swift run --package-path Benchmarks -c release GRDBVectorBench --rows 50000 --dim 384 --compare baseline.json
```

### Reference Results (10,000 × 384-dim, Apple Silicon 10-core NEON, File-backed WAL)

Measured in `-c release` with deterministic clustered normalized vectors (`seed=20261218`, `k=10`, after `PRAGMA wal_checkpoint(TRUNCATE)`):

| Scenario | Build / Quantize (ms) | p50 (ms) | p95 (ms) | QPS | Recall@10 | Quant Mem (MB) | DB Size (MB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `float32_exact` | 235.4 | 5.99 | 7.72 | 156.1 | 1.000 | 0.00 | 19.75 |
| `float32_filtered_25pct` | — | 7.28 | 12.83 | 124.8 | — | 0.00 | 19.75 |
| `float16_exact` | 59.0 | 2.74 | 3.02 | 358.1 | 1.000 | 0.00 | 7.97 |
| `int8_disk` | 23.3 | 1.03 | 1.90 | 800.9 | 0.960 | 3.74 | 23.49 |
| `int8_preloaded` | 27.7 | 0.33 | 0.41 | 2,911.8 | 0.960 | 3.74 | 23.49 |
| `turbo4_preloaded` | 70.4 | 0.87 | 0.98 | 1,137.0 | 0.860 | 1.95 | 23.49 |
| `turbo3_preloaded` | 73.6 | 1.94 | 2.21 | 509.7 | 0.723 | 1.49 | 23.49 |
| `turbo2_preloaded` | 47.0 | 0.38 | 0.46 | 2,547.4 | 0.560 | 1.03 | 23.49 |

#### `DatabasePool` Concurrency (Pre-warmed Readers)

| Scenario | Readers | Writer | Read p50 (ms) | Read p95 (ms) | Aggregate QPS | Write p50 (ms) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: |
| `int8_preloaded` | 1 | no | 0.34 | 0.58 | 1,875 | — |
| `int8_preloaded` | 4 | no | 0.36 | 1.57 | 3,945 | — |
| `int8_preloaded` | 8 | no | 0.34 | 0.97 | **12,438** | — |
| `int8_disk` | 1 | no | 0.61 | 2.79 | 879 | — |
| `int8_disk` | 4 | no | 0.77 | 1.39 | 3,443 | — |
| `int8_disk` | 8 | no | 6.30 | 46.97 | 562 | — |
| `mixed_4r_1w_f32` | 4 | yes | 22.89 | 37.98 | 165 | 0.01 |

`VectorEncoding` microbenchmarks (`normalized`, `encodeFloat32`/`decodeFloat32`, `encodeFloat16`/`decodeFloat16`) run in **0.12–0.24 µs/op** (4M–8.5M ops/sec) at 384–768 dimensions and are negligible relative to query latency.

### Choosing a Storage & Quantization Mode

- **Best all-around (10K–100K+ vectors)**: **`INT8` quantization** — 18× faster than `FLOAT32` exact when preloaded (0.33 ms, 0.960 Recall@10) with minimal memory overhead; skip `preloadQuantizedVector` on tight mobile memory budgets (`int8_disk` still runs at ~1 ms).
- **Exact recall without managing quantization**: **`FLOAT16` storage** — 2.2× faster and 60% smaller on disk than `FLOAT32` while preserving 1.000 Recall@10 at 10K scale.
- **Tight memory at large scale**: **`TURBO4`** halves quantized memory vs `INT8` (0.860 Recall@10). Avoid **`TURBO3`** (non-byte-aligned unpacking makes it slower than `TURBO4`), and pair **`TURBO2`** with exact reranking if recall matters.
- **High-concurrency `DatabasePool`**: Preload quantized vectors (`preloadQuantizedVector`) for near-linear multi-core scaling (12.4K QPS at 8 readers); for disk-backed quantized scans, keep `maximumReaderCount` modest (~4) to avoid VFS page contention.

## License

Apache License 2.0. See [LICENSE](LICENSE) for details.
