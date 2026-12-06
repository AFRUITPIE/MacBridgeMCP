import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakeMailBackend: MailBackend {
    struct Stored {
        var mailbox: MailMailbox
        var message: MailMessage
    }

    struct State {
        var permission = PermissionState.appNotRunning
        var accounts: [MailAccount] = []
        var mailboxes: [MailMailbox] = []
        var messages: [Stored] = []
        var searchedMailboxes: [MailMailbox] = []
        var readCalls = 0
    }

    let state = Mutex(State())

    init(accounts: [MailAccount], mailboxes: [MailMailbox], messages: [Stored]) {
        state.withLock {
            $0.accounts = accounts
            $0.mailboxes = mailboxes
            $0.messages = messages
        }
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func accounts() async throws -> [MailAccount] { state.withLock(\.accounts) }
    func mailboxes() async throws -> [MailMailbox] { state.withLock(\.mailboxes) }

    func search(in mailbox: MailMailbox, sender: String?, subject: String?, from start: Date, to end: Date) async throws -> [MailHit] {
        state.withLock { state in
            state.searchedMailboxes.append(mailbox)
            return state.messages.filter { stored in
                let summary = stored.message.summary
                guard stored.mailbox == mailbox, let date = summary.date, date >= start, date < end else { return false }
                if let sender, !(summary.sender?.localizedCaseInsensitiveContains(sender) ?? false) { return false }
                if let subject, !(summary.subject?.localizedCaseInsensitiveContains(subject) ?? false) { return false }
                return true
            }.map { MailHit(id: $0.message.summary.id, date: $0.message.summary.date ?? .distantPast) }
        }
    }

    func summaries(ids: [Int], in mailbox: MailMailbox) async throws -> [MailMessageSummary] {
        state.withLock { $0.messages.filter { $0.mailbox == mailbox && ids.contains($0.message.summary.id) }.map(\.message.summary) }
    }

    func locate(id: Int, messageID: String, in mailbox: MailMailbox) async throws -> Int? {
        state.withLock { state in
            let inMailbox = state.messages.filter { $0.mailbox == mailbox }
            if inMailbox.contains(where: { $0.message.summary.id == id && $0.message.summary.messageID == messageID }) { return id }
            return inMailbox.first { $0.message.summary.messageID == messageID }?.message.summary.id
        }
    }

    func message(id: Int, in mailbox: MailMailbox) async throws -> MailMessage? {
        state.withLock { state in
            state.readCalls += 1
            return state.messages.first { $0.mailbox == mailbox && $0.message.summary.id == id }?.message
        }
    }

    func move(messageID: String, to mailbox: MailMailbox, newID: Int) {
        state.withLock { state in
            guard let index = state.messages.firstIndex(where: { $0.message.summary.messageID == messageID }) else { return }
            state.messages[index].mailbox = mailbox
            state.messages[index].message.summary.id = newID
        }
    }
}
