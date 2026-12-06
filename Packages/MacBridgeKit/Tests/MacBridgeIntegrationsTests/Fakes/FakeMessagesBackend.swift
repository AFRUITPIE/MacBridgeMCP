import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakeMessagesBackend: MessagesBackend {
    struct State {
        var permission = PermissionState.authorized
        var conversations: [Conversation] = []
        var messages: [String: [MessageDetail]] = [:]
        var names: [String: String] = [:]
        var queriedConversations: [String] = []
    }

    let state = Mutex(State())

    init(conversations: [Conversation], messages: [String: [MessageDetail]], names: [String: String] = [:]) {
        state.withLock {
            $0.conversations = conversations
            $0.messages = messages
            $0.names = names
        }
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func conversations() async throws -> [Conversation] { state.withLock(\.conversations) }

    func messages(in conversationID: String, filter: MessageFilter) async throws -> [MessageSummary] {
        state.withLock { state in
            state.queriedConversations.append(conversationID)
            return (state.messages[conversationID] ?? []).filter { detail in
                let summary = detail.summary
                if let query = filter.query, !(detail.body?.localizedCaseInsensitiveContains(query) ?? false) { return false }
                if let fromMe = filter.fromMe, summary.isFromMe != fromMe { return false }
                if let after = filter.after, (summary.date ?? .distantPast) < after { return false }
                if let before = filter.before, (summary.date ?? .distantPast) >= before { return false }
                return true
            }
            .sorted { ($0.summary.date ?? .distantPast) > ($1.summary.date ?? .distantPast) }
            .map(\.summary)
        }
    }

    func message(in conversationID: String, guid: String) async throws -> MessageDetail? {
        state.withLock { $0.messages[conversationID]?.first { $0.summary.guid == guid } }
    }

    func contactNames(for handles: Set<String>) async -> [String: String] {
        state.withLock { $0.names.filter { handles.contains($0.key) } }
    }
}
