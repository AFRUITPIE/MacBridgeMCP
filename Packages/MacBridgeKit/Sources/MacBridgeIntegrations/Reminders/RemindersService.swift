public import Foundation
public import MacBridgeCore

/// Reminders tools over a ``RemindersBackend``.
public struct RemindersService: IntegrationService {
    public let backend: any RemindersBackend
    public var integration: Integration { .reminders }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Reminders") }

    static let notesLimit = 4000
    static let maxBatch = 100

    public init(backend: any RemindersBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }

    public func resources() async throws -> [ShareableResource] {
        try await backend.lists().map {
            ShareableResource(id: $0.id, title: $0.title, group: $0.account, isReadOnly: !$0.isWritable)
        }
    }

    public var tools: [ToolDefinition] {
        [listLists, createList, search, get, create, update, setCompleted, delete, deleteList]
    }

    // MARK: Shared steps

    func ready(_ context: ToolContext, _ access: Access) async throws -> IntegrationGrant {
        let grant = try context.require(.reminders, access)
        try await backend.permission().require(for: .reminders)
        return grant
    }

    func sharedLists(_ grant: IntegrationGrant) async throws -> [String: ReminderList] {
        let all = try await backendCall("Reading reminder lists") { try await backend.lists() }
        return Dictionary(all.filter { grant.selected.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func writableList(_ id: String, in lists: [String: ReminderList], grant: IntegrationGrant) throws(ToolError) -> ReminderList {
        guard grant.selected.contains(id) else { throw .notShared("The list “\(id)”", in: .reminders) }
        guard let list = lists[id] else { throw .stale("The list “\(id)”") }
        guard list.isWritable else {
            throw ToolError(.readOnly, "The list “\(list.title)” doesn't accept changes.", remedy: "Choose another list from reminders_list_lists.")
        }
        return list
    }

    /// A reminder in a shared list.
    func sharedReminder(_ id: String, grant: IntegrationGrant) async throws -> Reminder {
        let reminder = try await backendCall("Reading the reminder") { try await backend.reminder(id: id) }
        guard let reminder, grant.selected.contains(reminder.listID) else { throw ToolError.notFound("The reminder") }
        return reminder
    }

    /// Builds a due date from the `due_date` and `due_time` arguments.
    static func due(date: DateInput, time: TimeOfDay?, zone: TimeZone?) throws(ToolError) -> ReminderDue {
        guard !date.hasTime else {
            throw .invalidArgument("“due_date” is a date (YYYY-MM-DD); pass the time separately in “due_time”.")
        }
        return ReminderDue(year: date.year, month: date.month, day: date.day, time: time, timeZone: time == nil ? nil : zone)
    }
}

// MARK: - Output

struct ReminderListJSON: Encodable {
    var id: String
    var title: String
    var account: String
    var writable: Bool
    var color: String?
}

struct ReminderJSON: Encodable {
    var id: String
    var listId: String
    var title: String
    var due: String?
    var overdue: Bool?
    var completed: Bool
    var priority: ReminderPriority?
    var recurring: Bool?
    // Details
    var listTitle: String?
    var notes: String?
    var notesTruncated: Bool?
    var url: String?
    var alertAtDueTime: Bool?
    var completedAt: String?
    var createdAt: String?
    var modifiedAt: String?

    init(summary reminder: Reminder, now: Date, zone: TimeZone, macZone: TimeZone) {
        id = reminder.id
        listId = reminder.listID
        title = reminder.title
        if let due = reminder.due {
            if due.time != nil {
                self.due = DateOutput.instant(due.instant(macZone: macZone), in: zone)
            } else {
                self.due = String(format: "%04d-%02d-%02d", due.year, due.month, due.day)
            }
            overdue = !reminder.isCompleted && due.isOverdue(at: now, macZone: macZone) ? true : nil
        }
        completed = reminder.isCompleted
        priority = reminder.priority == .none ? nil : reminder.priority
        recurring = reminder.isRecurring ? true : nil
    }

    init(detail reminder: Reminder, list: ReminderList?, now: Date, zone: TimeZone, macZone: TimeZone) {
        self.init(summary: reminder, now: now, zone: zone, macZone: macZone)
        listTitle = list?.title
        let notes = TruncatedText(reminder.notes, limit: RemindersService.notesLimit)
        self.notes = notes?.text
        notesTruncated = notes?.truncated == true ? true : nil
        url = reminder.url?.absoluteString
        alertAtDueTime = reminder.due?.time != nil ? reminder.alertAtDueTime : nil
        completedAt = reminder.completionDate.map { DateOutput.instant($0, in: zone) }
        createdAt = reminder.creationDate.map { DateOutput.instant($0, in: zone) }
        modifiedAt = reminder.modifiedDate.map { DateOutput.instant($0, in: zone) }
    }
}

enum ReminderFields {
    static let id = Schema.string("The reminder id from reminders_search.")
    static let priority = Schema.string("Priority.", oneOf: ReminderPriority.allCases.map(\.rawValue))
    static let dueDate = Schema.string("Due date, YYYY-MM-DD. Without due_time the reminder is due that day with no specific time.")
    static let dueTime = Schema.string("Due time, HH:mm (such as 09:00). Only set when the user named a time. Requires due_date.")
    static let alert = Schema.boolean("Alert at the due time (default true when due_time is set).")
    static let notes = Schema.string("Notes.", maxLength: 20000)
    static let url = Schema.string("A URL to attach.", maxLength: 2000)
}
