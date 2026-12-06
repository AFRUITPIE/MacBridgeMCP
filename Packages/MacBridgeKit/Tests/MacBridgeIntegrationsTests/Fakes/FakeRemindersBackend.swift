import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakeRemindersBackend: RemindersBackend {
    struct State {
        var permission = PermissionState.authorized
        var lists: [ReminderList] = []
        var reminders: [Reminder] = []
        var nextID = 1
        /// Titles that fail to create, to exercise partial batches.
        var failingTitles: Set<String> = []
        var createCalls = 0
        var updateCalls: [ReminderChanges] = []
    }

    let state = Mutex(State())

    init(lists: [ReminderList] = [], reminders: [Reminder] = []) {
        state.withLock {
            $0.lists = lists
            $0.reminders = reminders
        }
    }

    var reminders: [Reminder] { state.withLock(\.reminders) }
    var lists: [ReminderList] { state.withLock(\.lists) }
    var createCalls: Int { state.withLock(\.createCalls) }
    var updateCalls: [ReminderChanges] { state.withLock(\.updateCalls) }
    func failCreating(_ titles: Set<String>) { state.withLock { $0.failingTitles = titles } }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func lists() async throws -> [ReminderList] { state.withLock(\.lists) }

    func reminders(in listIDs: Set<String>) async throws -> [Reminder] {
        state.withLock { $0.reminders.filter { listIDs.contains($0.listID) } }
    }

    func reminder(id: String) async throws -> Reminder? {
        state.withLock { $0.reminders.first { $0.id == id } }
    }

    func createList(title: String, sameAccountAs listID: String?) async throws -> ReminderList {
        state.withLock { state in
            let account = listID.flatMap { id in state.lists.first { $0.id == id }?.account } ?? state.lists.first?.account ?? "iCloud"
            let list = ReminderList(id: "list-\(state.nextID)", title: title, account: account)
            state.nextID += 1
            state.lists.append(list)
            return list
        }
    }

    func create(_ draft: ReminderDraft) async throws -> Reminder {
        try state.withLock { state in
            state.createCalls += 1
            if state.failingTitles.contains(draft.title) {
                throw ToolError(.internalError, "Couldn't save “\(draft.title)”.")
            }
            let reminder = Reminder(
                id: "r-\(state.nextID)", listID: draft.listID, title: draft.title, notes: draft.notes, url: draft.url,
                priority: draft.priority, due: draft.due, alertAtDueTime: draft.alertAtDueTime
            )
            state.nextID += 1
            state.reminders.append(reminder)
            return reminder
        }
    }

    func update(id: String, _ changes: ReminderChanges) async throws -> Reminder {
        try state.withLock { state in
            state.updateCalls.append(changes)
            guard let index = state.reminders.firstIndex(where: { $0.id == id }) else { throw ToolError.stale("The reminder") }
            var reminder = state.reminders[index]
            if let title = changes.title { reminder.title = title }
            if let notes = changes.notes { reminder.notes = notes }
            if let url = changes.url { reminder.url = url }
            if let priority = changes.priority { reminder.priority = priority }
            if let due = changes.due { reminder.due = due }
            if let alert = changes.alertAtDueTime { reminder.alertAtDueTime = alert }
            if let completed = changes.isCompleted { reminder.isCompleted = completed }
            if let list = changes.listID { reminder.listID = list }
            state.reminders[index] = reminder
            return reminder
        }
    }

    func delete(id: String) async throws {
        state.withLock { $0.reminders.removeAll { $0.id == id } }
    }

    func deleteList(id: String) async throws {
        state.withLock { state in
            state.lists.removeAll { $0.id == id }
            state.reminders.removeAll { $0.listID == id }
        }
    }
}
