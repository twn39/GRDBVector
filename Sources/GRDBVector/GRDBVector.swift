import Foundation
import GRDB
@_exported import SQLiteVector

extension VectorMatch: FetchableRecord {}

public extension Configuration {
    mutating func enableSQLiteVector() {
        prepareDatabase { db in
            try SQLiteVector.register(on: db.sqliteConnection)
        }
    }
}

public extension Database {
    func sqliteVectorVersion() throws -> String {
        try String.fetchOne(self, sql: "SELECT vector_version()") ?? ""
    }

    func sqliteVectorBackend() throws -> String {
        try String.fetchOne(self, sql: "SELECT vector_backend()") ?? ""
    }

    func sqliteVectorTurboQuantBackend() throws -> String {
        try String.fetchOne(self, sql: "SELECT vector_turboquant_backend()") ?? ""
    }

    /// Initializes vector metadata for `(table, column)` on this connection; idempotent per connection.
    func initVector(
        table: String,
        column: String,
        options: VectorOptions
    ) throws {
        try execute(
            sql: "SELECT vector_init(?, ?, ?)",
            arguments: [table, column, options.sqlOptionString]
        )
    }

    @discardableResult
    func quantizeVector(
        table: String,
        column: String,
        options: QuantizeOptions = QuantizeOptions()
    ) throws -> Int {
        try Int.fetchOne(
            self,
            sql: "SELECT vector_quantize(?, ?, ?)",
            arguments: [table, column, options.sqlOptionString]
        ) ?? 0
    }

    func preloadQuantizedVector(table: String, column: String) throws {
        try execute(
            sql: "SELECT vector_quantize_preload(?, ?)",
            arguments: [table, column]
        )
    }

    func cleanupQuantizedVector(table: String, column: String) throws {
        try execute(
            sql: "SELECT vector_quantize_cleanup(?, ?)",
            arguments: [table, column]
        )
    }

    func quantizedVectorMemory(table: String, column: String) throws -> Int64 {
        try Int64.fetchOne(
            self,
            sql: "SELECT vector_quantize_memory(?, ?)",
            arguments: [table, column]
        ) ?? 0
    }

    func vectorFullScan(
        table: String,
        column: String,
        query: Data,
        limit: Int
    ) throws -> [VectorMatch] {
        try VectorMatch.fetchAll(
            self,
            sql: "SELECT rowid, distance FROM vector_full_scan(?, ?, ?, ?)",
            arguments: [table, column, query, limit]
        )
    }

    func vectorQuantizeScan(
        table: String,
        column: String,
        query: Data,
        limit: Int
    ) throws -> [VectorMatch] {
        try VectorMatch.fetchAll(
            self,
            sql: "SELECT rowid, distance FROM vector_quantize_scan(?, ?, ?, ?)",
            arguments: [table, column, query, limit]
        )
    }

    func vectorFullScan<Record: TableRecord & FetchableRecord>(
        _ type: Record.Type = Record.self,
        column: String,
        query: Data,
        where filter: (any SQLSpecificExpressible)? = nil,
        limit: Int
    ) throws -> [(record: Record, distance: Double)] {
        try vectorRecordScan(
            type,
            scanFunction: "vector_full_scan",
            column: column,
            query: query,
            where: filter,
            limit: limit
        )
    }

    func vectorQuantizeScan<Record: TableRecord & FetchableRecord>(
        _ type: Record.Type = Record.self,
        column: String,
        query: Data,
        where filter: (any SQLSpecificExpressible)? = nil,
        limit: Int
    ) throws -> [(record: Record, distance: Double)] {
        try vectorRecordScan(
            type,
            scanFunction: "vector_quantize_scan",
            column: column,
            query: query,
            where: filter,
            limit: limit
        )
    }
}

private extension Database {
    func vectorRecordScan<Record: TableRecord & FetchableRecord>(
        _ type: Record.Type,
        scanFunction: String,
        column: String,
        query: Data,
        where filter: (any SQLSpecificExpressible)?,
        limit: Int
    ) throws -> [(record: Record, distance: Double)] {
        let table = Record.databaseTableName
        let rowidAlias = "__grdb_vector_rowid"
        let distanceAlias = "__grdb_vector_distance"
        let sql: SQL
        if let filter {
            sql = """
                SELECT \(columnsOf: Record.self), _v.\(identifier: distanceAlias)
                FROM \(Record.self)
                JOIN (
                    SELECT rowid AS \(identifier: rowidAlias), distance AS \(identifier: distanceAlias)
                    FROM \(sql: scanFunction)(\(table), \(column), \(query))
                ) AS _v ON \(Record.self).rowid = _v.\(identifier: rowidAlias)
                WHERE (\(filter.sqlExpression))
                ORDER BY _v.\(identifier: distanceAlias)
                LIMIT \(limit)
                """
        } else {
            sql = """
                SELECT \(columnsOf: Record.self), _v.\(identifier: distanceAlias)
                FROM \(Record.self)
                JOIN (
                    SELECT rowid AS \(identifier: rowidAlias), distance AS \(identifier: distanceAlias)
                    FROM \(sql: scanFunction)(\(table), \(column), \(query), \(limit))
                ) AS _v ON \(Record.self).rowid = _v.\(identifier: rowidAlias)
                ORDER BY _v.\(identifier: distanceAlias)
                """
        }

        let cursor = try SQLRequest<Row>(literal: sql).fetchCursor(self)
        var results: [(record: Record, distance: Double)] = []
        results.reserveCapacity(max(0, min(limit, 64)))
        while let row = try cursor.next() {
            let record = try Record(row: row)
            let distance: Double = row[distanceAlias]
            results.append((record: record, distance: distance))
        }
        return results
    }
}
