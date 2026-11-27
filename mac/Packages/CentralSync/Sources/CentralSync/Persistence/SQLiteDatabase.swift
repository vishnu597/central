import CentralCore
import Foundation
import SQLite3

public struct SQLiteError: Error, CustomStringConvertible, Sendable {
    public let code: Int32
    public let message: String
    public var description: String { "SQLite error \(code): \(message)" }
}

enum SQLiteValue {
    case text(String)
    case blob(Data)
    case integer(Int64)
    case real(Double)
    case null
}

/// Minimal wrapper over the system SQLite. Not thread-safe; callers serialize access.
final class SQLiteDatabase {
    private let handle: OpaquePointer

    private static var transient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    init(path: String) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let result = sqlite3_open_v2(path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            if let db { sqlite3_close_v2(db) }
            throw SQLiteError(code: result, message: message)
        }
        handle = db
        sqlite3_busy_timeout(db, 5_000)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    private func error(_ code: Int32) -> SQLiteError {
        SQLiteError(code: code, message: String(cString: sqlite3_errmsg(handle)))
    }

    func execute(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        if result != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errorMessage)
            throw SQLiteError(code: result, message: message)
        }
    }

    private func prepare(_ sql: String, _ bindings: [SQLiteValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw error(result) }
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let bindResult: Int32
            switch value {
            case .text(let text):
                bindResult = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .blob(let data):
                bindResult = data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(buffer.count), Self.transient)
                }
            case .integer(let value):
                bindResult = sqlite3_bind_int64(statement, index, value)
            case .real(let value):
                bindResult = sqlite3_bind_double(statement, index, value)
            case .null:
                bindResult = sqlite3_bind_null(statement, index)
            }
            if bindResult != SQLITE_OK {
                sqlite3_finalize(statement)
                throw error(bindResult)
            }
        }
        return statement
    }

    func run(_ sql: String, _ bindings: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, bindings)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw error(result) }
    }

    /// Returns the first column of each row as a blob.
    func queryBlobs(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> [Data] {
        let statement = try prepare(sql, bindings)
        defer { sqlite3_finalize(statement) }
        var rows: [Data] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw error(result) }
            let count = Int(sqlite3_column_bytes(statement, 0))
            if let bytes = sqlite3_column_blob(statement, 0), count > 0 {
                rows.append(Data(bytes: bytes, count: count))
            } else {
                rows.append(Data())
            }
        }
        return rows
    }

    func queryInt(_ sql: String) throws -> Int64 {
        let statement = try prepare(sql, [])
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else { throw error(result) }
        return sqlite3_column_int64(statement, 0)
    }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
