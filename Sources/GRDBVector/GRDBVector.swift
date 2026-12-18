import Foundation
import GRDB
@_exported import SQLiteVector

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
        let rows = try Row.fetchAll(
            self,
            sql: "SELECT rowid, distance FROM vector_full_scan(?, ?, ?, ?)",
            arguments: [table, column, query, limit]
        )
        return rows.map { VectorMatch(rowid: $0["rowid"], distance: $0["distance"]) }
    }

    func vectorQuantizeScan(
        table: String,
        column: String,
        query: Data,
        limit: Int
    ) throws -> [VectorMatch] {
        let rows = try Row.fetchAll(
            self,
            sql: "SELECT rowid, distance FROM vector_quantize_scan(?, ?, ?, ?)",
            arguments: [table, column, query, limit]
        )
        return rows.map { VectorMatch(rowid: $0["rowid"], distance: $0["distance"]) }
    }
}
