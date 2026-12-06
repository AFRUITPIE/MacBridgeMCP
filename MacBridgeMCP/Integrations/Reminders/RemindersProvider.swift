import EventKit
import Foundation

// MARK: - Backend abstraction

struct ReminderListInfo: Sendable, Equatable {
    let id: String
    let title: String
    let account: String
    let allowsContentModifications: Bool
}

struct ReminderItem: Sendable, Equatable {
    let id: String
    let title: String
    let isCompleted: Bool
    let listID: String
    let listTitle: String
    let listAccount: String
    let listWritable: Bool
    let dueDateComponents: DateComponents?
    let priority: Int
    let isRecurring: Bool
    let notes: String?
    let url: String?
    let completionDate: Date?
    let creationDate: Date?
    let hasAlarm: Bool
}

struct ReminderMutation: Sendable {
    var title: String?
    var notes: String?
    var updateNotes = false
    var url: URL?
    var updateURL = false
    var priority: Int?
    var dueDateComponents: DateComponents?
    var updateDueDate = false
    var alertAtDueTime = false
    var targetListID: String?
}

enum ReminderStatusFilter: String, Sendable {
    case incomplete, completed, all
}

protocol RemindersBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func lists() async throws -> [ReminderListInfo]
    func listExists(id: String) async -> Bool
    func createList(name: String, sameAccountAsListID: String?) async throws -> ReminderListInfo
    func deleteList(id: String) async throws
    func reminders(in listIDs: [String], status: ReminderStatusFilter) async throws -> [ReminderItem]
    func reminder(id: String) async throws -> ReminderItem?
    func createReminder(in listID: String, mutation: ReminderMutation) async throws -> ReminderItem
    func updateReminder(id: String, mutation: ReminderMutation) async throws -> ReminderItem
    func setCompleted(id: String, completed: Bool) async throws -> ReminderItem
    func deleteReminder(id: String) async throws
}

// MARK: - Live EventKit backend

final class EventKitRemindersBackend: RemindersBackend {
    private let sharedStore: SharedEventStore

    init(sharedStore: SharedEventStore = .shared) {
        self.sharedStore = sharedStore
    }

    func permission() async -> PermissionState { SharedEventStore.state(.reminder) }
    func requestPermission() async -> PermissionState { await sharedStore.request(.reminder) }

    func lists() async throws -> [ReminderListInfo] {
        try await sharedStore.perform { store in
            store.calendars(for: .reminder).map(Self.listInfo)
        }
    }

    func listExists(id: String) async -> Bool {
        (try? await sharedStore.perform { $0.calendar(withIdentifier: id) != nil }) ?? false
    }

    func createList(name: String, sameAccountAsListID: String?) async throws -> ReminderListInfo {
        try await sharedStore.perform { store in
            let list = EKCalendar(for: .reminder, eventStore: store)
            list.title = name
            if let refID = sameAccountAsListID {
                guard let ref = store.calendar(withIdentifier: refID) else {
                    throw ToolError.stale("Reminder list \(refID)")
                }
                list.source = ref.source
            } else {
                list.source = store.defaultCalendarForNewReminders()?.source
                    ?? store.sources.first { $0.sourceType == .calDAV }
                    ?? store.sources.first { $0.sourceType == .local }
                    ?? store.sources.first
            }
            do {
                try store.saveCalendar(list, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "create the list")
            }
            return Self.listInfo(list)
        }
    }

    func deleteList(id: String) async throws {
        try await sharedStore.perform { store in
            guard let list = store.calendar(withIdentifier: id) else {
                throw ToolError.stale("Reminder list \(id)")
            }
            do {
                try store.removeCalendar(list, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "delete the list")
            }
        }
    }

    func reminders(in listIDs: [String], status: ReminderStatusFilter) async throws -> [ReminderItem] {
        let store = sharedStore.store
        let idSet = Set(listIDs)
        let calendars = store.calendars(for: .reminder).filter { idSet.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate: NSPredicate
        switch status {
        case .incomplete:
            predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
        case .completed:
            predicate = store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: calendars)
        case .all:
            predicate = store.predicateForReminders(in: calendars)
        }
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { fetched in
                continuation.resume(returning: (fetched ?? []).map(Self.reminderItem))
            }
        }
    }

    func reminder(id: String) async throws -> ReminderItem? {
        try await sharedStore.perform { store in
            (store.calendarItem(withIdentifier: id) as? EKReminder).map(Self.reminderItem)
        }
    }

    func createReminder(in listID: String, mutation: ReminderMutation) async throws -> ReminderItem {
        try await sharedStore.perform { store in
            guard let list = store.calendar(withIdentifier: listID) else {
                throw ToolError.stale("Reminder list \(listID)")
            }
            let reminder = EKReminder(eventStore: store)
            reminder.calendar = list
            Self.apply(mutation, to: reminder)
            do {
                try store.save(reminder, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "create the reminder")
            }
            return Self.reminderItem(reminder)
        }
    }

    func updateReminder(id: String, mutation: ReminderMutation) async throws -> ReminderItem {
        try await sharedStore.perform { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw ToolError.stale("The reminder")
            }
            if let targetID = mutation.targetListID, targetID != reminder.calendar?.calendarIdentifier {
                guard let target = store.calendar(withIdentifier: targetID) else {
                    throw ToolError.stale("Reminder list \(targetID)")
                }
                reminder.calendar = target
            }
            Self.apply(mutation, to: reminder)
            do {
                try store.save(reminder, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "update the reminder")
            }
            return Self.reminderItem(reminder)
        }
    }

    func setCompleted(id: String, completed: Bool) async throws -> ReminderItem {
        try await sharedStore.perform { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw ToolError.stale("The reminder")
            }
            if reminder.isCompleted != completed {
                reminder.isCompleted = completed
                do {
                    try store.save(reminder, commit: true)
                } catch {
                    throw SharedEventStore.error(error, action: "update the reminder")
                }
            }
            return Self.reminderItem(reminder)
        }
    }

    func deleteReminder(id: String) async throws {
        try await sharedStore.perform { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
                throw ToolError.stale("The reminder")
            }
            do {
                try store.remove(reminder, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "delete the reminder")
            }
        }
    }

    private static func apply(_ mutation: ReminderMutation, to reminder: EKReminder) {
        if let title = mutation.title { reminder.title = title }
        if mutation.updateNotes { reminder.notes = mutation.notes }
        if mutation.updateURL { reminder.url = mutation.url }
        if let priority = mutation.priority { reminder.priority = priority }
        if mutation.updateDueDate {
            reminder.dueDateComponents = mutation.dueDateComponents
            // Preserve location/geofence alarms; only manage absolute-date alarms tied to due time.
            for alarm in reminder.alarms ?? [] where alarm.absoluteDate != nil {
                reminder.removeAlarm(alarm)
            }
            if mutation.alertAtDueTime,
               let due = mutation.dueDateComponents,
               due.hour != nil,
               let instant = RemindersProvider.dueInstant(due) {
                reminder.addAlarm(EKAlarm(absoluteDate: instant))
            }
        }
    }

    private static func listInfo(_ list: EKCalendar) -> ReminderListInfo {
        ReminderListInfo(
            id: list.calendarIdentifier,
            title: list.title,
            account: SharedEventStore.sourceName(list),
            allowsContentModifications: list.allowsContentModifications
        )
    }

    private static func reminderItem(_ reminder: EKReminder) -> ReminderItem {
        ReminderItem(
            id: reminder.calendarItemIdentifier,
            title: reminder.title ?? "",
            isCompleted: reminder.isCompleted,
            listID: reminder.calendar?.calendarIdentifier ?? "",
            listTitle: reminder.calendar?.title ?? "",
            listAccount: reminder.calendar.map(SharedEventStore.sourceName) ?? "",
            listWritable: reminder.calendar?.allowsContentModifications ?? false,
            dueDateComponents: reminder.dueDateComponents,
            priority: reminder.priority,
            isRecurring: reminder.hasRecurrenceRules,
            notes: reminder.notes,
            url: reminder.url?.absoluteString,
            completionDate: reminder.completionDate,
            creationDate: reminder.creationDate,
            hasAlarm: !(reminder.alarms ?? []).isEmpty
        )
    }
}

// MARK: - Provider

final class RemindersProvider: IntegrationProvider {
    static let shared = RemindersProvider()
    let integration = Integration.reminders
    let privacySettingsURL = Providers.privacyURL("Privacy_Reminders")
    private let backend: any RemindersBackend

    init(backend: any RemindersBackend = EventKitRemindersBackend()) {
        self.backend = backend
    }

    func permission() async -> PermissionState { await backend.permission() }
    func requestPermission() async -> PermissionState { await backend.requestPermission() }

    func resources() async throws -> [ResourceItem] {
        try await requirePermission()
        return try await backend.lists()
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
            .map { ResourceItem(id: $0.id, title: $0.title, group: $0.account) }
    }

    // MARK: Grants

    private func sharedLists(_ grant: IntegrationGrant) async throws -> [ReminderListInfo] {
        try await backend.lists().filter { grant.selected.contains($0.id) }
    }

    private func resolveLists(_ ids: [String]?, _ grant: IntegrationGrant) async throws -> [ReminderListInfo] {
        let shared = try await sharedLists(grant)
        guard let ids, !ids.isEmpty else {
            guard !shared.isEmpty else {
                throw ToolError(
                    .notShared,
                    "No reminder lists are shared.",
                    remedy: "Ask the user to choose lists in MacBridgeMCP Settings › Reminders."
                )
            }
            return shared
        }
        var resolved: [ReminderListInfo] = []
        for id in ids {
            if let list = shared.first(where: { $0.id == id }) {
                resolved.append(list)
            } else if await backend.listExists(id: id) {
                throw ToolError.notShared("Reminder list \(id)", integration: .reminders)
            } else {
                throw ToolError.stale("Reminder list \(id)")
            }
        }
        return resolved
    }

    private func writableList(_ id: String, _ grant: IntegrationGrant) async throws -> ReminderListInfo {
        let list = try await resolveLists([id], grant)[0]
        guard list.allowsContentModifications else {
            throw ToolError(.readOnly, "List “\(list.title)” does not allow changes.")
        }
        return list
    }

    private func resolveReminder(_ id: String, _ grant: IntegrationGrant, write: Bool) async throws -> ReminderItem {
        guard let reminder = try await backend.reminder(id: id) else {
            throw ToolError.stale("The reminder")
        }
        guard grant.selected.contains(reminder.listID) else {
            throw ToolError.notShared("This reminder's list", integration: .reminders)
        }
        if write && !reminder.listWritable {
            throw ToolError(.readOnly, "List “\(reminder.listTitle)” does not allow changes.")
        }
        return reminder
    }

    // MARK: Due dates

    private func dueComponents(_ args: Args, tzDefault: TimeZone) throws -> DateComponents? {
        guard let rawDate = try args.string("due_date") else { return nil }
        let parsed = try DateCodec.parse(rawDate, field: "due_date")
        guard !parsed.hasTime else {
            throw ToolError.invalid("“due_date” must be a date (YYYY-MM-DD). Put the time in “due_time”.")
        }
        var components = DateComponents(year: parsed.year, month: parsed.month, day: parsed.day)
        components.calendar = Calendar(identifier: .gregorian)
        if let rawTime = try args.string("due_time") {
            let minutes = try DateCodec.minutesOfDay(rawTime, field: "due_time")
            guard minutes < 1440 else {
                throw ToolError.invalid("“due_time” must be before 24:00.")
            }
            components.hour = minutes / 60
            components.minute = minutes % 60
            components.timeZone = try DateCodec.timeZone(args.string("time_zone") ?? tzDefault.identifier)
        }
        return components
    }

    static func dueInstant(_ components: DateComponents) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = components.timeZone ?? .current
        return calendar.date(from: components)
    }

    private func isOverdue(_ reminder: ReminderItem, now: Date) -> Bool {
        guard !reminder.isCompleted, let components = reminder.dueDateComponents else { return false }
        if components.hour == nil {
            guard let day = Self.dueInstant(DateComponents(year: components.year, month: components.month, day: components.day)) else {
                return false
            }
            return day < Calendar.current.startOfDay(for: now)
        }
        return (Self.dueInstant(components) ?? .distantFuture) < now
    }

    private func reminderJSON(_ reminder: ReminderItem, detail: Bool, now: Date) -> JSONValue {
        let due = reminder.dueDateComponents
        var object: [String: JSONValue] = [
            "id": .string(reminder.id),
            "title": .string(reminder.title),
            "completed": .bool(reminder.isCompleted),
            "list": [
                "id": .string(reminder.listID),
                "name": .string(reminder.listTitle),
                "account": .string(reminder.listAccount),
            ],
            "due_date": .from(due.flatMap(DateCodec.dateOnly)),
            "due_time": .from(due.flatMap(DateCodec.hhmm)),
            "overdue": .bool(isOverdue(reminder, now: now)),
        ]
        if due?.hour != nil {
            object["due_time_zone"] = .from(due?.timeZone?.identifier ?? TimeZone.current.identifier)
        }
        if reminder.priority > 0 {
            object["priority"] = .string(priorityName(reminder.priority))
        }
        if reminder.isRecurring {
            object["recurring"] = true
        }
        if detail {
            object["notes"] = .from(reminder.notes.map { String($0.prefix(4000)) })
            object["url"] = .from(reminder.url)
            object["completed_at"] = .from(reminder.completionDate.map { DateCodec.iso($0, tz: .current) })
            object["created_at"] = .from(reminder.creationDate.map { DateCodec.iso($0, tz: .current) })
            object["has_alarm"] = .bool(reminder.hasAlarm)
        }
        return .compact(object)
    }

    private func priorityName(_ priority: Int) -> String {
        switch priority {
        case 1...4: "high"
        case 5: "medium"
        case 6...9: "low"
        default: "none"
        }
    }

    private func priorityValue(_ name: String) -> Int {
        switch name {
        case "high": 1
        case "medium": 5
        case "low": 9
        default: 0
        }
    }

    private func buildMutation(_ args: Args, creating: Bool) throws -> ReminderMutation {
        var mutation = ReminderMutation()
        if let title = try args.string("title") {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolError.invalid("“title” cannot be empty.")
            }
            mutation.title = title
        } else if creating {
            throw ToolError.invalid("Each reminder needs a “title”.")
        }
        if args.isPresent("notes") {
            mutation.notes = try args.string("notes")
            mutation.updateNotes = true
        }
        if args.isPresent("url") {
            if let raw = try args.string("url") {
                guard let url = URL(string: raw), url.scheme != nil else {
                    throw ToolError.invalid("“url” is not a valid URL.")
                }
                mutation.url = url
            } else {
                mutation.url = nil
            }
            mutation.updateURL = true
        }
        if let priority = try args.oneOf("priority", ["none", "low", "medium", "high"]) {
            mutation.priority = priorityValue(priority)
        }
        if args.isPresent("due_date") {
            mutation.updateDueDate = true
            if args.has("due_date") {
                let components = try dueComponents(args, tzDefault: .current)
                mutation.dueDateComponents = components
                mutation.alertAtDueTime = try args.bool("alert_at_due_time") ?? (components?.hour != nil)
            } else {
                mutation.dueDateComponents = nil
                mutation.alertAtDueTime = false
            }
        } else if args.has("due_time") {
            throw ToolError.invalid("“due_time” requires “due_date”.")
        }
        return mutation
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let item = Schema.anyObject
        let fields: [String: JSONValue] = [
            "title": Schema.string("Reminder title"),
            "notes": Schema.string("Notes"),
            "url": Schema.string("URL"),
            "due_date": Schema.string("Due date, YYYY-MM-DD. Without due_time the reminder is due that day with no specific time."),
            "due_time": Schema.string("Optional due time HH:mm (e.g. “09:00”). Only set when the user named a time."),
            "time_zone": Schema.timeZone,
            "alert_at_due_time": Schema.boolean("Add an alert at the due time (default true when due_time is set)"),
            "priority": Schema.string("Priority", enum: ["none", "low", "medium", "high"]),
        ]
        return [
            ToolSpec(
                name: "reminders_list_lists",
                integration: .reminders,
                access: .read,
                title: "List reminder lists",
                description: "Lists the reminder lists the user shared, with account names.",
                input: Schema.object([:]),
                output: Schema.listOutput("lists", item: item, paged: false),
                handler: { [self] args, ctx in try await listLists(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_create_list",
                integration: .reminders,
                access: .write,
                title: "Create reminder list",
                description: "Creates a reminder list. It is shared automatically. By default it is created in the same account as the user's default list.",
                input: Schema.object([
                    "name": Schema.string("List name"),
                    "same_account_as_list_id": Schema.string("Optional shared list ID whose account to use"),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["name"]),
                output: Schema.output(["list": item], required: ["list"]),
                handler: { [self] args, ctx in try await createList(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_search",
                integration: .reminders,
                access: .read,
                title: "Search reminders",
                description: "Finds reminders in shared lists. Filter by status, overdue, undated, due range, or text. Returns compact results.",
                input: Schema.object([
                    "list_ids": Schema.stringArray("Optional subset of shared list IDs"),
                    "status": Schema.string("Default incomplete", enum: ["incomplete", "completed", "all"]),
                    "due": Schema.string("Due filter", enum: ["any", "overdue", "undated", "dated"]),
                    "due_after": Schema.string("Only reminders due on/after this date (YYYY-MM-DD)"),
                    "due_before": Schema.string("Only reminders due on/before this date (YYYY-MM-DD)"),
                    "query": Schema.string("Text matched against title and notes"),
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ]),
                output: Schema.listOutput("reminders", item: item),
                handler: { [self] args, ctx in try await searchReminders(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_get",
                integration: .reminders,
                access: .read,
                title: "Get reminder",
                description: "Returns full details of one reminder.",
                input: Schema.object(["id": Schema.string("Reminder ID")], required: ["id"]),
                output: Schema.output(["reminder": item], required: ["reminder"]),
                handler: { [self] args, ctx in try await getReminder(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_create",
                integration: .reminders,
                access: .write,
                title: "Create reminders",
                description: "Adds one or more reminders (each separately checkable) to one shared list. Returns an outcome per item. With idempotency_key, a retry skips items that already succeeded.",
                input: Schema.object([
                    "list_id": Schema.string("Target shared list ID"),
                    "items": Schema.array(Schema.object(fields, required: ["title"]), "Reminders to add, in order", minItems: 1, maxItems: 100),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["list_id", "items"]),
                output: Schema.output([
                    "results": ["type": "array", "items": item],
                    "created_count": ["type": "integer"],
                    "failed_count": ["type": "integer"],
                ], required: ["results"]),
                handler: { [self] args, ctx in try await createReminders(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_update",
                integration: .reminders,
                access: .write,
                title: "Update reminder",
                description: "Changes fields of a reminder. Pass due_date: null to remove the due date. Moving to another list requires both lists to be shared and writable. Use reminders_set_completed to complete.",
                input: Schema.object(
                    fields.merging(["id": Schema.string("Reminder ID"), "list_id": Schema.string("Move to this shared list")]) { a, _ in a },
                    required: ["id"]
                ),
                output: Schema.output(["reminder": item], required: ["reminder"]),
                handler: { [self] args, ctx in try await updateReminder(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_set_completed",
                integration: .reminders,
                access: .write,
                title: "Set reminder completion",
                description: "Sets a reminder's completion to the explicit value given. Repeating the call with the same value has no further effect.",
                input: Schema.object([
                    "id": Schema.string("Reminder ID"),
                    "completed": Schema.boolean("true to mark complete, false to reopen"),
                ], required: ["id", "completed"]),
                output: Schema.output(["reminder": item, "changed": ["type": "boolean"]], required: ["reminder"]),
                idempotent: true,
                handler: { [self] args, ctx in try await setCompleted(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_delete_list",
                integration: .reminders,
                access: .delete,
                title: "Delete reminder list",
                description: "Permanently deletes a shared reminder list and every reminder in it. Pass expected_reminder_count (from reminders_search with status all) to confirm how many reminders will be removed; the call is refused if the count differs.",
                input: Schema.object([
                    "list_id": Schema.string("Shared list ID"),
                    "expected_reminder_count": Schema.integer("Number of reminders (complete and incomplete) you expect the list to contain", min: 0),
                ], required: ["list_id", "expected_reminder_count"]),
                output: Schema.output(["deleted": ["type": "boolean"], "reminders_deleted": ["type": "integer"]]),
                handler: { [self] args, ctx in try await deleteList(args, ctx) }
            ),
            ToolSpec(
                name: "reminders_delete",
                integration: .reminders,
                access: .write,
                title: "Delete reminder",
                description: "Deletes a reminder from a shared list.",
                input: Schema.object(["id": Schema.string("Reminder ID")], required: ["id"]),
                output: Schema.output(["deleted": ["type": "boolean"]]),
                destructive: true,
                handler: { [self] args, ctx in try await deleteReminder(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func listLists(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .read)
        try await requirePermission()
        let lists = try await sharedLists(grant).map { list -> JSONValue in
            [
                "id": .string(list.id),
                "name": .string(list.title),
                "account": .string(list.account),
                "writable": .bool(list.allowsContentModifications && grant.writesEnabled),
            ]
        }
        return ToolOutput(["lists": .array(lists)])
    }

    private func createList(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .write)
        try await requirePermission()
        return try await Idempotent.run(tool: "reminders_create_list", args: args, context: ctx) { _ in
            let name = try args.requiredString("name")
            var refID: String?
            if let ref = try args.string("same_account_as_list_id") {
                refID = try await resolveLists([ref], grant)[0].id
            }
            let created = try await backend.createList(name: name, sameAccountAsListID: refID)
            ctx.grantStore.update(.reminders) { $0.selected.insert(created.id) }
            return ToolOutput([
                "list": [
                    "id": .string(created.id),
                    "name": .string(created.title),
                    "account": .string(created.account),
                ],
            ])
        }
    }

    private func searchReminders(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .read)
        try await requirePermission()
        let lists = try await resolveLists(args.stringArray("list_ids"), grant)
        let statusRaw = try args.oneOf("status", ["incomplete", "completed", "all"]) ?? "incomplete"
        let status = ReminderStatusFilter(rawValue: statusRaw) ?? .incomplete
        var results = try await backend.reminders(in: lists.map(\.id), status: status)

        let now = ctx.now()
        switch try args.oneOf("due", ["any", "overdue", "undated", "dated"]) ?? "any" {
        case "overdue": results = results.filter { isOverdue($0, now: now) }
        case "undated": results = results.filter { $0.dueDateComponents == nil }
        case "dated": results = results.filter { $0.dueDateComponents != nil }
        default: break
        }

        func dayString(_ reminder: ReminderItem) -> String? {
            reminder.dueDateComponents.flatMap(DateCodec.dateOnly)
        }
        if let afterRaw = try args.string("due_after") {
            let afterISO = try DateCodec.parse(afterRaw, field: "due_after").isoDate
            results = results.filter { dayString($0).map { $0 >= afterISO } ?? false }
        }
        if let beforeRaw = try args.string("due_before") {
            let beforeISO = try DateCodec.parse(beforeRaw, field: "due_before").isoDate
            results = results.filter { dayString($0).map { $0 <= beforeISO } ?? false }
        }
        if let query = try args.string("query")?.lowercased(), !query.isEmpty {
            results = results.filter {
                $0.title.lowercased().contains(query) || ($0.notes ?? "").lowercased().contains(query)
            }
        }
        results.sort { lhs, rhs in
            let leftDate = lhs.dueDateComponents.flatMap(Self.dueInstant) ?? .distantFuture
            let rightDate = rhs.dueDateComponents.flatMap(Self.dueInstant) ?? .distantFuture
            return (leftDate, lhs.title, lhs.id) < (rightDate, rhs.title, rhs.id)
        }
        let page = try Paging.page(results, args: args, limit: args.limit())
        return ToolOutput(.compact([
            "reminders": .array(page.items.map { reminderJSON($0, detail: false, now: now) }),
            "total": .int(results.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func getReminder(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .read)
        try await requirePermission()
        let reminder = try await resolveReminder(args.requiredString("id"), grant, write: false)
        return ToolOutput(["reminder": reminderJSON(reminder, detail: true, now: ctx.now())])
    }

    private func createReminders(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .write)
        try await requirePermission()
        let list = try await writableList(args.requiredString("list_id"), grant)
        guard let items = try args.objectArray("items"), !items.isEmpty else {
            throw ToolError.invalid("“items” must contain at least one reminder.")
        }
        guard items.count <= 100 else {
            throw ToolError.invalid("At most 100 items per call.")
        }
        return try await Idempotent.run(tool: "reminders_create", args: args, context: ctx) { journal in
            var results: [JSONValue] = []
            var created = 0
            var failed = 0
            let now = ctx.now()
            for (index, itemArgs) in items.enumerated() {
                if let prior = journal.completed(String(index)) {
                    results.append(prior)
                    created += 1
                    continue
                }
                do {
                    let mutation = try buildMutation(itemArgs, creating: true)
                    let saved = try await backend.createReminder(in: list.id, mutation: mutation)
                    let outcome: JSONValue = [
                        "index": .int(index),
                        "status": "created",
                        "reminder": reminderJSON(saved, detail: false, now: now),
                    ]
                    await journal.record(String(index), outcome)
                    results.append(outcome)
                    created += 1
                } catch {
                    let toolError = SharedEventStore.error(error, action: "create the reminder")
                    results.append([
                        "index": .int(index),
                        "status": "failed",
                        "error": toolError.json,
                    ])
                    failed += 1
                }
            }
            let suffix = failed > 0 ? " Retry with the same idempotency_key to retry only the failed items." : ""
            return ToolOutput(
                [
                    "results": .array(results),
                    "created_count": .int(created),
                    "failed_count": .int(failed),
                ],
                summary: "Created \(created) of \(items.count) reminders.\(suffix)"
            )
        }
    }

    private func updateReminder(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .write)
        try await requirePermission()
        let reminder = try await resolveReminder(args.requiredString("id"), grant, write: true)
        var mutation = try buildMutation(args, creating: false)
        if let targetID = try args.string("list_id"), targetID != reminder.listID {
            mutation.targetListID = try await writableList(targetID, grant).id
        }
        let updated = try await backend.updateReminder(id: reminder.id, mutation: mutation)
        return ToolOutput(["reminder": reminderJSON(updated, detail: false, now: ctx.now())])
    }

    private func setCompleted(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .write)
        try await requirePermission()
        let reminder = try await resolveReminder(args.requiredString("id"), grant, write: true)
        let target = try args.requiredBool("completed")
        let changed = reminder.isCompleted != target
        let updated = changed ? try await backend.setCompleted(id: reminder.id, completed: target) : reminder
        return ToolOutput([
            "reminder": reminderJSON(updated, detail: false, now: ctx.now()),
            "changed": .bool(changed),
        ])
    }

    private func deleteList(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .delete)
        try await requirePermission()
        let list = try await writableList(args.requiredString("list_id"), grant)
        let count = try await backend.reminders(in: [list.id], status: .all).count
        let expected = try args.requiredInt("expected_reminder_count", min: 0)
        guard count == expected else {
            throw ToolError(
                .conflict,
                "List “\(list.title)” contains \(count) reminder\(count == 1 ? "" : "s"), not \(expected). Nothing was deleted.",
                remedy: "Confirm with the user that all \(count) should be deleted, then retry with expected_reminder_count = \(count)."
            )
        }
        try await backend.deleteList(id: list.id)
        ctx.grantStore.update(.reminders) { $0.selected.remove(list.id) }
        return ToolOutput(["deleted": true, "reminders_deleted": .int(count)])
    }

    private func deleteReminder(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.reminders, .write)
        try await requirePermission()
        let reminder = try await resolveReminder(args.requiredString("id"), grant, write: true)
        try await backend.deleteReminder(id: reminder.id)
        return ToolOutput(["deleted": true])
    }
}
