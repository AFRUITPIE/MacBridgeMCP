import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

@Suite("Messages")
struct MessagesTests {
    let backend: FakeMessagesBackend
    let harness: ToolHarness

    static func message(_ guid: String, at date: String, from sender: String?, _ body: String?, attachments: Bool = false) -> MessageDetail {
        MessageDetail(summary: MessageSummary(guid: guid, date: Date(date), sender: sender, isFromMe: sender == nil, hasAttachments: attachments), body: body)
    }

    init() {
        backend = FakeMessagesBackend(
            conversations: [
                Conversation(id: "chat-ana", participants: ["+15551230001"], lastMessageDate: Date("2026-12-01T18:00:00Z")),
                Conversation(id: "chat-family", displayName: "Family", participants: ["+15551230002", "mom@home.example"], lastMessageDate: Date("2026-11-30T12:00:00Z")),
                Conversation(id: "chat-group", participants: ["+15551230001", "+15551230003", "bob@example.com"], lastMessageDate: Date("2026-11-20T12:00:00Z")),
                Conversation(id: "chat-secret", participants: ["+15559999999"], lastMessageDate: Date("2026-12-02T09:00:00Z")),
            ],
            messages: [
                "chat-ana": [
                    Self.message("m1", at: "2026-12-01T18:00:00Z", from: "+15551230001", "Dinner at 7?"),
                    Self.message("m2", at: "2026-12-01T18:05:00Z", from: nil, "Sounds good, see you at dinner"),
                    Self.message("m3", at: "2026-11-25T08:00:00Z", from: "+15551230001", nil, attachments: true),
                    Self.message("m4", at: "2026-11-20T08:00:00Z", from: "+15551230001", String(repeating: "long ", count: 100)),
                ],
                "chat-secret": [Self.message("s1", at: "2026-12-02T09:00:00Z", from: "+15559999999", "The code is 1234")],
            ],
            names: ["+15551230001": "Ana Garcia", "bob@example.com": "Bob"]
        )
        var grants = Grants()
        grants[.messages] = IntegrationGrant(enabled: true, selected: ["chat-ana", "chat-family", "chat-group"])
        harness = ToolHarness(tools: MessagesService(backend: backend).tools, grants: grants)
    }

    @Test func messagesIsAlwaysReadOnly() {
        var grants = Grants()
        grants[.messages] = IntegrationGrant(enabled: true, writesEnabled: true, deletionsEnabled: true)
        #expect(!grants[.messages].writesEnabled)
        #expect(!grants[.messages].deletionsEnabled)
        #expect(MessagesService(backend: backend).tools.allSatisfy { $0.access == .read })
    }

    @Test func listsOnlySharedConversationsWithNames() async {
        let result = await harness.ok("messages_list_conversations")
        let conversations = result["conversations"]?.arrayValue ?? []
        #expect(conversations.compactMap { $0["id"]?.stringValue } == ["chat-ana", "chat-family", "chat-group"])
        #expect(conversations.compactMap { $0["name"]?.stringValue } == ["Ana Garcia", "Family", "Ana Garcia, +15551230003 & Bob"])
        #expect(conversations.first?["last_message"] == "2026-12-01T10:00:00-08:00")
        #expect(result["total"] == 3)
    }

    @Test func searchReturnsReferencesWithoutText() async throws {
        let result = await harness.ok("messages_search", ["conversation_id": "chat-ana"])
        let messages = try #require(result["messages"]?.arrayValue)
        #expect(messages.count == 4)
        #expect(messages.first?["from_me"] == true, "Newest first")
        #expect(messages.first?["sender"] == nil)
        #expect(messages[1]["sender_name"] == "Ana Garcia")
        #expect(messages[2]["has_attachments"] == true)
        for message in messages {
            #expect(message["body"] == nil)
            #expect(message["text"] == nil)
        }
        let encoded = String(decoding: result.data(), as: UTF8.self)
        #expect(!encoded.contains("Dinner"), "Search results never carry message text")
    }

    @Test func searchFilters() async {
        let byText = await harness.ok("messages_search", ["conversation_id": "chat-ana", "query": "DINNER"])
        #expect(byText["total"] == 2)
        let received = await harness.ok("messages_search", ["conversation_id": "chat-ana", "from_me": false])
        #expect(received["total"] == 3)
        let lastWeek = await harness.ok("messages_search", ["conversation_id": "chat-ana", "after": "2026-11-25", "before": "2026-11-30"])
        #expect(lastWeek["total"] == 1)
        let paged = await harness.ok("messages_search", ["conversation_id": "chat-ana", "limit": 3])
        #expect(paged["messages"]?.arrayValue?.count == 3)
        let rest = await harness.ok("messages_search", ["conversation_id": "chat-ana", "limit": 3, "cursor": paged["next_cursor"] ?? .null])
        #expect(rest["messages"]?.arrayValue?.count == 1)
        #expect(await harness.errorCode("messages_search", ["conversation_id": "chat-ana", "after": "2026-11-30", "before": "2026-11-25"]) == "invalid_argument")
    }

    @Test func getReadsOneMessage() async throws {
        let search = await harness.ok("messages_search", ["conversation_id": "chat-ana", "query": "7?"])
        let ref = try #require(search["messages"]?[0]?["ref"])
        let message = await harness.ok("messages_get", ["ref": ref])
        #expect(message["body"] == "Dinner at 7?")
        #expect(message["body_available"] == true)
        #expect(message["sender_name"] == "Ana Garcia")
        #expect(message["conversation"] == "Ana Garcia")
        #expect(message["truncated"] == nil)
    }

    @Test func getReportsUnavailableAndTruncatedText() async throws {
        let search = await harness.ok("messages_search", ["conversation_id": "chat-ana"])
        let refs = search["messages"]?.arrayValue?.compactMap { $0["ref"] } ?? []
        try #require(refs.count == 4)

        let attachment = await harness.ok("messages_get", ["ref": refs[2]])
        #expect(attachment["body_available"] == false)
        #expect(attachment["body"] == nil)

        let long = await harness.ok("messages_get", ["ref": refs[3], "max_chars": 20])
        #expect(long["truncated"] == true)
        #expect((long["body"]?.stringValue?.count ?? 0) <= 21)
    }

    @Test func unsharedConversationsAreUnreachable() async {
        #expect(await harness.errorCode("messages_search", ["conversation_id": "chat-secret"]) == "not_shared")
        let forged = MessagesService.reference(conversation: "chat-secret", guid: "s1")
        #expect(await harness.errorCode("messages_get", ["ref": .string(forged)]) == "not_shared")
        #expect(await harness.errorCode("messages_get", ["ref": "garbage"]) == "invalid_argument")
        #expect(!backend.state.withLock(\.queriedConversations).contains("chat-secret"))
    }

    @Test func allConversationsSharesEveryOne() async throws {
        var grants = Grants()
        grants[.messages] = IntegrationGrant(enabled: true, selected: [MessagesService.allKey])
        let harness = ToolHarness(tools: MessagesService(backend: backend).tools, grants: grants)
        let listed = await harness.ok("messages_list_conversations")["conversations"]?.arrayValue ?? []
        let ids = listed.compactMap { $0["id"]?.stringValue }
        #expect(ids.contains("chat-secret"))
        _ = await harness.ok("messages_search", ["conversation_id": "chat-secret"])

        let resources = try await MessagesService(backend: backend).resources()
        #expect(resources.first?.id == MessagesService.allKey)
        #expect(resources.dropFirst().allSatisfy { $0.parentID == MessagesService.allKey })
    }

    @Test func goneConversationsAndMessagesAreStale() async {
        var grants = Grants()
        grants[.messages] = IntegrationGrant(enabled: true, selected: ["chat-ana", "chat-deleted"])
        let harness = ToolHarness(tools: MessagesService(backend: backend).tools, grants: grants)
        #expect(await harness.errorCode("messages_search", ["conversation_id": "chat-deleted"]) == "stale_reference")
        let gone = MessagesService.reference(conversation: "chat-ana", guid: "deleted")
        #expect(await harness.errorCode("messages_get", ["ref": .string(gone)]) == "stale_reference")
    }

    @Test func requiresFullDiskAccessAndEnabling() async {
        backend.state.withLock { $0.permission = .denied }
        let error = await harness.failure("messages_list_conversations")
        #expect(error["code"] == "permission_denied")

        var grants = Grants()
        grants[.messages] = IntegrationGrant(enabled: false, selected: ["chat-ana"])
        let disabled = ToolHarness(tools: MessagesService(backend: backend).tools, grants: grants)
        #expect(await disabled.errorCode("messages_list_conversations") != nil)
    }
}
