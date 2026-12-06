public import Foundation
public import MacBridgeCore

/// Access to the user's reminders. The live implementation wraps EventKit.
public protocol RemindersBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func lists() async throws -> [ReminderList]
    /// Every reminder in the given lists, completed or not.
    func reminders(in listIDs: Set<String>) async throws -> [Reminder]
    func reminder(id: String) async throws -> Reminder?
    /// Creates a list in the account of `sameAccountAs`, or the default list's account.
    func createList(title: String, sameAccountAs listID: String?) async throws -> ReminderList
    func create(_ draft: ReminderDraft) async throws -> Reminder
    func update(id: String, _ changes: ReminderChanges) async throws -> Reminder
    func delete(id: String) async throws
    func deleteList(id: String) async throws
}

public struct ReminderList: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var account: String
    public var isWritable: Bool
    public var color: String?

    public init(id: String, title: String, account: String, isWritable: Bool = true, color: String? = nil) {
        self.id = id
        self.title = title
        self.account = account
        self.isWritable = isWritable
        self.color = color
    }
}

public enum ReminderPriority: String, Sendable, Codable, CaseIterable {
    case none, low, medium, high
}

/// A due date with an optional time. Without a time, the reminder is due that day.
public struct ReminderDue: Sendable, Equatable {
    public var year: Int
    public var month: Int
    public var day: Int
    public var time: TimeOfDay?
    /// `nil` for floating due dates, which follow the Mac's time zone.
    public var timeZone: TimeZone?

    public init(year: Int, month: Int, day: Int, time: TimeOfDay? = nil, timeZone: TimeZone? = nil) {
        self.year = year
        self.month = month
        self.day = day
        self.time = time
        self.timeZone = timeZone
    }

    /// When it's due: the time, or the start of the day.
    public func instant(macZone: TimeZone) -> Date {
        let zone = timeZone ?? macZone
        let calendar = Calendar.gregorian(in: zone)
        var components = DateComponents(year: year, month: month, day: day)
        if let time {
            if time.minutes == 24 * 60 {
                components.day = day + 1
            } else {
                components.hour = time.minutes / 60
                components.minute = time.minutes % 60
            }
        }
        return calendar.date(from: components) ?? .distantPast
    }

    /// Whether the reminder is late at `now`. A date-only reminder is late from the next day.
    public func isOverdue(at now: Date, macZone: TimeZone) -> Bool {
        if time != nil { return instant(macZone: macZone) < now }
        let calendar = Calendar.gregorian(in: macZone)
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: instant(macZone: macZone)) else { return false }
        return nextDay <= now
    }
}

public struct Reminder: Sendable, Equatable {
    public var id: String
    public var listID: String
    public var title: String
    public var notes: String?
    public var url: URL?
    public var priority: ReminderPriority
    public var due: ReminderDue?
    public var alertAtDueTime: Bool
    public var isRecurring: Bool
    public var isCompleted: Bool
    public var completionDate: Date?
    public var creationDate: Date?
    public var modifiedDate: Date?

    public init(
        id: String, listID: String, title: String, notes: String? = nil, url: URL? = nil, priority: ReminderPriority = .none,
        due: ReminderDue? = nil, alertAtDueTime: Bool = false, isRecurring: Bool = false, isCompleted: Bool = false,
        completionDate: Date? = nil, creationDate: Date? = nil, modifiedDate: Date? = nil
    ) {
        self.id = id
        self.listID = listID
        self.title = title
        self.notes = notes
        self.url = url
        self.priority = priority
        self.due = due
        self.alertAtDueTime = alertAtDueTime
        self.isRecurring = isRecurring
        self.isCompleted = isCompleted
        self.completionDate = completionDate
        self.creationDate = creationDate
        self.modifiedDate = modifiedDate
    }
}

public struct ReminderDraft: Sendable, Equatable {
    public var listID: String
    public var title: String
    public var notes: String?
    public var url: URL?
    public var priority: ReminderPriority
    public var due: ReminderDue?
    public var alertAtDueTime: Bool

    public init(listID: String, title: String, notes: String? = nil, url: URL? = nil, priority: ReminderPriority = .none, due: ReminderDue? = nil, alertAtDueTime: Bool = false) {
        self.listID = listID
        self.title = title
        self.notes = notes
        self.url = url
        self.priority = priority
        self.due = due
        self.alertAtDueTime = alertAtDueTime
    }
}

/// Field changes; `nil` leaves a field as it is, `.some(nil)` clears it.
public struct ReminderChanges: Sendable, Equatable {
    public var title: String?
    public var notes: String??
    public var url: URL??
    public var priority: ReminderPriority?
    public var due: ReminderDue??
    public var alertAtDueTime: Bool?
    public var isCompleted: Bool?
    public var listID: String?

    public init() {}

    public var isEmpty: Bool { self == ReminderChanges() }
}
