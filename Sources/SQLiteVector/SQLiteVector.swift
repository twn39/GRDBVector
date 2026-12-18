import CSQLiteVector
import Foundation
import os

public enum SQLiteVectorError: Error, LocalizedError, Sendable, Equatable {
    case missingConnection
    case registrationFailed(code: Int32, message: String?)

    public var errorDescription: String? {
        switch self {
        case .missingConnection:
            return "SQLite connection pointer is nil."
        case let .registrationFailed(code, message):
            if let message, !message.isEmpty {
                return "sqlite3_vector_init failed (\(code)): \(message)"
            }
            return "sqlite3_vector_init failed with SQLite code \(code)."
        }
    }
}

public enum SQLiteVector {
    // Serializes upstream global dispatch-table and mutex setup across concurrent pool connections.
    private static let registrationLock = OSAllocatedUnfairLock()

    public static func register(on connection: OpaquePointer?) throws(SQLiteVectorError) {
        guard let connection else {
            throw .missingConnection
        }

        registrationLock.lock()
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_vector_init(connection, &errMsg, nil)
        registrationLock.unlock()

        defer {
            if let errMsg {
                sqlite3_free(errMsg)
            }
        }
        guard rc == SQLITE_OK else {
            throw .registrationFailed(code: rc, message: errMsg.map { String(cString: $0) })
        }
    }
}
