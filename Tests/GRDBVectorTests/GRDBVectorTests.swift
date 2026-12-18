import Foundation
import GRDB
import GRDBVector
import Testing

@Suite("GRDBVector Integration Tests")
struct GRDBVectorTests {
    @Test("DatabaseQueue Float32 normalized cosine full scan and SQL streaming filter")
    func databaseQueueFullScanAndFiltering() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        try queue.write { db in
            #expect(try db.sqliteVectorVersion() == "1.2.0")

            try db.create(table: "notes") { t in
                t.primaryKey("id", .text)
                t.column("category", .text).notNull()
                t.column("embedding", .blob).notNull()
            }

            let items: [(String, String, [Float])] = [
                ("n1", "work", [1, 0, 0, 0]),
                ("n2", "life", [0.9, 0.1, 0, 0]),
                ("n3", "work", [0, 1, 0, 0]),
                ("n4", "work", [0.8, 0.2, 0, 0]),
            ]
            for (id, category, vec) in items {
                let blob = VectorEncoding.encodeFloat32(VectorEncoding.normalized(vec))
                try db.execute(
                    sql: "INSERT INTO notes (id, category, embedding) VALUES (?, ?, ?)",
                    arguments: [id, category, blob]
                )
            }

            try db.initVector(
                table: "notes",
                column: "embedding",
                options: VectorOptions(dimension: 4, type: .float32, distance: .cosine, normalized: true)
            )

            let query = VectorEncoding.encodeFloat32(VectorEncoding.normalized([1, 0, 0, 0]))
            let top2 = try db.vectorFullScan(table: "notes", column: "embedding", query: query, limit: 2)
            #expect(top2.count == 2)
            #expect(top2[0].rowid == 1)
            #expect(top2[0].distance < 1e-5)
            #expect(top2[1].rowid == 2)

            let filteredIds = try String.fetchAll(
                db,
                sql: """
                    SELECT n.id
                    FROM notes AS n
                    JOIN vector_full_scan('notes', 'embedding', ?) AS v ON n.rowid = v.rowid
                    WHERE n.category = 'work'
                    ORDER BY v.distance
                    LIMIT 2
                    """,
                arguments: [query]
            )
            #expect(filteredIds == ["n1", "n4"])
        }
    }

    @Test("Float16 storage and exact L2 scan")
    func float16StorageAndScan() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        try queue.write { db in
            try db.create(table: "items") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }

            let vecs: [[Float]] = [
                [1, 0, 0, 0],
                [0, 1, 0, 0],
                [0.95, 0.05, 0, 0],
            ]
            for v in vecs {
                try db.execute(
                    sql: "INSERT INTO items (embedding) VALUES (?)",
                    arguments: [VectorEncoding.encodeFloat16(v)]
                )
            }

            try db.initVector(
                table: "items",
                column: "embedding",
                options: VectorOptions(dimension: 4, type: .float16, distance: .l2)
            )

            let query = VectorEncoding.encodeFloat16([1, 0, 0, 0])
            let matches = try db.vectorFullScan(table: "items", column: "embedding", query: query, limit: 2)
            #expect(matches.map(\.rowid) == [1, 3])
        }
    }

    @Test("INT8 and TurboQuant 4-bit quantization, preload, memory estimate, and cleanup")
    func quantizationLifecycle() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        let dim = 32
        try queue.write { db in
            try db.create(table: "docs") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }

            for i in 0..<64 {
                var v = [Float](repeating: 0, count: dim)
                v[i % dim] = 1.0
                v[(i + 1) % dim] = Float(i) * 0.001
                let blob = VectorEncoding.encodeFloat32(VectorEncoding.normalized(v))
                try db.execute(sql: "INSERT INTO docs (embedding) VALUES (?)", arguments: [blob])
            }

            try db.initVector(
                table: "docs",
                column: "embedding",
                options: VectorOptions(dimension: dim, type: .float32, distance: .cosine)
            )

            var target = [Float](repeating: 0, count: dim)
            target[5] = 1.0
            let query = VectorEncoding.encodeFloat32(target)

            let quantizedCount = try db.quantizeVector(
                table: "docs",
                column: "embedding",
                options: QuantizeOptions(type: .int8)
            )
            #expect(quantizedCount == 64)
            #expect(try db.quantizedVectorMemory(table: "docs", column: "embedding") > 0)

            try db.preloadQuantizedVector(table: "docs", column: "embedding")
            let int8Matches = try db.vectorQuantizeScan(table: "docs", column: "embedding", query: query, limit: 3)
            #expect(int8Matches.count == 3)
            #expect(int8Matches[0].rowid == 6 || int8Matches[0].rowid == 38)

            let turboCount = try db.quantizeVector(
                table: "docs",
                column: "embedding",
                options: QuantizeOptions(type: .turbo4)
            )
            #expect(turboCount == 64)
            let turboMatches = try db.vectorQuantizeScan(table: "docs", column: "embedding", query: query, limit: 3)
            #expect(turboMatches.count == 3)

            try db.cleanupQuantizedVector(table: "docs", column: "embedding")
        }
    }

    @Test("DatabasePool concurrent read-only connections initialize and scan safely")
    func databasePoolConcurrentReads() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sqlite-vector-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("pool.sqlite").path
        var config = Configuration()
        config.enableSQLiteVector()
        let pool = try DatabasePool(path: dbPath, configuration: config)

        let options = VectorOptions(dimension: 4, type: .float32, distance: .cosine, normalized: true)

        try await pool.write { db in
            try db.create(table: "entries") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }
            for i in 0..<20 {
                let v = VectorEncoding.normalized([Float(i == 7 ? 1 : 0.1), Float(i) * 0.05, 0.2, 0.3])
                try db.execute(
                    sql: "INSERT INTO entries (embedding) VALUES (?)",
                    arguments: [VectorEncoding.encodeFloat32(v)]
                )
            }
        }

        let query = VectorEncoding.encodeFloat32(VectorEncoding.normalized([1, 0.35, 0.2, 0.3]))

        try await withThrowingTaskGroup(of: Int64.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await pool.read { db in
                        try db.initVector(table: "entries", column: "embedding", options: options)
                        let results = try db.vectorFullScan(
                            table: "entries",
                            column: "embedding",
                            query: query,
                            limit: 1
                        )
                        return results[0].rowid
                    }
                }
            }

            var topRowIds: [Int64] = []
            for try await rowid in group {
                topRowIds.append(rowid)
            }
            #expect(topRowIds.count == 12)
            #expect(Set(topRowIds) == [8])
        }
    }

    @Test("Backend metadata helpers and GRDB connection isolation")
    func metadataAndConnectionIsolation() throws {
        var enabledConfig = Configuration()
        enabledConfig.enableSQLiteVector()
        let enabledQueue = try DatabaseQueue(configuration: enabledConfig)

        try enabledQueue.read { db in
            let version = try db.sqliteVectorVersion()
            let backend = try db.sqliteVectorBackend()
            let turboBackend = try db.sqliteVectorTurboQuantBackend()
            #expect(version == "1.2.0")
            #expect(!backend.isEmpty)
            #expect(!turboBackend.isEmpty)
        }

        let plainQueue = try DatabaseQueue()
        #expect(throws: DatabaseError.self) {
            try plainQueue.read { db in
                _ = try db.sqliteVectorVersion()
            }
        }
    }

    @Test("Distance metrics (L2, squared L2, L1, cosine, dot) return expected rankings")
    func distanceMetrics() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        let vectors: [[Float]] = [
            [1, 0, 0, 0],
            [2, 0, 0, 0],
            [0, 1, 0, 0],
            [1, 1, 0, 0],
        ]
        let query = VectorEncoding.encodeFloat32([1, 0, 0, 0])

        try queue.write { db in
            func makeTable(_ name: String, metric: DistanceMetric) throws -> [VectorMatch] {
                try db.create(table: name) { t in
                    t.autoIncrementedPrimaryKey("id")
                    t.column("v", .blob).notNull()
                }
                for vec in vectors {
                    try db.execute(
                        sql: "INSERT INTO \(name) (v) VALUES (?)",
                        arguments: [VectorEncoding.encodeFloat32(vec)]
                    )
                }
                try db.initVector(table: name, column: "v", options: VectorOptions(dimension: 4, distance: metric))
                return try db.vectorFullScan(table: name, column: "v", query: query, limit: 4)
            }

            // L2: [1,0,0,0] dist 0, [0,1,0,0] dist sqrt(2)
            let l2 = try makeTable("points_l2", metric: .l2)
            #expect(l2[0].rowid == 1)
            #expect(abs(l2[0].distance) < 1e-5)
            #expect(l2[3].rowid == 3)
            #expect(abs(l2[3].distance - sqrt(2.0)) < 1e-4)

            // Squared L2: [0,1,0,0] has squared distance 2.0
            let sqL2 = try makeTable("points_sql2", metric: .squaredL2)
            #expect(sqL2[0].rowid == 1)
            #expect(abs(sqL2[3].distance - 2.0) < 1e-4)

            // L1: [1,0,0,0] dist 0, [0,1,0,0] dist 2.0
            let l1 = try makeTable("points_l1", metric: .l1)
            #expect(l1[0].rowid == 1)
            #expect(abs(l1[0].distance) < 1e-5)
            #expect(l1[3].rowid == 3)
            #expect(abs(l1[3].distance - 2.0) < 1e-4)

            // Cosine (unnormalized): [1,0,0,0] and [2,0,0,0] both have cosine distance 0
            let cosine = try makeTable("points_cosine", metric: .cosine)
            #expect(Set([cosine[0].rowid, cosine[1].rowid]) == [1, 2])
            #expect(cosine[0].distance < 1e-5)
            #expect(cosine[1].distance < 1e-5)
            #expect(cosine[3].rowid == 3)

            // Dot product: [2,0,0,0] has the largest inner product (2.0), so smallest dot distance
            let dot = try makeTable("points_dot", metric: .dot)
            #expect(dot[0].rowid == 2)
        }
    }

    @Test("Empty table, limit exceeding row count, mutations, and re-quantization")
    func emptyMutationsAndRequantization() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        try queue.write { db in
            try db.create(table: "chunks") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }
            try db.initVector(
                table: "chunks",
                column: "embedding",
                options: VectorOptions(dimension: 16, type: .float32, distance: .cosine)
            )

            var q = [Float](repeating: 0, count: 16)
            q[0] = 1
            let query = VectorEncoding.encodeFloat32(q)

            // Empty table behavior
            #expect(try db.vectorFullScan(table: "chunks", column: "embedding", query: query, limit: 5).isEmpty)
            #expect(try db.quantizeVector(table: "chunks", column: "embedding") == 0)

            // Insert 3 rows and query with limit > row count
            for i in 0..<3 {
                var v = [Float](repeating: 0, count: 16)
                v[i] = 1
                try db.execute(sql: "INSERT INTO chunks (embedding) VALUES (?)", arguments: [VectorEncoding.encodeFloat32(v)])
            }

            let initial = try db.vectorFullScan(table: "chunks", column: "embedding", query: query, limit: 10)
            #expect(initial.count == 3)
            #expect(initial[0].rowid == 1)

            // Quantize with default options (.int8)
            #expect(try db.quantizeVector(table: "chunks", column: "embedding") == 3)
            let qInitial = try db.vectorQuantizeScan(table: "chunks", column: "embedding", query: query, limit: 1)
            #expect(qInitial.first?.rowid == 1)

            // Delete row 1 and update row 3 to match query exactly
            try db.execute(sql: "DELETE FROM chunks WHERE id = 1")
            try db.execute(sql: "UPDATE chunks SET embedding = ? WHERE id = 3", arguments: [query])

            let afterMutation = try db.vectorFullScan(table: "chunks", column: "embedding", query: query, limit: 10)
            #expect(afterMutation.count == 2)
            #expect(afterMutation[0].rowid == 3)
            #expect(afterMutation[0].distance < 1e-5)

            // Re-quantize reflects the updated row count and rankings
            #expect(try db.quantizeVector(table: "chunks", column: "embedding") == 2)
            let qAfter = try db.vectorQuantizeScan(table: "chunks", column: "embedding", query: query, limit: 1)
            #expect(qAfter.first?.rowid == 3)

            try db.cleanupQuantizedVector(table: "chunks", column: "embedding")
        }
    }

    @Test("TurboQuant 2-bit, 3-bit, and 1-bit quantization modes")
    func additionalQuantizationModes() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        let dim = 32
        try queue.write { db in
            try db.create(table: "corpus") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }

            for i in 0..<40 {
                var v = [Float](repeating: -0.1, count: dim)
                v[i % dim] = 1.0
                v[(i + 3) % dim] = 0.5
                try db.execute(
                    sql: "INSERT INTO corpus (embedding) VALUES (?)",
                    arguments: [VectorEncoding.encodeFloat32(VectorEncoding.normalized(v))]
                )
            }

            try db.initVector(
                table: "corpus",
                column: "embedding",
                options: VectorOptions(dimension: dim, type: .float32, distance: .cosine)
            )

            var q = [Float](repeating: -0.1, count: dim)
            q[2] = 1.0
            q[5] = 0.5
            let query = VectorEncoding.encodeFloat32(VectorEncoding.normalized(q))

            for qType: QuantizationType in [.turbo2, .turbo3, .oneBit] {
                let count = try db.quantizeVector(
                    table: "corpus",
                    column: "embedding",
                    options: QuantizeOptions(type: qType, maxMemoryMB: 8)
                )
                #expect(count == 40)

                let matches = try db.vectorQuantizeScan(table: "corpus", column: "embedding", query: query, limit: 5)
                #expect(matches.count == 5)
                try db.cleanupQuantizedVector(table: "corpus", column: "embedding")
            }
        }
    }

    @Test("Multiple tables and columns with distinct dimensions coexist in one database")
    func multipleVectorColumns() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        try queue.write { db in
            try db.create(table: "documents") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("title_vec", .blob).notNull()
                t.column("body_vec", .blob).notNull()
            }

            try db.execute(
                sql: "INSERT INTO documents (title_vec, body_vec) VALUES (?, ?)",
                arguments: [
                    VectorEncoding.encodeFloat32([1, 0, 0, 0]),
                    VectorEncoding.encodeFloat16([0, 0, 0, 0, 0, 0, 0, 1]),
                ]
            )
            try db.execute(
                sql: "INSERT INTO documents (title_vec, body_vec) VALUES (?, ?)",
                arguments: [
                    VectorEncoding.encodeFloat32([0, 1, 0, 0]),
                    VectorEncoding.encodeFloat16([1, 0, 0, 0, 0, 0, 0, 0]),
                ]
            )

            try db.initVector(
                table: "documents",
                column: "title_vec",
                options: VectorOptions(dimension: 4, type: .float32, distance: .cosine)
            )
            try db.initVector(
                table: "documents",
                column: "body_vec",
                options: VectorOptions(dimension: 8, type: .float16, distance: .l2)
            )

            let titleTop = try db.vectorFullScan(
                table: "documents",
                column: "title_vec",
                query: VectorEncoding.encodeFloat32([1, 0, 0, 0]),
                limit: 1
            )
            let bodyTop = try db.vectorFullScan(
                table: "documents",
                column: "body_vec",
                query: VectorEncoding.encodeFloat16([1, 0, 0, 0, 0, 0, 0, 0]),
                limit: 1
            )

            #expect(titleTop.first?.rowid == 1)
            #expect(bodyTop.first?.rowid == 2)
        }
    }

    @Test("DatabaseMigrator workflow with DatabasePool quantized concurrent reads")
    func migratorAndPoolQuantizedReads() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("grdb-vector-migrator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("migrated.sqlite").path
        var config = Configuration()
        config.enableSQLiteVector()
        let pool = try DatabasePool(path: dbPath, configuration: config)

        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_create_articles") { db in
            try db.create(table: "articles") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }
        }
        try migrator.migrate(pool)

        let dim = 16
        let options = VectorOptions(dimension: dim, type: .float32, distance: .cosine)

        try await pool.write { db in
            for i in 0..<24 {
                var v = [Float](repeating: 0.05, count: dim)
                v[i % dim] = 1.0
                try db.execute(
                    sql: "INSERT INTO articles (embedding) VALUES (?)",
                    arguments: [VectorEncoding.encodeFloat32(VectorEncoding.normalized(v))]
                )
            }
            try db.initVector(table: "articles", column: "embedding", options: options)
            let count = try db.quantizeVector(table: "articles", column: "embedding", options: QuantizeOptions(type: .int8))
            #expect(count == 24)
        }

        var target = [Float](repeating: 0.05, count: dim)
        target[3] = 1.0
        let query = VectorEncoding.encodeFloat32(VectorEncoding.normalized(target))

        try await withThrowingTaskGroup(of: [Int64].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await pool.read { db in
                        try db.initVector(table: "articles", column: "embedding", options: options)
                        let matches = try db.vectorQuantizeScan(table: "articles", column: "embedding", query: query, limit: 2)
                        return matches.map(\.rowid)
                    }
                }
            }

            for try await rowids in group {
                #expect(rowids.count == 2)
                #expect(rowids.contains(4) || rowids.contains(20))
            }
        }
    }

    @Test("Invalid table or uninitialized scan throws GRDB DatabaseError")
    func errorHandling() throws {
        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        try queue.write { db in
            #expect(throws: DatabaseError.self) {
                try db.initVector(
                    table: "nonexistent_table",
                    column: "embedding",
                    options: VectorOptions(dimension: 4)
                )
            }

            try db.create(table: "uninitialized") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("embedding", .blob).notNull()
            }

            #expect(throws: DatabaseError.self) {
                _ = try db.vectorFullScan(
                    table: "uninitialized",
                    column: "embedding",
                    query: VectorEncoding.encodeFloat32([1, 0, 0, 0]),
                    limit: 1
                )
            }
        }
    }

    @Test("TableRecord typed scans with SQLSpecificExpressible filters and FetchableRecord VectorMatch")
    func typedRecordScansAndFetchableMatch() throws {
        struct Note: Codable, FetchableRecord, PersistableRecord, TableRecord, Sendable, Equatable {
            static let databaseTableName = "typed_notes"
            var id: String
            var category: String
            // User column named `distance` verifies scan alias never collides with record columns.
            var distance: Double
            var embedding: Data
        }

        var config = Configuration()
        config.enableSQLiteVector()
        let queue = try DatabaseQueue(configuration: config)

        let dim = 16
        try queue.write { db in
            try db.create(table: Note.databaseTableName) { t in
                t.primaryKey("id", .text)
                t.column("category", .text).notNull()
                t.column("distance", .double).notNull()
                t.column("embedding", .blob).notNull()
            }

            func unitVector(_ primaryIndex: Int, secondary: Float = 0) -> Data {
                var v = [Float](repeating: 0, count: dim)
                v[primaryIndex] = 1
                if secondary != 0 {
                    v[(primaryIndex + 1) % dim] = secondary
                }
                return VectorEncoding.encodeFloat32(VectorEncoding.normalized(v))
            }

            let notes = [
                Note(id: "n1", category: "work", distance: 100.0, embedding: unitVector(0)),
                Note(id: "n2", category: "life", distance: 200.0, embedding: unitVector(0, secondary: 0.1)),
                Note(id: "n3", category: "work", distance: 300.0, embedding: unitVector(1)),
                Note(id: "n4", category: "work", distance: 400.0, embedding: unitVector(0, secondary: 0.3)),
            ]
            for note in notes {
                try note.insert(db)
            }

            try db.initVector(
                table: Note.databaseTableName,
                column: "embedding",
                options: VectorOptions(dimension: dim, type: .float32, distance: .cosine, normalized: true)
            )

            let query = unitVector(0)

            // Unfiltered TableRecord full scan
            let topAll = try db.vectorFullScan(Note.self, column: "embedding", query: query, limit: 2)
            #expect(topAll.map(\.record.id) == ["n1", "n2"])
            #expect(topAll[0].record.distance == 100.0)
            #expect(topAll[0].distance < 1e-5)

            // Filtered with GRDB Column expression
            let workOnly = try db.vectorFullScan(
                Note.self,
                column: "embedding",
                query: query,
                where: Column("category") == "work",
                limit: 2
            )
            #expect(workOnly.map(\.record.id) == ["n1", "n4"])
            #expect(workOnly[0].distance <= workOnly[1].distance)
            #expect(workOnly[1].record.distance == 400.0)

            // Filtered with GRDB SQL interpolation
            let sqlFiltered = try db.vectorFullScan(
                Note.self,
                column: "embedding",
                query: query,
                where: SQL("category = \("work") AND distance >= \(250.0)"),
                limit: 2
            )
            #expect(sqlFiltered.map(\.record.id) == ["n4", "n3"])

            // Quantized TableRecord scan with and without filter
            #expect(try db.quantizeVector(table: Note.databaseTableName, column: "embedding") == 4)
            let qWork = try db.vectorQuantizeScan(
                Note.self,
                column: "embedding",
                query: query,
                where: Column("category") == "work",
                limit: 2
            )
            #expect(qWork.map(\.record.id) == ["n1", "n4"])

            // VectorMatch conforms to FetchableRecord directly (supports cursor streaming)
            let cursor = try VectorMatch.fetchCursor(
                db,
                sql: "SELECT rowid, distance FROM vector_full_scan(?, ?, ?, ?)",
                arguments: [Note.databaseTableName, "embedding", query, 2]
            )
            var streamed: [VectorMatch] = []
            while let match = try cursor.next() {
                streamed.append(match)
            }
            #expect(streamed.map(\.rowid) == [1, 2])
        }
    }
}
