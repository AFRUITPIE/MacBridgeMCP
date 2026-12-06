import Foundation
import SQLite3

/// A minimal read-only SQLite connection. Not thread-safe: use one per operation,
/// on a queue that isn't Swift's cooperative pool.
final class SQLiteDatabase {
    enum Failure: Error, Equatable {
        case denied, missing, busy, unreadable, incompatible
    }

    enum Value {
        case text(String)
        case int(Int64)
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String? {
            guard let pointer = sqlite3_column_text(statement, column) else { return nil }
            return String(decoding: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
        }

        func int(_ column: Int32) -> Int64? {
            sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
        }

        /// Blobs larger than `maxBytes` are skipped.
        func blob(_ column: Int32, maxBytes: Int = 2_000_000) -> Data? {
            // sqlite3_column_blob must be called before sqlite3_column_bytes.
            guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
            let size = Int(sqlite3_column_bytes(statement, column))
            guard (1...maxBytes).contains(size) else { return nil }
            return Data(bytes: bytes, count: size)
        }
    }

    private let handle: OpaquePointer

    init(readOnly url: URL) throws(Failure) {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let handle else {
            let failure = Self.failure(result, handle)
            if let handle { sqlite3_close(handle) }
            throw failure
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 1_000)
    }

    deinit { sqlite3_close(handle) }

    /// Runs `sql`, calling `row` until it returns false or rows run out.
    func query(_ sql: String, _ bindings: [Value] = [], row: (Row) throws -> Bool) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw Self.failure(prepared, handle) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            let position = Int32(index + 1)
            let result = switch value {
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, transient)
            case .int(let number): sqlite3_bind_int64(statement, position, number)
            }
            guard result == SQLITE_OK else { throw Self.failure(result, handle) }
        }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw Self.failure(step, handle) }
            if try !row(Row(statement: statement)) { return }
        }
    }

    private static func failure(_ result: Int32, _ handle: OpaquePointer?) -> Failure {
        switch result & 0xFF {
        case SQLITE_PERM, SQLITE_AUTH:
            return .denied
        case SQLITE_CANTOPEN, SQLITE_IOERR, SQLITE_READONLY:
            switch sqlite3_system_errno(handle) {
            case EACCES, EPERM: return .denied
            case ENOENT where result & 0xFF == SQLITE_CANTOPEN: return .missing
            default: return .unreadable
            }
        case SQLITE_BUSY, SQLITE_LOCKED:
            return .busy
        case SQLITE_ERROR, SQLITE_SCHEMA, SQLITE_NOTADB, SQLITE_CORRUPT:
            return .incompatible
        default:
            return .unreadable
        }
    }
}

/// Runs blocking work on a serial queue so it never stalls Swift's cooperative thread pool.
struct BlockingQueue: Sendable {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    func submit(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }
}
