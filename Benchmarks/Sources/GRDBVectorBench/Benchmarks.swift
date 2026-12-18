import Foundation
import GRDB
import GRDBVector

struct BenchmarkDoc: Codable, FetchableRecord, PersistableRecord, TableRecord, Sendable {
    static let databaseTableName = "bench_docs"
    var id: Int64
    var bucket: Int
    var embedding: Data
}

struct BenchConfig: Sendable {
    var rows: Int = 10_000
    var dimension: Int = 384
    var queries: Int = 30
    var k: Int = 10
    var warmup: Int = 5
    var seed: UInt64 = 20261218
    var suite: SuiteFilter = .all
    var jsonOutputPath: String?
    var compareBaselinePath: String?

    enum SuiteFilter: String, Sendable {
        case all
        case encoding
        case search
        case concurrency
    }
}

enum BenchmarkRunner {
    static func collectEnvironment(config: BenchConfig) throws -> EnvironmentInfo {
        var dbConfig = Configuration()
        dbConfig.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: dbConfig)
        let (version, backend, turboBackend) = try queue.read { db in
            (
                try db.sqliteVectorVersion(),
                try db.sqliteVectorBackend(),
                try db.sqliteVectorTurboQuantBackend()
            )
        }

        let formatter = ISO8601DateFormatter()
        return EnvironmentInfo(
            timestamp: formatter.string(from: Date()),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            cpuCores: ProcessInfo.processInfo.activeProcessorCount,
            physicalMemoryGB: Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0),
            sqliteVectorVersion: version,
            sqliteVectorBackend: backend,
            turboQuantBackend: turboBackend,
            rows: config.rows,
            dimension: config.dimension,
            queries: config.queries,
            k: config.k,
            seed: config.seed
        )
    }

    // MARK: - Suite 1: VectorEncoding Microbenchmarks

    static func runEncodingSuite(seed: UInt64) -> [EncodingResult] {
        var results: [EncodingResult] = []
        let clock = ContinuousClock()
        let batchSize = 100
        let warmupBatches = 10
        let measuredBatches = 40

        for dim in [384, 768] {
            var rng = SplitMix64(seed: seed ^ UInt64(dim))
            let raw = (0..<dim).map { _ in rng.nextGaussian() }
            let encodedF32 = VectorEncoding.encodeFloat32(raw)
            let encodedF16 = VectorEncoding.encodeFloat16(raw)

            func measureOp(_ name: String, _ op: () -> Int) {
                var sink = 0
                for _ in 0..<warmupBatches {
                    for _ in 0..<batchSize { sink &+= op() }
                }
                blackHole(sink)

                var sampleUs: [Double] = []
                sampleUs.reserveCapacity(measuredBatches)
                let totalStart = clock.now
                for _ in 0..<measuredBatches {
                    let start = clock.now
                    var acc = 0
                    for _ in 0..<batchSize {
                        acc &+= op()
                    }
                    let elapsedUs = start.duration(to: clock.now).microseconds / Double(batchSize)
                    blackHole(acc)
                    sampleUs.append(elapsedUs)
                }
                let totalSec = totalStart.duration(to: clock.now).milliseconds / 1000.0
                let sorted = sampleUs.sorted()
                let p50 = sorted[sorted.count / 2]
                let p95 = sorted[min(sorted.count - 1, Int(ceil(0.95 * Double(sorted.count))) - 1)]
                let opsPerSec = Double(measuredBatches * batchSize) / max(totalSec, 1e-9)
                results.append(EncodingResult(name: name, dimension: dim, p50Us: p50, p95Us: p95, opsPerSecond: opsPerSec))
            }

            measureOp("normalized") { VectorEncoding.normalized(raw).count }
            measureOp("encodeFloat32") { VectorEncoding.encodeFloat32(raw).count }
            measureOp("decodeFloat32") { VectorEncoding.decodeFloat32(encodedF32).count }
            measureOp("encodeFloat16") { VectorEncoding.encodeFloat16(raw).count }
            measureOp("decodeFloat16") { VectorEncoding.decodeFloat16(encodedF16).count }
        }

        return results
    }

    // MARK: - Suite 2: Search × Quantization × Recall Matrix (File-backed WAL)

    static func runSearchSuite(dataset: SyntheticDataset, config: BenchConfig) throws -> [SearchResult] {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("grdb-vector-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        var results: [SearchResult] = []
        let clock = ContinuousClock()

        // 1. Float32 file-backed DB (also produces exact ground truth for Recall@K)
        let f32Path = rootDir.appendingPathComponent("float32.sqlite").path
        let f32Pool = try openPool(path: f32Path)
        let f32Options = VectorOptions(dimension: config.dimension, type: .float32, distance: .cosine, normalized: true)

        let f32InsertStart = clock.now
        try seedDatabase(pool: f32Pool, embeddings: dataset.corpusFloat32, buckets: dataset.buckets)
        let f32InsertMs = f32InsertStart.duration(to: clock.now).milliseconds

        var groundTruth: [Set<Int64>] = []
        groundTruth.reserveCapacity(dataset.queriesFloat32.count)

        let f32ExactStats = try f32Pool.read { db -> LatencyStats in
            try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: f32Options)
            for i in 0..<config.warmup {
                let q = dataset.queriesFloat32[i % dataset.queriesFloat32.count]
                let matches = try db.vectorFullScan(table: BenchmarkDoc.databaseTableName, column: "embedding", query: q, limit: config.k)
                blackHole(matches.count)
            }
            var latencies: [Double] = []
            latencies.reserveCapacity(dataset.queriesFloat32.count)
            for q in dataset.queriesFloat32 {
                let start = clock.now
                let matches = try db.vectorFullScan(table: BenchmarkDoc.databaseTableName, column: "embedding", query: q, limit: config.k)
                latencies.append(start.duration(to: clock.now).milliseconds)
                groundTruth.append(Set(matches.map(\.rowid)))
            }
            return LatencyStats.compute(milliseconds: latencies)
        }
        results.append(SearchResult(
            name: "float32_exact",
            buildMs: f32InsertMs,
            latency: f32ExactStats,
            recallAtK: 1.0,
            quantizedMemoryMB: 0,
            physFootprintMB: processPhysFootprintMB(),
            dbFileMB: databaseFilesMB(basePath: f32Path)
        ))

        // 2. Float32 filtered TableRecord scan (25% selectivity: bucket == 0)
        let f32FilteredStats = try f32Pool.read { db -> LatencyStats in
            try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: f32Options)
            for i in 0..<config.warmup {
                let q = dataset.queriesFloat32[i % dataset.queriesFloat32.count]
                let rows = try db.vectorFullScan(
                    BenchmarkDoc.self,
                    column: "embedding",
                    query: q,
                    where: Column("bucket") == 0,
                    limit: config.k
                )
                blackHole(rows.count)
            }
            var latencies: [Double] = []
            latencies.reserveCapacity(dataset.queriesFloat32.count)
            for q in dataset.queriesFloat32 {
                let start = clock.now
                let rows = try db.vectorFullScan(
                    BenchmarkDoc.self,
                    column: "embedding",
                    query: q,
                    where: Column("bucket") == 0,
                    limit: config.k
                )
                latencies.append(start.duration(to: clock.now).milliseconds)
                blackHole(rows.count)
            }
            return LatencyStats.compute(milliseconds: latencies)
        }
        results.append(SearchResult(
            name: "float32_filtered_25pct",
            buildMs: 0,
            latency: f32FilteredStats,
            recallAtK: nil,
            quantizedMemoryMB: 0,
            physFootprintMB: processPhysFootprintMB(),
            dbFileMB: databaseFilesMB(basePath: f32Path)
        ))

        // 3. Quantized scenarios on float32 DB (clean isolated quantize + cleanup each time)
        let quantScenarios: [(String, QuantizationType, Bool)] = [
            ("int8_disk", .int8, false),
            ("int8_preloaded", .int8, true),
            ("turbo4_preloaded", .turbo4, true),
            ("turbo3_preloaded", .turbo3, true),
            ("turbo2_preloaded", .turbo2, true),
        ]

        for (label, qType, preload) in quantScenarios {
            let qQueue = try openQueue(path: f32Path)
            let (quantizeMs, qMemMB) = try qQueue.write { db -> (Double, Double) in
                try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: f32Options)
                let start = clock.now
                _ = try db.quantizeVector(
                    table: BenchmarkDoc.databaseTableName,
                    column: "embedding",
                    options: QuantizeOptions(type: qType)
                )
                let elapsed = start.duration(to: clock.now).milliseconds
                let memBytes = try db.quantizedVectorMemory(table: BenchmarkDoc.databaseTableName, column: "embedding")
                return (elapsed, Double(memBytes) / (1024.0 * 1024.0))
            }
            try checkpointTruncate(queue: qQueue)

            let scanQueue = try openQueue(path: f32Path)
            let (stats, recall) = try scanQueue.read { db -> (LatencyStats, Double) in
                try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: f32Options)
                if preload {
                    try db.preloadQuantizedVector(table: BenchmarkDoc.databaseTableName, column: "embedding")
                }
                for i in 0..<config.warmup {
                    let q = dataset.queriesFloat32[i % dataset.queriesFloat32.count]
                    let matches = try db.vectorQuantizeScan(table: BenchmarkDoc.databaseTableName, column: "embedding", query: q, limit: config.k)
                    blackHole(matches.count)
                }
                var latencies: [Double] = []
                latencies.reserveCapacity(dataset.queriesFloat32.count)
                var totalRecall = 0.0
                for (idx, q) in dataset.queriesFloat32.enumerated() {
                    let start = clock.now
                    let matches = try db.vectorQuantizeScan(table: BenchmarkDoc.databaseTableName, column: "embedding", query: q, limit: config.k)
                    latencies.append(start.duration(to: clock.now).milliseconds)
                    let found = Set(matches.map(\.rowid))
                    let gt = groundTruth[idx]
                    totalRecall += gt.isEmpty ? 1.0 : Double(found.intersection(gt).count) / Double(gt.count)
                }
                return (LatencyStats.compute(milliseconds: latencies), totalRecall / Double(dataset.queriesFloat32.count))
            }

            results.append(SearchResult(
                name: label,
                buildMs: quantizeMs,
                latency: stats,
                recallAtK: recall,
                quantizedMemoryMB: qMemMB,
                physFootprintMB: processPhysFootprintMB(),
                dbFileMB: databaseFilesMB(basePath: f32Path)
            ))

            try qQueue.write { db in
                try db.cleanupQuantizedVector(table: BenchmarkDoc.databaseTableName, column: "embedding")
            }
        }

        // 4. Float16 file-backed DB (exact cosine on Float16 BLOBs)
        let f16Path = rootDir.appendingPathComponent("float16.sqlite").path
        let f16Pool = try openPool(path: f16Path)
        let f16Options = VectorOptions(dimension: config.dimension, type: .float16, distance: .cosine, normalized: true)

        let f16InsertStart = clock.now
        try seedDatabase(pool: f16Pool, embeddings: dataset.corpusFloat16, buckets: dataset.buckets)
        let f16InsertMs = f16InsertStart.duration(to: clock.now).milliseconds

        let (f16Stats, f16Recall) = try f16Pool.read { db -> (LatencyStats, Double) in
            try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: f16Options)
            for i in 0..<config.warmup {
                let q = dataset.queriesFloat16[i % dataset.queriesFloat16.count]
                let matches = try db.vectorFullScan(table: BenchmarkDoc.databaseTableName, column: "embedding", query: q, limit: config.k)
                blackHole(matches.count)
            }
            var latencies: [Double] = []
            latencies.reserveCapacity(dataset.queriesFloat16.count)
            var totalRecall = 0.0
            for (idx, q) in dataset.queriesFloat16.enumerated() {
                let start = clock.now
                let matches = try db.vectorFullScan(table: BenchmarkDoc.databaseTableName, column: "embedding", query: q, limit: config.k)
                latencies.append(start.duration(to: clock.now).milliseconds)
                let found = Set(matches.map(\.rowid))
                let gt = groundTruth[idx]
                totalRecall += gt.isEmpty ? 1.0 : Double(found.intersection(gt).count) / Double(gt.count)
            }
            return (LatencyStats.compute(milliseconds: latencies), totalRecall / Double(dataset.queriesFloat16.count))
        }

        results.append(SearchResult(
            name: "float16_exact",
            buildMs: f16InsertMs,
            latency: f16Stats,
            recallAtK: f16Recall,
            quantizedMemoryMB: 0,
            physFootprintMB: processPhysFootprintMB(),
            dbFileMB: databaseFilesMB(basePath: f16Path)
        ))

        return results
    }

    // MARK: - Suite 3: DatabasePool Concurrency & Mixed Read/Write

    static func runConcurrencySuite(dataset: SyntheticDataset, config: BenchConfig) async throws -> [ConcurrencyResult] {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("grdb-vector-conc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let dbPath = rootDir.appendingPathComponent("pool.sqlite").path
        var dbConfig = Configuration()
        dbConfig.enableSQLiteVector()
        dbConfig.maximumReaderCount = 8
        let pool = try DatabasePool(path: dbPath, configuration: dbConfig)

        let options = VectorOptions(dimension: config.dimension, type: .float32, distance: .cosine, normalized: true)
        try seedDatabase(pool: pool, embeddings: dataset.corpusFloat32, buckets: dataset.buckets)
        try await pool.write { db in
            try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: options)
            _ = try db.quantizeVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: QuantizeOptions(type: .int8))
        }

        let queries = dataset.queriesFloat32
        let k = config.k
        let clock = ContinuousClock()
        var results: [ConcurrencyResult] = []

        func warmupReaders(count: Int, preload: Bool) async throws {
            let sampleQuery = queries[0]
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<count {
                    group.addTask {
                        try await pool.read { db in
                            try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: options)
                            if preload {
                                try db.preloadQuantizedVector(table: BenchmarkDoc.databaseTableName, column: "embedding")
                            }
                            let matches = try db.vectorQuantizeScan(
                                table: BenchmarkDoc.databaseTableName,
                                column: "embedding",
                                query: sampleQuery,
                                limit: k
                            )
                            blackHole(matches.count)
                        }
                    }
                }
                try await group.waitForAll()
            }
        }

        func measureReaderScaling(prefix: String, preload: Bool) async throws {
            // Warm up all 8 pooled reader connections before timed measurements.
            try await warmupReaders(count: 8, preload: preload)

            for readerCount in [1, 4, 8] {
                let queriesPerWorker = max(25, (config.queries * 4) / readerCount)
                let startAll = clock.now
                let latencies = try await withThrowingTaskGroup(of: [Double].self) { group in
                    for worker in 0..<readerCount {
                        group.addTask {
                            var local: [Double] = []
                            local.reserveCapacity(queriesPerWorker)
                            for step in 0..<queriesPerWorker {
                                let q = queries[(worker * 5 + step) % queries.count]
                                let ms = try await pool.read { db -> Double in
                                    try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: options)
                                    let t0 = clock.now
                                    let matches = try db.vectorQuantizeScan(
                                        table: BenchmarkDoc.databaseTableName,
                                        column: "embedding",
                                        query: q,
                                        limit: k
                                    )
                                    let elapsed = t0.duration(to: clock.now).milliseconds
                                    blackHole(matches.count)
                                    return elapsed
                                }
                                local.append(ms)
                            }
                            return local
                        }
                    }
                    var all: [Double] = []
                    for try await batch in group {
                        all.append(contentsOf: batch)
                    }
                    return all
                }
                let wallMs = startAll.duration(to: clock.now).milliseconds
                results.append(ConcurrencyResult(
                    name: "\(prefix)_readers_\(readerCount)",
                    readers: readerCount,
                    writerActive: false,
                    readLatency: LatencyStats.compute(milliseconds: latencies, totalElapsedMs: wallMs),
                    writeCommits: 0,
                    writeP50Ms: nil
                ))
            }
        }

        try await measureReaderScaling(prefix: "pool_int8_disk", preload: false)
        try await measureReaderScaling(prefix: "pool_int8_preloaded", preload: true)

        // Mixed workload: 4 concurrent readers + 1 concurrent writer committing rows
        let readerCount = 4
        let queriesPerWorker = max(20, config.queries)
        let writeCount = 30
        let samplePayload = dataset.corpusFloat32[0]
        let baseNextID = Int64(config.rows + 1)

        let mixStart = clock.now
        let (readLatencies, writeLatencies) = try await withThrowingTaskGroup(of: (Bool, [Double]).self) { group in
            for worker in 0..<readerCount {
                group.addTask {
                    var local: [Double] = []
                    local.reserveCapacity(queriesPerWorker)
                    for step in 0..<queriesPerWorker {
                        let q = queries[(worker * 3 + step) % queries.count]
                        let ms = try await pool.read { db -> Double in
                            try db.initVector(table: BenchmarkDoc.databaseTableName, column: "embedding", options: options)
                            let t0 = clock.now
                            let matches = try db.vectorFullScan(
                                table: BenchmarkDoc.databaseTableName,
                                column: "embedding",
                                query: q,
                                limit: k
                            )
                            let elapsed = t0.duration(to: clock.now).milliseconds
                            blackHole(matches.count)
                            return elapsed
                        }
                        local.append(ms)
                    }
                    return (true, local)
                }
            }

            group.addTask {
                var writes: [Double] = []
                writes.reserveCapacity(writeCount)
                for w in 0..<writeCount {
                    let rowID = baseNextID + Int64(w)
                    let ms = try await pool.write { db -> Double in
                        let t0 = clock.now
                        try db.execute(
                            sql: "INSERT INTO \(BenchmarkDoc.databaseTableName) (id, bucket, embedding) VALUES (?, ?, ?)",
                            arguments: [rowID, w % 4, samplePayload]
                        )
                        return t0.duration(to: clock.now).milliseconds
                    }
                    writes.append(ms)
                }
                return (false, writes)
            }

            var reads: [Double] = []
            var writes: [Double] = []
            for try await (isRead, batch) in group {
                if isRead { reads.append(contentsOf: batch) }
                else { writes.append(contentsOf: batch) }
            }
            return (reads, writes)
        }
        let mixWallMs = mixStart.duration(to: clock.now).milliseconds
        let writeStats = LatencyStats.compute(milliseconds: writeLatencies)

        results.append(ConcurrencyResult(
            name: "pool_mixed_4r_1w_f32",
            readers: readerCount,
            writerActive: true,
            readLatency: LatencyStats.compute(milliseconds: readLatencies, totalElapsedMs: mixWallMs),
            writeCommits: writeLatencies.count,
            writeP50Ms: writeStats.p50Ms
        ))

        return results
    }

    // MARK: - Helpers

    private static func openPool(path: String) throws -> DatabasePool {
        var config = Configuration()
        config.enableSQLiteVector()
        return try DatabasePool(path: path, configuration: config)
    }

    private static func openQueue(path: String) throws -> DatabaseQueue {
        var config = Configuration()
        config.enableSQLiteVector()
        return try DatabaseQueue(path: path, configuration: config)
    }

    private static func seedDatabase(pool: DatabasePool, embeddings: [Data], buckets: [Int]) throws {
        try pool.write { db in
            try db.create(table: BenchmarkDoc.databaseTableName) { t in
                t.primaryKey("id", .integer)
                t.column("bucket", .integer).notNull()
                t.column("embedding", .blob).notNull()
            }
            try db.create(index: "idx_bench_docs_bucket", on: BenchmarkDoc.databaseTableName, columns: ["bucket"])
            let stmt = try db.makeStatement(
                sql: "INSERT INTO \(BenchmarkDoc.databaseTableName) (id, bucket, embedding) VALUES (?, ?, ?)"
            )
            for idx in embeddings.indices {
                try stmt.execute(arguments: [Int64(idx + 1), buckets[idx], embeddings[idx]])
            }
        }
        try pool.barrierWriteWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    private static func checkpointTruncate(queue: DatabaseQueue) throws {
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }
}
