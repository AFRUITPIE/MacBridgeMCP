import Foundation
import MacBridgeIntegrations
@testable import MacBridgeLive
import SQLite3
import Testing

/// Builds a tiny chat.db with the columns MacBridgeMCP reads. Never touches the real one.
struct ChatFixture {
    let url: URL

    init() throws {
        // SQLITE_OPEN_NOFOLLOW refuses paths through symlinks such as /var, so use the real path.
        // (URL.resolvingSymlinksInPath strips /private, which brings the symlink back.)
        let temp = String(cString: realpath(NSTemporaryDirectory(), nil))
        url = URL(filePath: temp).appending(path: "chat-\(UUID().uuidString).db")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        let ns: (String) -> Int64 = { MessagesSQL.nanoseconds(Date($0)) }
        let body = TypedStreamTests.archive("Rich text \u{FFFC}").map { String(format: "%02x", $0) }.joined()
        let sql = """
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, display_name TEXT, chat_identifier TEXT, service_name TEXT);
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER,
                is_from_me INTEGER, date INTEGER, service TEXT, is_system_message INTEGER, item_type INTEGER,
                associated_message_type INTEGER, cache_has_attachments INTEGER);
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
            INSERT INTO chat VALUES (1, 'iMessage;-;+15550001', '', '+15550001', 'iMessage');
            INSERT INTO chat VALUES (2, 'iMessage;+;chat99', 'Family', 'chat99', 'iMessage');
            INSERT INTO chat VALUES (3, 'SMS;-;+15550009', NULL, '+15550009', 'SMS');
            INSERT INTO chat VALUES (4, 'iMessage;-;deleted@example.com', NULL, 'deleted@example.com', 'iMessage');
            INSERT INTO handle VALUES (1, '+15550001'), (2, 'mom@example.com'), (3, '+15550009'), (4, 'deleted@example.com');
            INSERT INTO chat_handle_join VALUES (1, 1), (2, 1), (2, 2), (3, 3), (4, 4);
            INSERT INTO message VALUES (1, 'g1', 'Dinner at 7?', NULL, 1, 0, \(ns("2026-12-01T18:00:00Z")), 'iMessage', 0, 0, 0, 0);
            INSERT INTO message VALUES (2, 'g2', NULL, x'\(body)', 0, 1, \(ns("2026-12-01T18:05:00Z")), 'iMessage', 0, 0, 0, 1);
            INSERT INTO message VALUES (3, 'g3', 'Loved “Dinner at 7?”', NULL, 1, 0, \(ns("2026-12-01T18:06:00Z")), 'iMessage', 0, 0, 2000, 0);
            INSERT INTO message VALUES (4, 'g4', 'Old style seconds', NULL, 1, 0, \(Int64(Date("2020-01-01T00:00:00Z").timeIntervalSinceReferenceDate)), 'iMessage', 0, 0, 0, 0);
            INSERT INTO message VALUES (5, 'g5', 'Hi family', NULL, 2, 0, \(ns("2026-11-30T12:00:00Z")), 'iMessage', 0, 0, 0, 0);
            INSERT INTO message VALUES (6, 'g6', 'SMS text', NULL, 3, 0, \(ns("2026-12-02T09:00:00Z")), 'SMS', 0, 0, 0, 0);
            INSERT INTO chat_message_join VALUES (1, 1), (1, 2), (1, 3), (1, 4), (2, 5), (3, 6);
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSDebugDescriptionErrorKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

extension Date {
    init(_ rfc3339: String) { self = try! Date(rfc3339, strategy: .iso8601) }
}

@Suite("Messages store")
struct MessagesStoreTests {
    /// Chat 4 has no messages left, as after deleting the conversation in Messages.
    @Test func readsOnlyIMessageConversationsWithMessages() async throws {
        let fixture = try ChatFixture()
        defer { fixture.remove() }
        let backend = LiveMessagesBackend(url: fixture.url)
        #expect(await backend.permission() == .authorized)
        let conversations = try await backend.conversations()
        #expect(conversations.map(\.id) == ["iMessage;-;+15550001", "iMessage;+;chat99"])
        #expect(conversations[0].displayName == nil)
        #expect(conversations[0].lastMessageDate == Date("2026-12-01T18:05:00Z"), "Reactions don't count as activity")
        #expect(conversations[1].displayName == "Family")
        #expect(conversations[1].participants == ["+15550001", "mom@example.com"])
    }

    @Test func searchSkipsReactionsAndHandlesBothTimestampUnits() async throws {
        let fixture = try ChatFixture()
        defer { fixture.remove() }
        let backend = LiveMessagesBackend(url: fixture.url)
        let all = try await backend.messages(in: "iMessage;-;+15550001", filter: MessageFilter())
        #expect(all.map(\.guid) == ["g2", "g1", "g4"])
        #expect(all[0].isFromMe && all[0].sender == nil && all[0].hasAttachments)
        #expect(all[1].sender == "+15550001")
        #expect(all[2].date == Date("2020-01-01T00:00:00Z"))

        let text = try await backend.messages(in: "iMessage;-;+15550001", filter: MessageFilter(query: "rich"))
        #expect(text.map(\.guid) == ["g2"], "Searches attributedBody text too")
        let mine = try await backend.messages(in: "iMessage;-;+15550001", filter: MessageFilter(fromMe: false, after: Date("2025-01-01T00:00:00Z")))
        #expect(mine.map(\.guid) == ["g1"])
        let sms = try await backend.messages(in: "SMS;-;+15550009", filter: MessageFilter())
        #expect(sms.isEmpty)
    }

    @Test func readsBodies() async throws {
        let fixture = try ChatFixture()
        defer { fixture.remove() }
        let backend = LiveMessagesBackend(url: fixture.url)
        #expect(try await backend.message(in: "iMessage;-;+15550001", guid: "g1")?.body == "Dinner at 7?")
        #expect(try await backend.message(in: "iMessage;-;+15550001", guid: "g2")?.body == "Rich text")
        #expect(try await backend.message(in: "iMessage;+;chat99", guid: "g1") == nil, "A message is only found in its own conversation")
    }

    @Test func missingDatabaseIsUnavailable() async {
        let backend = LiveMessagesBackend(url: URL(filePath: "/nonexistent/chat.db"))
        #expect(await backend.permission() == .unavailable)
    }
}

@Suite("Typedstream")
struct TypedStreamTests {
    /// The layout Messages writes for an attributed string with a short or long text.
    static func archive(_ text: String) -> [UInt8] {
        let utf8 = Array(text.utf8)
        let length: [UInt8] = utf8.count < 0x80 ? [UInt8(utf8.count)] : [0x81, UInt8(utf8.count & 0xFF), UInt8(utf8.count >> 8)]
        return [4, 11] + Array("streamtyped".utf8) + [0x81, 0xE8, 0x03, 0x84, 1, 0x40, 0x84, 0x84, 0x84, 0x12] + Array("NSAttributedString".utf8)
            + [0, 0x84, 0x84, 8] + Array("NSObject".utf8) + [0, 0x85, 0x92, 0x84, 0x84, 0x84, 8] + Array("NSString".utf8) + [1, 0x94, 0x84, 1, 0x2B]
            + length + utf8 + [0x86, 0x84]
    }

    @Test func decodesShortAndLongText() {
        #expect(TypedStream.attributedString(Data(Self.archive("Hello 👋"))) == "Hello 👋")
        let long = String(repeating: "a", count: 300)
        #expect(TypedStream.attributedString(Data(Self.archive(long))) == long)
    }

    @Test func rejectsOtherData() {
        #expect(TypedStream.attributedString(Data("bplist00".utf8)) == nil)
        var truncated = Self.archive("Hello")
        truncated.removeLast(4)
        #expect(TypedStream.attributedString(Data(truncated)) == nil)
    }
}
