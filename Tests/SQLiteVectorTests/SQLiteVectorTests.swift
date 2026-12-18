import Foundation
import SQLite3
import Testing
@testable import SQLiteVector

@Suite("SQLiteVector Core Tests")
struct SQLiteVectorTests {
    @Test("Register extension on raw sqlite3 connection and query version/backend")
    func registerOnRawConnection() throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(":memory:", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        try SQLiteVector.register(on: db)
        // Idempotent second registration on the same connection.
        try SQLiteVector.register(on: db)

        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "SELECT vector_version(), vector_backend()", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)

        let version = String(cString: sqlite3_column_text(stmt, 0))
        let backend = String(cString: sqlite3_column_text(stmt, 1))
        #expect(version == "1.2.0")
        #expect(!backend.isEmpty)
        #if arch(arm64)
        #expect(backend == "NEON")
        #endif
    }

    @Test("Registering on nil pointer throws typed SQLiteVectorError.missingConnection")
    func registerNilConnectionThrows() {
        #expect(throws: SQLiteVectorError.missingConnection) {
            try SQLiteVector.register(on: nil)
        }

        do {
            try SQLiteVector.register(on: nil)
            Issue.record("Expected missingConnection error")
        } catch {
            let typed: SQLiteVectorError = error
            #expect(typed == .missingConnection)
        }
    }

    @Test("SQLiteVectorError descriptions and equality")
    func errorDescriptions() {
        #expect(SQLiteVectorError.missingConnection.errorDescription == "SQLite connection pointer is nil.")

        let withMessage = SQLiteVectorError.registrationFailed(code: 1, message: "init boom")
        #expect(withMessage.errorDescription == "sqlite3_vector_init failed (1): init boom")

        let withoutMessage = SQLiteVectorError.registrationFailed(code: 21, message: nil)
        #expect(withoutMessage.errorDescription == "sqlite3_vector_init failed with SQLite code 21.")

        let emptyMessage = SQLiteVectorError.registrationFailed(code: 5, message: "")
        #expect(emptyMessage.errorDescription == "sqlite3_vector_init failed with SQLite code 5.")

        #expect(withMessage != withoutMessage)
        #expect(withoutMessage == SQLiteVectorError.registrationFailed(code: 21, message: nil))
    }

    @Test("Registration is isolated per connection and does not pollute other connections")
    func perConnectionIsolation() throws {
        var registeredDB: OpaquePointer?
        var plainDB: OpaquePointer?
        #expect(sqlite3_open(":memory:", &registeredDB) == SQLITE_OK)
        #expect(sqlite3_open(":memory:", &plainDB) == SQLITE_OK)
        defer {
            sqlite3_close(registeredDB)
            sqlite3_close(plainDB)
        }

        try SQLiteVector.register(on: registeredDB)

        var okStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(registeredDB, "SELECT vector_version(), vector_turboquant_backend()", -1, &okStmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(okStmt) }
        #expect(sqlite3_step(okStmt) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(okStmt, 0)) == "1.2.0")
        #expect(!String(cString: sqlite3_column_text(okStmt, 1)).isEmpty)

        var failStmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(plainDB, "SELECT vector_version()", -1, &failStmt, nil)
        defer { sqlite3_finalize(failStmt) }
        #expect(rc != SQLITE_OK)
    }

    @Test("Concurrent registration across separate raw connections is thread-safe")
    func concurrentRawRegistration() async throws {
        let versions = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    var db: OpaquePointer?
                    guard sqlite3_open(":memory:", &db) == SQLITE_OK else {
                        throw SQLiteVectorError.missingConnection
                    }
                    defer { sqlite3_close(db) }

                    try SQLiteVector.register(on: db)

                    var stmt: OpaquePointer?
                    guard sqlite3_prepare_v2(db, "SELECT vector_version()", -1, &stmt, nil) == SQLITE_OK else {
                        throw SQLiteVectorError.registrationFailed(code: sqlite3_errcode(db), message: nil)
                    }
                    defer { sqlite3_finalize(stmt) }
                    guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else {
                        throw SQLiteVectorError.registrationFailed(code: SQLITE_ERROR, message: "missing row")
                    }
                    return String(cString: ptr)
                }
            }

            var results: [String] = []
            for try await version in group {
                results.append(version)
            }
            return results
        }

        #expect(versions.count == 16)
        #expect(Set(versions) == ["1.2.0"])
    }

    @Test("Float32 and Float16 encoding round-trip and L2 normalization")
    func encodingAndNormalization() {
        let raw: [Float] = [3.0, 4.0, 0.0, -5.0]
        let f32Data = VectorEncoding.encodeFloat32(raw)
        #expect(f32Data.count == raw.count * 4)
        #expect(VectorEncoding.decodeFloat32(f32Data) == raw)

        let f16Data = VectorEncoding.encodeFloat16(raw)
        #expect(f16Data.count == raw.count * 2)
        let decoded16 = VectorEncoding.decodeFloat16(f16Data)
        #expect(decoded16.count == raw.count)
        for (a, b) in zip(raw, decoded16) {
            #expect(abs(a - b) < 1e-2)
        }

        let norm = VectorEncoding.normalized([3.0, 4.0])
        #expect(abs(norm[0] - 0.6) < 1e-6)
        #expect(abs(norm[1] - 0.8) < 1e-6)

        #expect(VectorEncoding.normalized([]).isEmpty)
        #expect(VectorEncoding.normalized([0.0, 0.0]) == [0.0, 0.0])
        #expect(VectorEncoding.normalized([.infinity, 1.0]) == [.infinity, 1.0])
        #expect(VectorEncoding.encodeFloat32([]).isEmpty)
        #expect(VectorEncoding.encodeFloat16([]).isEmpty)
        #expect(VectorEncoding.decodeFloat32(Data()).isEmpty)
        #expect(VectorEncoding.decodeFloat16(Data()).isEmpty)
    }

    @Test("Encoding handles sliced Data, unaligned byte lengths, and high dimensions")
    func encodingEdgeCases() {
        // Unaligned byte buffers truncate cleanly to whole elements.
        #expect(VectorEncoding.decodeFloat32(Data([1, 2, 3])).isEmpty)
        #expect(VectorEncoding.decodeFloat16(Data([1])).isEmpty)

        var paddedF32 = VectorEncoding.encodeFloat32([1.5, -2.25])
        paddedF32.append(contentsOf: [0xAA, 0xBB])
        #expect(VectorEncoding.decodeFloat32(paddedF32) == [1.5, -2.25])

        var paddedF16 = VectorEncoding.encodeFloat16([1.5, -2.25])
        paddedF16.append(0xFF)
        let decodedPadded16 = VectorEncoding.decodeFloat16(paddedF16)
        #expect(decodedPadded16.count == 2)
        #expect(abs(decodedPadded16[0] - 1.5) < 1e-2)
        #expect(abs(decodedPadded16[1] - (-2.25)) < 1e-2)

        // Sliced Data with non-zero startIndex decodes accurately.
        let fullF32 = VectorEncoding.encodeFloat32([10, 20, 30, 40])
        let sliceF32 = fullF32[4..<12]
        #expect(VectorEncoding.decodeFloat32(sliceF32) == [20, 30])

        let fullF16 = VectorEncoding.encodeFloat16([10, 20, 30, 40])
        let sliceF16 = fullF16[2..<6]
        let decodedSlice16 = VectorEncoding.decodeFloat16(sliceF16)
        #expect(decodedSlice16.count == 2)
        #expect(abs(decodedSlice16[0] - 20) < 1e-1)
        #expect(abs(decodedSlice16[1] - 30) < 1e-1)

        // High-dimensional vector normalization yields unit L2 norm.
        let highDim = (0..<768).map { Float($0 % 17 - 8) * 0.25 }
        let normalizedHighDim = VectorEncoding.normalized(highDim)
        let normSquared = normalizedHighDim.reduce(Float(0)) { $0 + $1 * $1 }
        #expect(abs(normSquared - 1.0) < 1e-5)

        let roundTripped16 = VectorEncoding.decodeFloat16(VectorEncoding.encodeFloat16(normalizedHighDim))
        #expect(roundTripped16.count == 768)
        for (a, b) in zip(normalizedHighDim, roundTripped16) {
            #expect(abs(a - b) < 1e-2)
        }
    }

    @Test("Option strings serialize expected keys, defaults, CaseIterable, and Codable")
    func optionFormatting() throws {
        let defaultOpts = VectorOptions(dimension: 128)
        #expect(defaultOpts.sqlOptionString == "type=FLOAT32,dimension=128,distance=COSINE")

        let opts = VectorOptions(dimension: 384, type: .float32, distance: .cosine, normalized: true, maxMemoryMB: 32)
        #expect(opts.sqlOptionString == "type=FLOAT32,dimension=384,distance=COSINE,normalized=1,max_memory=32MB")

        #expect(VectorType.allCases.count == 6)
        #expect(DistanceMetric.allCases.count == 6)
        #expect(QuantizationType.allCases.count == 6)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(VectorOptions.self, from: encoder.encode(opts)) == opts)
        let qOpts = QuantizeOptions(type: .turbo4, maxMemoryMB: 16)
        #expect(try decoder.decode(QuantizeOptions.self, from: encoder.encode(qOpts)) == qOpts)
        let sampleMatch = VectorMatch(rowid: 7, distance: 0.25)
        #expect(try decoder.decode(VectorMatch.self, from: encoder.encode(sampleMatch)) == sampleMatch)

        let allTypes: [(VectorType, String)] = [
            (.float32, "FLOAT32"),
            (.float16, "FLOAT16"),
            (.bfloat16, "FLOATB16"),
            (.int8, "INT8"),
            (.uint8, "UINT8"),
            (.oneBit, "1BIT"),
        ]
        for (type, raw) in allTypes {
            #expect(VectorOptions(dimension: 16, type: type).sqlOptionString.contains("type=\(raw)"))
        }

        let allMetrics: [(DistanceMetric, String)] = [
            (.l2, "L2"),
            (.squaredL2, "SQUARED_L2"),
            (.l1, "L1"),
            (.cosine, "COSINE"),
            (.dot, "DOT"),
            (.hamming, "HAMMING"),
        ]
        for (metric, raw) in allMetrics {
            #expect(VectorOptions(dimension: 16, distance: metric).sqlOptionString.contains("distance=\(raw)"))
        }

        let defaultQOpts = QuantizeOptions()
        #expect(defaultQOpts.type == .int8)
        #expect(defaultQOpts.maxMemoryMB == nil)
        #expect(defaultQOpts.sqlOptionString == "qtype=INT8")

        let allQTypes: [(QuantizationType, String)] = [
            (.int8, "INT8"),
            (.uint8, "UINT8"),
            (.oneBit, "1BIT"),
            (.turbo2, "TURBO2"),
            (.turbo3, "TURBO3"),
            (.turbo4, "TURBO4"),
        ]
        for (qType, raw) in allQTypes {
            #expect(QuantizeOptions(type: qType).sqlOptionString == "qtype=\(raw)")
        }

        #expect(qOpts.sqlOptionString == "qtype=TURBO4,max_memory=16MB")

        let matchA = VectorMatch(rowid: 42, distance: 0.125)
        let matchB = VectorMatch(rowid: 42, distance: 0.125)
        let matchC = VectorMatch(rowid: 43, distance: 0.125)
        #expect(matchA == matchB)
        #expect(matchA != matchC)
        #expect(Set([matchA, matchB, matchC]).count == 2)
    }
}
