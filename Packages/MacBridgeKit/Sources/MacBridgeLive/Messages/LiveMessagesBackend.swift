public import Foundation
public import MacBridgeIntegrations

/// Reads `~/Library/Messages/chat.db` read-only. The schema is private to Messages,
/// so every query lives here, and failures surface as errors rather than wrong data.
public struct LiveMessagesBackend: MessagesBackend {
    public typealias NameLookup = @Sendable (Set<String>) async -> [String: String]

    private let url: URL
    private let queue = BlockingQueue(label: "com.haydenhong.MacBridgeMCP.messages")
    private let names: NameLookup

    public init(
        url: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Messages/chat.db"),
        names: @escaping NameLookup = { _ in [:] }
    ) {
        self.url = url
        self.names = names
    }

    public func permission() async -> PermissionState {
        let url = url
        return (try? await queue.run {
            do {
                try SQLiteDatabase(readOnly: url).query("PRAGMA schema_version") { _ in false }
                return PermissionState.authorized
            } catch SQLiteDatabase.Failure.denied {
                return .denied
            } catch SQLiteDatabase.Failure.busy {
                return .authorized
            } catch {
                return .unavailable
            }
        }) ?? .unavailable
    }

    public func contactNames(for handles: Set<String>) async -> [String: String] {
        handles.isEmpty ? [:] : await names(handles)
    }

    public func conversations() async throws -> [Conversation] {
        let url = url
        return try await queue.run {
            var conversations: [Conversation] = []
            try SQLiteDatabase(readOnly: url).query(MessagesSQL.conversations) { row in
                guard let guid = row.text(0) else { return true }
                var participants = (row.text(3)?.split(separator: "\u{1F}").map(String.init) ?? []).sorted()
                if participants.isEmpty, let handle = row.text(2), MessagesSQL.looksLikeHandle(handle) {
                    participants = [handle]
                }
                conversations.append(Conversation(
                    id: guid,
                    displayName: row.text(1)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyValue,
                    participants: participants,
                    lastMessageDate: MessagesSQL.date(nanoseconds: row.int(4))
                ))
                return true
            }
            return conversations
        }
    }

    public func messages(in conversationID: String, filter: MessageFilter) async throws -> [MessageSummary] {
        let url = url
        return try await queue.run {
            let (sql, bindings) = MessagesSQL.search(conversation: conversationID, filter: filter)
            var results: [MessageSummary] = []
            try SQLiteDatabase(readOnly: url).query(sql, bindings) { row in
                if let query = filter.query, MessagesSQL.body(row)?.localizedStandardContains(query) != true { return true }
                if let summary = MessagesSQL.summary(row) { results.append(summary) }
                return results.count < MessagesSQL.maxResults
            }
            return results
        }
    }

    public func message(in conversationID: String, guid: String) async throws -> MessageDetail? {
        let url = url
        return try await queue.run {
            var detail: MessageDetail?
            try SQLiteDatabase(readOnly: url).query(MessagesSQL.message, [.text(conversationID), .text(guid)]) { row in
                detail = MessagesSQL.summary(row).map { MessageDetail(summary: $0, body: MessagesSQL.body(row)) }
                return false
            }
            return detail
        }
    }
}

extension String {
    var nonEmptyValue: String? { isEmpty ? nil : self }
}

/// SQL and row decoding for chat.db. Internal for fixture tests.
enum MessagesSQL {
    /// The most matches one search returns, newest first.
    static let maxResults = 5000

    /// Apple-epoch timestamps: nanoseconds, or seconds in rows from older macOS versions.
    static let timestamp = "(CASE WHEN abs(m.date) < 10000000000 THEN m.date * 1000000000 ELSE m.date END)"

    /// Excludes reactions, edits, group events and other non-message rows.
    static let userMessage = """
        m.guid <> '' AND coalesce(m.is_system_message, 0) = 0
        AND coalesce(m.item_type, 0) = 0 AND coalesce(m.associated_message_type, 0) = 0
        """

    /// Conversations with at least one message. Deleting a conversation in Messages
    /// moves its messages to Recently Deleted but leaves the chat row, so empty
    /// chats are left out.
    static let conversations = """
        SELECT * FROM (
        SELECT c.guid, c.display_name, c.chat_identifier, (
            SELECT group_concat(participant, char(31)) FROM (
                SELECT DISTINCT h.id AS participant
                FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
                WHERE chj.chat_id = c.ROWID
            )
        ) AS participants, (
            SELECT max(\(timestamp))
            FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id = c.ROWID AND m.service COLLATE NOCASE = 'iMessage' AND \(userMessage)
        ) AS last_message
        FROM chat c
        WHERE c.guid <> '' AND (
            c.service_name COLLATE NOCASE = 'iMessage' OR c.guid LIKE 'iMessage;%'
            OR EXISTS (
                SELECT 1 FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
                WHERE cmj.chat_id = c.ROWID AND m.service COLLATE NOCASE = 'iMessage'
            )
        )
        )
        WHERE last_message IS NOT NULL
        ORDER BY last_message DESC, guid
        """

    private static let scope = """
        FROM chat c JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        JOIN message m ON m.ROWID = cmj.message_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE c.guid = ? AND m.service COLLATE NOCASE = 'iMessage' AND \(userMessage)
        """

    private static let columns = "m.guid, \(timestamp), h.id, m.is_from_me, coalesce(m.cache_has_attachments, 0)"

    static let message = "SELECT \(columns), m.text, m.attributedBody \(scope) AND m.guid = ? LIMIT 1"

    static func search(conversation: String, filter: MessageFilter) -> (String, [SQLiteDatabase.Value]) {
        // Text is only read when filtering by it.
        let body = filter.query == nil ? "NULL, NULL" : "m.text, m.attributedBody"
        var sql = "SELECT \(columns), \(body) \(scope)"
        var bindings: [SQLiteDatabase.Value] = [.text(conversation)]
        if let after = filter.after {
            sql += " AND \(timestamp) >= ?"
            bindings.append(.int(nanoseconds(after)))
        }
        if let before = filter.before {
            sql += " AND \(timestamp) < ?"
            bindings.append(.int(nanoseconds(before)))
        }
        if let fromMe = filter.fromMe {
            sql += " AND m.is_from_me = ?"
            bindings.append(.int(fromMe ? 1 : 0))
        }
        sql += " ORDER BY \(timestamp) DESC, m.ROWID DESC"
        if filter.query == nil { sql += " LIMIT \(maxResults)" }
        return (sql, bindings)
    }

    static func summary(_ row: SQLiteDatabase.Row) -> MessageSummary? {
        guard let guid = row.text(0) else { return nil }
        let fromMe = row.int(3) == 1
        return MessageSummary(guid: guid, date: date(nanoseconds: row.int(1)), sender: fromMe ? nil : row.text(2), isFromMe: fromMe, hasAttachments: row.int(4) == 1)
    }

    static func body(_ row: SQLiteDatabase.Row) -> String? {
        let text = row.text(5)?.nonEmptyValue ?? row.blob(6).flatMap(TypedStream.attributedString)
        // U+FFFC marks an attachment's position.
        return text?.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyValue
    }

    static func looksLikeHandle(_ value: String) -> Bool {
        value.contains("@") || value.hasPrefix("+") || value.first?.isNumber == true
    }

    static func nanoseconds(_ date: Date) -> Int64 {
        let scaled = (date.timeIntervalSinceReferenceDate * 1_000_000_000).rounded()
        return scaled >= Double(Int64.max) ? .max : scaled <= Double(Int64.min) ? .min : Int64(scaled)
    }

    static func date(nanoseconds: Int64?) -> Date? {
        guard let nanoseconds, nanoseconds > 0 else { return nil }
        return Date(timeIntervalSinceReferenceDate: Double(nanoseconds / 1_000_000_000) + Double(nanoseconds % 1_000_000_000) / 1_000_000_000)
    }
}

/// Reads the text of an `NSAttributedString` typedstream (`attributedBody`) without
/// unarchiving it, so no archived class is ever instantiated.
enum TypedStream {
    static func attributedString(_ data: Data) -> String? {
        let header = Data([4, 11] + Array("streamtyped".utf8))
        // `NSString` (or `NSMutableString` whose superclass is `NSString`), then the `+` type code.
        let marker = Data([0x84, 8] + Array("NSString".utf8) + [1, 0x94, 0x84, 1, 0x2B])
        let prefix = data.prefix(256)
        guard prefix.starts(with: header),
              let root = prefix.range(of: Data("NSAttributedString".utf8)),
              let string = prefix.range(of: marker, in: root.upperBound..<prefix.endIndex),
              string.upperBound < data.endIndex
        else { return nil }

        var index = string.upperBound
        let first = data[index]
        index += 1
        let length: Int
        switch first {
        case 0x81, 0x82:
            let width = first == 0x81 ? 2 : 4
            guard data.endIndex - index >= width else { return nil }
            length = (0..<width).reduce(0) { $0 | Int(data[index + $1]) << ($1 * 8) }
            index += width
        case 0...0x7F:
            length = Int(first)
        default:
            return nil
        }
        guard length <= data.endIndex - index else { return nil }
        return String(bytes: data[index..<index + length], encoding: .utf8)
    }
}
