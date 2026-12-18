# AGENTS.md

Guidelines for AI coding agents and maintainers working on `GRDBVector`.

## Overview

`GRDBVector` is a reusable Swift 6 package for **iOS 16+** and **macOS 13+** that statically embeds `sqliteai/sqlite-vector` (v1.2.0) against Apple's system `libsqlite3`, plus a thin GRDB 7 integration layer.

### Targets & Products
- `CSQLiteVector`: Verbatim upstream C sources (`Sources/CSQLiteVector/src/`, `Sources/CSQLiteVector/libs/fp16/`) compiled with `-DSQLITE_CORE` and linked against system `sqlite3`.
- `SQLiteVector` (product): Zero external Swift dependencies. Exposes thread-safe per-connection registration (`SQLiteVector.register(on:)`), strongly typed options (`VectorOptions`, `QuantizeOptions`, `VectorMatch`), and `Accelerate`-backed vector encoding (`VectorEncoding`).
- `GRDBVector` (product): Thin extensions on GRDB's `Configuration` and `Database` (`Sources/GRDBVector/GRDBVector.swift`), re-exporting `SQLiteVector`.

## Build & Verification Commands

Run all three checks after modifying C files, `Package.swift`, or public Swift APIs:

```bash
# 1. macOS unit & concurrency tests
swift test

# 2. iOS device cross-compilation (arm64)
xcodebuild build -scheme GRDBVector -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO

# 3. iOS Simulator universal build (arm64 + x86_64)
xcodebuild build -scheme GRDBVector -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

## Critical Invariants (Do Not Break)

1. **Per-connection registration only — never `sqlite3_auto_extension` or `sqlite3_load_extension`**:
   - Apple's system `libsqlite3` omits `sqlite3_load_extension` and deprecates `sqlite3_auto_extension` (`ios(8.2)` / `macos(10.10)`) because process-global extensions pollute CoreData, EventKit, WebKit, and other system frameworks.
   - Always register per connection via `SQLiteVector.register(on:)` (wired into GRDB via `Configuration.enableSQLiteVector()`).
2. **Keep `Sources/CSQLiteVector/include/CSQLiteVector.h` free of `sqlite3ext.h`**:
   - Swift's Clang importer parses public headers without target-private `cSettings` (`SQLITE_CORE`), and Apple SDKs do not ship `sqlite3ext.h`. Never move upstream `src/sqlite-vector.h` into `include/`.
3. **Never add `.unsafeFlags` to `Package.swift`**:
   - SwiftPM rejects packages with `.unsafeFlags` when consumed as versioned remote Git dependencies.
4. **Preserve `registrationLock` in `SQLiteVector.register(on:)`**:
   - Upstream `sqlite3_vector_init` writes global `qmutex` and distance dispatch pointers without synchronization. `OSAllocatedUnfairLock` prevents data races when GRDB `DatabasePool` opens concurrent reader connections.
5. **Keep `Float16` encoding compatible with `x86_64`**:
   - Swift's `Float16` is unavailable on `x86_64` macOS and `x86_64` iOS Simulator. Keep `VectorEncoding.encodeFloat16` / `decodeFloat16` implemented via `Accelerate` (`vImageConvert_PlanarFtoPlanar16F` / `vImageConvert_Planar16FtoPlanarF`).
6. **SQLite-Vector & GRDB Behavioral Gotchas**:
   - Streaming `vector_full_scan(table, col, query)` (without `k`) emits rows in scan order, not sorted by distance. Always add `ORDER BY v.distance` when combining `WHERE` + `LIMIT`.
   - `QuantizeOptions` defaults to `.int8` intentionally: `UINT8` shifts non-negative vectors and breaks `COSINE` recall.
   - `vector_init` only reads schema metadata and is idempotent per connection, so it works on `DatabasePool` read-only (`query_only`) connections—but must run **after** migrations create the target table, not inside `prepareDatabase` before migration.
   - Do not wrap `vector_full_scan` / `vector_quantize_scan` in GRDB `ValueObservation`; virtual table region tracking falls back conservatively and re-runs scans on unrelated writes.

## Upgrading Upstream `sqlite-vector`

- Copy `src/*` and `libs/fp16/*` verbatim from the target `sqliteai/sqlite-vector` release tag into `Sources/CSQLiteVector/src/` and `Sources/CSQLiteVector/libs/fp16/` without patching upstream C files.
- Update `LICENSE` if upstream changes it, update version assertions in `Tests/SQLiteVectorTests/SQLiteVectorTests.swift` and `Tests/GRDBVectorTests/GRDBVectorTests.swift`, and run all three build/test commands above.

## Architecture Style

- Keep `SQLiteVector` free of third-party dependencies.
- Keep `GRDBVector` minimal: prefer direct extensions on GRDB `Configuration` and `Database` over repository/protocol wrapper layers.
- Maintain Swift 6 strict concurrency (`Sendable` value types, no `@unchecked Sendable` workarounds).
