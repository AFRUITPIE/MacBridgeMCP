import Foundation
import SQLite3
import XCTest
@testable import MacBridgeMCP

final class CoreTests: XCTestCase {
    func testMarkdownRendersFormattingAndEscapesUntrustedHTML() throws {
        let html = try NotesMarkdown.render("""
            ## Heading

            **Bold** and *emphasis* and `<literal>`.

            - First
              - Nested

            3. Numbered

            [Safe](https://example.test?a=1&b=2) [Unsafe](javascript:alert%281%29)

            <script>alert(1)</script>
            """)
        for fragment in ["<h2>Heading</h2>", "<strong>Bold</strong>", "<em>emphasis</em>",
                         "<code>&lt;literal&gt;</code>", "<ul><li>", "<ol start=\"3\">",
                         "https://example.test?a=1&amp;b=2"] {
            XCTAssertTrue(html.contains(fragment), "Missing \(fragment)")
        }
        XCTAssertFalse(html.contains("<script"))
        XCTAssertFalse(html.contains("href=\"javascript:"))
    }

    func testBulkSharingUsesOnlyTheRowsInTheGroup() {
        let a = ResourceNode(id: "a", title: "A", selectable: true)
        let b = ResourceNode(id: "b", title: "B", selectable: true)
        let all = ResourceNode(id: "group", title: "All", selectable: false, children: [a, b])
        let matches = ResourceNode(id: "group", title: "Matches", selectable: false, children: [b])
        XCTAssertEqual(ResourceSelection(selected: ["a"]).state(all, ancestors: []), .mixed)
        let selected = ResourceSelection.apply(["outside"], node: all, ancestors: [], on: true)
        XCTAssertEqual(selected, ["a", "b", "outside"])
        XCTAssertEqual(ResourceSelection.apply(selected, node: matches, ancestors: [], on: false), ["a", "outside"])
    }

    func testContactAddressNormalization() {
        XCTAssertEqual(ContactsProvider.addressKey("+1 (555) 010-1123", northAmerican: true),
                       ContactsProvider.addressKey("5550101123", northAmerican: true))
        XCTAssertEqual(ContactsProvider.addressKey(" Contact@EXAMPLE.test ", northAmerican: false), "email:contact@example.test")
    }

    func testMessagesPicksUpNewWALRowsAndKeepsHistoryiMessageOnly() async throws {
        // MessagesStore opens SQLite with NOFOLLOW. The canonical macOS /tmp path
        // avoids symlinked components in Foundation's temporary-directory URL.
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("chat.db")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        func execute(_ sql: String) throws {
            if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                throw NSError(domain: "MessagesFixture", code: Int(sqlite3_errcode(db)),
                              userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
            }
        }
        try execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE chat (guid TEXT, display_name TEXT, chat_identifier TEXT, service_name TEXT);
            CREATE TABLE handle (id TEXT, service TEXT);
            CREATE TABLE chat_handle_join (chat_id INT, handle_id INT);
            CREATE TABLE chat_message_join (chat_id INT, message_id INT);
            CREATE TABLE message (guid TEXT, text TEXT, attributedBody BLOB, date INT, service TEXT, is_from_me INT,
                handle_id INT, is_system_message INT DEFAULT 0, item_type INT DEFAULT 0, associated_message_type INT DEFAULT 0);
            INSERT INTO chat VALUES ('mixed','Mixed group','mixed','SMS'), ('group','iMessage group','group','iMessage');
            INSERT INTO message (guid,text,date,service) VALUES ('old','Old message',1234,'iMessage'), ('sms','SMS',1235,'SMS');
            INSERT INTO chat_message_join VALUES (1,1),(1,2);
            """)
        let store = MessagesStore(url: url)
        let first = try await store.conversations()
        XCTAssertEqual(first.first?.guid, "mixed")
        XCTAssertEqual(first.first?.lastMessageDate?.timeIntervalSinceReferenceDate, 1234)

        try execute("""
            INSERT INTO message (guid,text,date,service) VALUES ('new','New message',818000000000000000,'iMessage');
            INSERT INTO chat_message_join VALUES (2,3);
            """)
        let fresh = try await store.conversations()
        XCTAssertEqual(fresh.first?.guid, "group")
        XCTAssertEqual(fresh.first?.lastMessageDate?.timeIntervalSinceReferenceDate, 818000000)
        let history = try await store.search(conversation: "mixed", after: nil, before: nil, fromMe: nil,
                                             query: nil, offset: 0, limit: 20)
        XCTAssertEqual(history.map(\.guid), ["old"])
    }
}
