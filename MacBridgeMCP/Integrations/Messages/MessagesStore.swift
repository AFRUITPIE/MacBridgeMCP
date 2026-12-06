import Foundation
import SQLite3

/// Reads the local Messages store through a fresh, read-only SQLite connection per operation.
/// Blocking SQLite work runs on a dedicated serial queue so it never stalls Swift's cooperative pool.
/// The schema is private to Messages; keep all SQL queries and archive parsing in this file.
final class MessagesStore: Sendable {
    private let url: URL
    private let queue = DispatchQueue(
        label: "\(MacBridgeIPC.appBundleIdentifier).messages.sqlite",
        qos: .userInitiated
    )

    init(
        url: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db")
    ) {
        self.url = url
    }

    struct Conversation: Sendable, Equatable {
        let guid: String
        let displayName: String?
        let identifier: String?
        let participants: [String]
        let lastMessageDate: Date?

        var name: String { displayName ?? fallbackName }

        private var fallbackName: String {
            participants.isEmpty ? (identifier ?? "Conversation") : participants.joined(separator: ", ")
        }

        func title(using names: [String: String]) -> String {
            if let displayName { return displayName }
            let labels = participants.map { names[$0] ?? $0 }
            guard labels.count > 1, let last = labels.last else { return labels.first ?? fallbackName }
            return labels.dropLast().joined(separator: ", ") + " & " + last
        }
    }

    struct Message: Sendable, Equatable {
        let guid: String
        let date: Date?
        let sender: String?
        let fromMe: Bool
        let body: String?
    }

    enum StoreError: Error, Sendable {
        case denied, missing, busy, unreadable, incompatible
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func permission() async -> PermissionState {
        let url = self.url
        return (try? await run {
            do {
                let db = try Connection(url: url)
                try db.query("PRAGMA schema_version") { _ in false }
                return PermissionState.authorized
            } catch StoreError.denied {
                return .denied
            } catch StoreError.busy {
                return .authorized
            } catch {
                return .unavailable
            }
        }) ?? .unavailable
    }

    /// A nil scope is used only by the local Settings resource picker.
    func conversations(shared: Set<String>? = nil) async throws -> [Conversation] {
        let url = self.url
        return try await run {
            let db = try Connection(url: url)
            let scope = shared.map { _ in "AND c.guid IN (SELECT value FROM json_each(?))" } ?? ""
            let bindings = shared.map { [Binding.text(JSONValue.strings($0.sorted()).compactString)] } ?? []
            var items: [Conversation] = []
            try db.query("""
                SELECT c.guid, c.display_name, c.chat_identifier, (
                    SELECT group_concat(participant, char(31)) FROM (
                        SELECT DISTINCT h.id AS participant
                        FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
                        WHERE chj.chat_id = c.ROWID
                    )
                ) AS participants, (
                    SELECT max(\(Self.timestamp))
                    FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
                    WHERE cmj.chat_id = c.ROWID AND m.service COLLATE NOCASE = 'iMessage'
                      AND \(Self.userMessage)
                ) AS last_message
                FROM chat c
                WHERE c.guid <> '' \(scope) AND (
                    c.service_name COLLATE NOCASE = 'iMessage' OR c.guid LIKE 'iMessage;%'
                    OR EXISTS (
                        SELECT 1 FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
                        WHERE cmj.chat_id = c.ROWID AND m.service COLLATE NOCASE = 'iMessage'
                    )
                )
                ORDER BY last_message DESC, coalesce(nullif(c.display_name, ''), participants, c.chat_identifier) COLLATE NOCASE, c.guid
                """, bindings) { row in
                guard let guid = row.text(0) else { return true }
                var participants = (row.text(3)?.split(separator: "\u{1F}").map(String.init) ?? []).sorted()
                if participants.isEmpty,
                   let handle = row.text(2),
                   handle.contains("@") || handle.hasPrefix("+") || handle.first?.isNumber == true {
                    participants = [handle]
                }
                let displayName = row.text(1)?.trimmingCharacters(in: .whitespacesAndNewlines)
                items.append(Conversation(
                    guid: guid,
                    displayName: displayName.flatMap { $0.isEmpty ? nil : $0 },
                    identifier: row.text(2),
                    participants: participants,
                    lastMessageDate: Self.date(fromNanoseconds: row.int64(4))
                ))
                return true
            }
            return items
        }
    }

    /// The Messages database stores Apple-epoch timestamps in nanoseconds, with seconds in older rows.
    private static let timestamp = "(CASE WHEN abs(m.date) < 10000000000 THEN m.date * 1000000000 ELSE m.date END)"
    private static let userMessage = """
        m.guid <> '' AND coalesce(m.is_system_message, 0) = 0
        AND coalesce(m.item_type, 0) = 0 AND coalesce(m.associated_message_type, 0) = 0
        """
    private static let messageScope = """
        FROM chat c JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        JOIN message m ON m.ROWID = cmj.message_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE c.guid = ? AND m.service COLLATE NOCASE = 'iMessage'
          AND \(MessagesStore.userMessage)
        """

    func search(
        conversation: String,
        after: Date?,
        before: Date?,
        fromMe: Bool?,
        query: String?,
        offset: Int,
        limit: Int
    ) async throws -> [Message] {
        let url = self.url
        return try await run {
            let db = try Connection(url: url)
            let time = Self.timestamp
            let bodyColumns = query == nil ? "NULL, NULL" : "m.text, m.attributedBody"
            var sql = """
                SELECT m.guid, \(time), h.id, m.is_from_me, \(bodyColumns)
                \(Self.messageScope)
                """
            var bindings: [Binding] = [.text(conversation)]
            if let after {
                sql += " AND \(time) >= ?"
                bindings.append(.int64(Self.nanoseconds(from: after)))
            }
            if let before {
                sql += " AND \(time) < ?"
                bindings.append(.int64(Self.nanoseconds(from: before)))
            }
            if let fromMe {
                sql += " AND m.is_from_me = ?"
                bindings.append(.int64(fromMe ? 1 : 0))
            }
            sql += " ORDER BY \(time) DESC, m.ROWID DESC"
            if query == nil {
                sql += " LIMIT ? OFFSET ?"
                bindings += [.int64(Int64(limit)), .int64(Int64(offset))]
            }

            var items: [Message] = []
            var remainingOffset = query == nil ? 0 : offset
            try db.query(sql, bindings) { row in
                if let query, Self.body(row)?.localizedStandardContains(query) != true { return true }
                if remainingOffset > 0 {
                    remainingOffset -= 1
                } else if let item = Self.message(row, body: nil) {
                    items.append(item)
                }
                return items.count < limit
            }
            return items
        }
    }

    func message(conversation: String, guid: String) async throws -> Message? {
        let url = self.url
        return try await run {
            let db = try Connection(url: url)
            var item: Message?
            try db.query("""
                SELECT m.guid, \(Self.timestamp), h.id, m.is_from_me, m.text, m.attributedBody
                \(Self.messageScope) AND m.guid = ? LIMIT 1
                """, [.text(conversation), .text(guid)]) { row in
                item = Self.message(row, body: Self.body(row))
                return false
            }
            return item
        }
    }

    private static func message(_ row: Row, body: String?) -> Message? {
        guard let guid = row.text(0) else { return nil }
        let fromMe = row.int64(3) == 1
        return Message(
            guid: guid,
            date: date(fromNanoseconds: row.int64(1)),
            sender: fromMe ? nil : row.text(2),
            fromMe: fromMe,
            body: body
        )
    }

    private static func nanoseconds(from date: Date) -> Int64 {
        let scaled = (date.timeIntervalSinceReferenceDate * 1_000_000_000).rounded()
        if scaled >= Double(Int64.max) { return Int64.max }
        if scaled <= Double(Int64.min) { return Int64.min }
        return Int64(scaled)
    }

    private static func date(fromNanoseconds nanoseconds: Int64?) -> Date? {
        guard let nanoseconds, nanoseconds > 0 else { return nil }
        let seconds = Double(nanoseconds / 1_000_000_000)
        let remainder = Double(nanoseconds % 1_000_000_000) / 1_000_000_000
        return Date(timeIntervalSinceReferenceDate: seconds + remainder)
    }

    private static func body(_ row: Row) -> String? {
        let text = row.text(4).flatMap { $0.isEmpty ? nil : $0 } ?? row.blob(5).flatMap(decodeAttributedBody)
        let plainText = text?.replacingOccurrences(of: "\u{FFFC}", with: "")
        return plainText.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Extracts only the length-prefixed UTF-8 string payload from a known `NSAttributedString`
    /// typedstream layout (supporting both `NSString` and `NSMutableString`). This avoids
    /// instantiating archived Objective-C classes or decoding arbitrary attributes.
    static func decodeAttributedBody(_ data: Data) -> String? {
        let header = Data([4, 11] + Array("streamtyped".utf8))
        let attributedClass = Data("NSAttributedString".utf8)
        // Matches both `...0x84, 0x84, 8, "NSString", 1, 0x94, 0x84, 1, 0x2b`
        // and `...NSMutableString, 0x84, 8, "NSString", 1, 0x94, 0x84, 1, 0x2b`.
        let stringMarker = Data([0x84, 8] + Array("NSString".utf8) + [1, 0x94, 0x84, 1, 0x2b])
        let prefix = data.prefix(256)
        guard prefix.starts(with: header),
              let root = prefix.range(of: attributedClass),
              let string = prefix.range(of: stringMarker, in: root.upperBound..<prefix.endIndex),
              string.upperBound < data.endIndex else { return nil }

        var index = string.upperBound
        let first = data[index]
        index += 1
        let length: Int
        switch first {
        case 0x81, 0x82:
            let byteCount = first == 0x81 ? 2 : 4
            guard data.endIndex - index >= byteCount else { return nil }
            length = (0..<byteCount).reduce(0) { $0 | (Int(data[index + $1]) << ($1 * 8)) }
            index += byteCount
        case 0...127:
            length = Int(first)
        default:
            return nil
        }
        guard length <= data.endIndex - index else { return nil }
        return String(data: data[index..<(index + length)], encoding: .utf8)
    }

    private enum Binding {
        case text(String)
        case int64(Int64)
    }

    private struct Row {
        let statement: OpaquePointer

        func text(_ index: Int32) -> String? {
            guard let pointer = sqlite3_column_text(statement, index) else { return nil }
            let bytes = UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, index)))
            return String(decoding: bytes, as: UTF8.self)
        }

        func int64(_ index: Int32) -> Int64? {
            sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, index)
        }

        func blob(_ index: Int32) -> Data? {
            // SQLite requires calling sqlite3_column_blob BEFORE sqlite3_column_bytes.
            guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
            let size = Int(sqlite3_column_bytes(statement, index))
            guard (1...2_000_000).contains(size) else { return nil }
            return Data(bytes: bytes, count: size)
        }
    }

    private final class Connection {
        private let db: OpaquePointer

        init(url: URL) throws {
            var db: OpaquePointer?
            let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
            guard result == SQLITE_OK, let db else {
                defer { if let db { sqlite3_close(db) } }
                throw Self.error(result, db: db)
            }
            self.db = db
            sqlite3_busy_timeout(db, 1_000)
        }

        deinit { sqlite3_close(db) }

        func query(_ sql: String, _ bindings: [Binding] = [], row handler: (Row) throws -> Bool) throws {
            var statement: OpaquePointer?
            let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
            guard result == SQLITE_OK, let statement else { throw Self.error(result, db: db) }
            defer { sqlite3_finalize(statement) }
            for (index, value) in bindings.enumerated() {
                let position = Int32(index + 1)
                let bindResult: Int32
                switch value {
                case .text(let value):
                    bindResult = value.withCString {
                        sqlite3_bind_text(
                            statement,
                            position,
                            $0,
                            Int32(value.utf8.count),
                            unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                        )
                    }
                case .int64(let value):
                    bindResult = sqlite3_bind_int64(statement, position, value)
                }
                guard bindResult == SQLITE_OK else { throw Self.error(bindResult, db: db) }
            }
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return }
                guard step == SQLITE_ROW else { throw Self.error(step, db: db) }
                if try !handler(Row(statement: statement)) { return }
            }
        }

        private static func error(_ result: Int32, db: OpaquePointer?) -> StoreError {
            switch result {
            case SQLITE_PERM, SQLITE_AUTH: .denied
            case SQLITE_CANTOPEN, SQLITE_IOERR, SQLITE_READONLY:
                switch sqlite3_system_errno(db) {
                case EACCES, EPERM: .denied
                case ENOENT where result == SQLITE_CANTOPEN: .missing
                default: .unreadable
                }
            case SQLITE_BUSY, SQLITE_LOCKED: .busy
            case SQLITE_ERROR, SQLITE_SCHEMA, SQLITE_NOTADB: .incompatible
            default: .unreadable
            }
        }
    }
}
