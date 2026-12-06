import Foundation
import EventKit
import MacBridgeCore
public import MacBridgeIntegrations

/// Reminders over EventKit.
public struct LiveRemindersBackend: RemindersBackend {
    private let events = EventStore.shared

    public init() {}

    public func permission() async -> PermissionState { EventStore.permission(.reminder) }
    public func requestPermission() async -> PermissionState { await events.requestPermission(.reminder) }

    public func lists() async throws -> [ReminderList] {
        try await events.perform { store in store.calendars(for: .reminder).map(ReminderMapping.list) }
    }

    public func reminders(in listIDs: Set<String>) async throws -> [Reminder] {
        try await events.reminders(matching: { store in
            store.predicateForReminders(in: store.calendars(for: .reminder).filter { listIDs.contains($0.calendarIdentifier) })
        }, map: ReminderMapping.reminder)
        .filter { listIDs.contains($0.listID) }
    }

    public func reminder(id: String) async throws -> Reminder? {
        try await events.perform { store in (store.calendarItem(withIdentifier: id) as? EKReminder).map(ReminderMapping.reminder) }
    }

    public func createList(title: String, sameAccountAs listID: String?) async throws -> ReminderList {
        try await events.write { store in
            let source = listID.flatMap { store.calendar(withIdentifier: $0)?.source } ?? store.defaultCalendarForNewReminders()?.source
            guard let source else { throw ToolError(.unsupported, "There's no Reminders account to create the list in.") }
            let list = EKCalendar(for: .reminder, eventStore: store)
            list.title = title
            list.source = source
            try store.saveCalendar(list, commit: true)
            return ReminderMapping.list(list)
        }
    }

    public func create(_ draft: ReminderDraft) async throws -> Reminder {
        try await events.write { store in
            guard let list = store.calendar(withIdentifier: draft.listID) else { throw ToolError.stale("The list") }
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = list
            reminder.title = draft.title
            reminder.notes = draft.notes
            reminder.url = draft.url
            reminder.priority = ReminderMapping.priority(draft.priority)
            reminder.dueDateComponents = draft.due.map(ReminderMapping.components)
            ReminderMapping.setAlert(reminder, draft.alertAtDueTime)
            try store.save(reminder, commit: true)
            return ReminderMapping.reminder(reminder)
        }
    }

    public func update(id: String, _ changes: ReminderChanges) async throws -> Reminder {
        try await events.write { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw ToolError.stale("The reminder") }
            if let listID = changes.listID {
                guard let list = store.calendar(withIdentifier: listID) else { throw ToolError.stale("The list") }
                reminder.calendar = list
            }
            if let title = changes.title { reminder.title = title }
            if let notes = changes.notes { reminder.notes = notes }
            if let url = changes.url { reminder.url = url }
            if let priority = changes.priority { reminder.priority = ReminderMapping.priority(priority) }
            if let due = changes.due {
                reminder.dueDateComponents = due.map(ReminderMapping.components)
                if due == nil { ReminderMapping.setAlert(reminder, false) }
            }
            if let alert = changes.alertAtDueTime { ReminderMapping.setAlert(reminder, alert) }
            if let completed = changes.isCompleted { reminder.isCompleted = completed }
            try store.save(reminder, commit: true)
            return ReminderMapping.reminder(reminder)
        }
    }

    public func delete(id: String) async throws {
        try await events.write { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw ToolError.stale("The reminder") }
            try store.remove(reminder, commit: true)
        }
    }

    public func deleteList(id: String) async throws {
        try await events.write { store in
            guard let list = store.calendar(withIdentifier: id) else { throw ToolError.stale("The list") }
            try store.removeCalendar(list, commit: true)
        }
    }
}

/// Conversions between EventKit and the integration model. Internal for tests.
enum ReminderMapping {
    static func list(_ calendar: EKCalendar) -> ReminderList {
        ReminderList(id: calendar.calendarIdentifier, title: calendar.title, account: EventStore.account(calendar),
                     isWritable: calendar.allowsContentModifications, color: EventStore.color(calendar))
    }

    static func reminder(_ reminder: EKReminder) -> Reminder {
        let due = reminder.dueDateComponents.flatMap(self.due)
        return Reminder(
            id: reminder.calendarItemIdentifier,
            listID: reminder.calendar?.calendarIdentifier ?? "",
            title: reminder.title ?? "",
            notes: reminder.notes,
            url: reminder.url,
            priority: priority(reminder.priority),
            due: due,
            alertAtDueTime: reminder.alarms?.contains { $0.absoluteDate == nil && $0.relativeOffset == 0 } ?? false,
            isRecurring: reminder.hasRecurrenceRules,
            isCompleted: reminder.isCompleted,
            completionDate: reminder.completionDate,
            creationDate: reminder.creationDate,
            modifiedDate: reminder.lastModifiedDate
        )
    }

    /// EventKit priorities: 0 none, 1–4 high, 5 medium, 6–9 low.
    static func priority(_ value: Int) -> ReminderPriority {
        switch value {
        case 1...4: .high
        case 5: .medium
        case 6...9: .low
        default: .none
        }
    }

    static func priority(_ value: ReminderPriority) -> Int {
        switch value {
        case .none: 0
        case .high: 1
        case .medium: 5
        case .low: 9
        }
    }

    static func due(_ components: DateComponents) -> ReminderDue? {
        guard let year = components.year, let month = components.month, let day = components.day else { return nil }
        let time = components.hour.map { TimeOfDay(minutes: $0 * 60 + (components.minute ?? 0)) }
        return ReminderDue(year: year, month: month, day: day, time: time, timeZone: time == nil ? nil : components.timeZone)
    }

    static func components(_ due: ReminderDue) -> DateComponents {
        var components = DateComponents(calendar: Calendar(identifier: .gregorian), year: due.year, month: due.month, day: due.day)
        if let time = due.time {
            components.hour = min(time.minutes, 24 * 60 - 1) / 60
            components.minute = min(time.minutes, 24 * 60 - 1) % 60
            components.timeZone = due.timeZone
        }
        return components
    }

    /// One alert at the due time, replacing any MacBridgeMCP or Reminders alert at offset zero.
    static func setAlert(_ reminder: EKReminder, _ on: Bool) {
        var alarms = (reminder.alarms ?? []).filter { !($0.absoluteDate == nil && $0.relativeOffset == 0) }
        if on, reminder.dueDateComponents?.hour != nil { alarms.append(EKAlarm(relativeOffset: 0)) }
        reminder.alarms = alarms
    }
}
