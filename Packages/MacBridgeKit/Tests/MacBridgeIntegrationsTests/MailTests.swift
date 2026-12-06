import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

@Suite("Mail")
struct MailTests {
    let backend: FakeMailBackend
    let harness: ToolHarness

    static let inbox = MailMailbox(accountID: "a1", path: ["INBOX"])
    static let archive = MailMailbox(accountID: "a1", path: ["Archive"])
    static let archive2026 = MailMailbox(accountID: "a1", path: ["Archive", "2026"])
    static let slashy = MailMailbox(accountID: "a1", path: ["2025/2026"])
    static let personal = MailMailbox(accountID: "a2", path: ["INBOX"])

    static func message(_ id: Int, _ subject: String, from sender: String, at date: String, read: Bool = true, in mailbox: MailMailbox) -> FakeMailBackend.Stored {
        FakeMailBackend.Stored(mailbox: mailbox, message: MailMessage(
            summary: MailMessageSummary(id: id, messageID: "<\(id)@example.com>", sender: sender, subject: subject, date: Date(date), isRead: read),
            to: ["me@example.com"], attachmentNames: id == 1 ? ["invoice.pdf"] : [],
            body: String(repeating: "Body of \(subject). ", count: id == 2 ? 2000 : 1)
        ))
    }

    static let messages = [
        message(1, "Invoice December", from: "Billing <billing@acme.example>", at: "2026-12-01T09:00:00Z", read: false, in: inbox),
        message(2, "Weekly report", from: "Boss <boss@work.example>", at: "2026-11-28T17:00:00Z", in: inbox),
        message(3, "Old invoice", from: "Billing <billing@acme.example>", at: "2026-03-01T09:00:00Z", in: archive2026),
        message(4, "Family photos", from: "Mom <mom@home.example>", at: "2026-11-30T12:00:00Z", in: personal),
        message(5, "Odd folder", from: "x@example.com", at: "2026-11-15T12:00:00Z", in: slashy),
    ]

    init() {
        backend = FakeMailBackend(
            accounts: [MailAccount(id: "a1", name: "Work"), MailAccount(id: "a2", name: "Personal")],
            mailboxes: [Self.inbox, Self.archive, Self.archive2026, Self.slashy, Self.personal],
            messages: Self.messages
        )
        var grants = Grants()
        grants[.mail] = IntegrationGrant(enabled: true, selected: [Self.inbox.key, Self.archive.key])
        harness = ToolHarness(tools: MailService(backend: backend).tools, grants: grants)
    }

    @Test func mailIsAlwaysReadOnly() {
        var grants = Grants()
        grants[.mail] = IntegrationGrant(enabled: true, writesEnabled: true, deletionsEnabled: true)
        #expect(!grants[.mail].writesEnabled)
        #expect(MailService(backend: backend).tools.allSatisfy { $0.access == .read })
    }

    @Test func sharingAMailboxSharesItsChildrenOnly() async {
        let result = await harness.ok("mail_list_mailboxes")
        #expect(result["mailboxes"]?.arrayValue?.compactMap { $0["path"]?.stringValue } == ["Archive", "Archive / 2026", "INBOX"])
        #expect(!Self.slashy.isShared([MailMailbox(accountID: "a1", path: ["2025"]).key]), "A slash in a name isn't a subfolder")
    }

    @Test func searchesNewestFirstWithoutBodies() async {
        let result = await harness.ok("mail_search_messages")
        let subjects = result["messages"]?.arrayValue?.compactMap { $0["subject"]?.stringValue }
        #expect(subjects == ["Invoice December", "Weekly report", "Old invoice"])
        #expect(result["messages"]?[0]?["unread"] == true)
        #expect(result["messages"]?[0]?["body"] == nil)
        #expect(result["messages"]?[2]?["mailbox"] == "Archive / 2026")
    }

    @Test func searchFilters() async throws {
        let billing = await harness.ok("mail_search_messages", ["sender": "acme", "received_after": "2026-11-01"])
        #expect(billing["total"] == 1)
        let ids = await harness.ok("mail_list_mailboxes")["mailboxes"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
        let inboxID = try #require(ids.last)
        let inboxOnly = await harness.ok("mail_search_messages", ["mailbox_ids": .array([.string(inboxID)])])
        #expect(inboxOnly["total"] == 2)
        #expect(backend.state.withLock(\.searchedMailboxes).last == Self.inbox)
        #expect(await harness.errorCode("mail_search_messages", ["mailbox_ids": .array([.string(Self.personal.toolID)])]) == "not_shared")
    }

    @Test func readsAMessageWithoutTouchingOthers() async throws {
        let search = await harness.ok("mail_search_messages", ["subject": "invoice december"])
        let ref = try #require(search["messages"]?[0]?["ref"]?.stringValue)
        let message = await harness.ok("mail_get_message", ["ref": .string(ref)])["message"]
        #expect(message?["attachments"] == ["invoice.pdf"])
        #expect(message?["unread"] == true, "Reports the state; the backend restores it")
        #expect(message?["truncated"] == false)
        let long = try #require(await harness.ok("mail_search_messages", ["subject": "weekly"])["messages"]?[0]?["ref"]?.stringValue)
        let truncated = await harness.ok("mail_get_message", ["ref": .string(long), "max_chars": 200])["message"]
        #expect(truncated?["body"]?.stringValue?.count == 200)
        #expect(truncated?["truncated"] == true)
    }

    @Test func followsMessagesMovedWithinSharedMailboxes() async throws {
        let ref = try #require(await harness.ok("mail_search_messages", ["subject": "weekly"])["messages"]?[0]?["ref"]?.stringValue)
        backend.move(messageID: "<2@example.com>", to: Self.archive, newID: 99)
        let found = await harness.ok("mail_get_message", ["ref": .string(ref)])["message"]
        #expect(found?["mailbox"] == "Archive")
        backend.move(messageID: "<2@example.com>", to: Self.slashy, newID: 100)
        #expect(await harness.errorCode("mail_get_message", ["ref": .string(ref)]) == "stale_reference")
    }

    @Test func forgedReferencesCantReachUnsharedMail() async {
        let forged = MailService.reference(Self.personal, id: 4, messageID: "<4@example.com>")
        #expect(await harness.errorCode("mail_get_message", ["ref": .string(forged)]) == "not_shared")
        #expect(await harness.errorCode("mail_get_message", ["ref": "msg_garbage"]) == "invalid_argument")
        #expect(backend.state.withLock(\.readCalls) == 0)
    }

    @Test func nothingSharedExplainsWhatToDo() async {
        var grants = Grants()
        grants[.mail] = IntegrationGrant(enabled: true)
        let harness = ToolHarness(tools: MailService(backend: backend).tools, grants: grants)
        let error = await harness.failure("mail_search_messages")
        #expect(error["code"] == "not_shared")
        #expect(error["remedy"]?.stringValue?.contains("Settings › Mail") == true)
    }
}
