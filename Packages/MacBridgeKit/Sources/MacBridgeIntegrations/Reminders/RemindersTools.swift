import Foundation
import MacBridgeCore

extension RemindersService {
    // MARK: Lists

    var listLists: ToolDefinition {
        ToolDefinition(
            "reminders_list_lists",
            title: "List reminder lists",
            description: "Lists the reminder lists the user shared, with account names and whether each accepts changes.",
            integration: .reminders,
            access: .read,
            input: NoInput.self
        ) { _, context in
            let grant = try await ready(context, .read)
            let lists = try await sharedLists(grant).values
                .sorted(using: [KeyPathComparator(\.account, comparator: .localizedStandard), KeyPathComparator(\.title, comparator: .localizedStandard)])
                .map { ReminderListJSON(id: $0.id, title: $0.title, account: $0.account, writable: $0.isWritable && grant.canWrite, color: $0.color) }
            struct Output: Encodable { var lists: [ReminderListJSON] }
            return try .encoding(Output(lists: lists), summary: plural(lists.count, "shared list"))
        }
    }

    struct CreateListInput: ToolInput {
        var name: String
        var sameAccountAsListId: String?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name
            case sameAccountAsListId = "same_account_as_list_id"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "name": .string("List name.", minLength: 1, maxLength: 200),
            "same_account_as_list_id": .string("Create the list in the same account as this shared list. Defaults to the account of the user's default list."),
            "idempotency_key": .idempotencyKey,
        ], required: ["name"])
    }

    var createList: ToolDefinition {
        ToolDefinition(
            "reminders_create_list",
            title: "Create reminder list",
            description: "Creates a reminder list and shares it with MacBridgeMCP. By default it's created in the same account as the user's default list.",
            integration: .reminders,
            access: .write,
            input: CreateListInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                guard let name = input.name.nonEmpty else { throw ToolError.invalidArgument("“name” must not be blank.") }
                if let other = input.sameAccountAsListId, !grant.selected.contains(other) {
                    throw ToolError.notShared("The list “\(other)”", in: .reminders)
                }
                let list = try await backendCall("Creating the list") {
                    try await backend.createList(title: name, sameAccountAs: input.sameAccountAsListId)
                }
                context.share(list.id, in: .reminders)
                return try .encoding(
                    ReminderListJSON(id: list.id, title: list.title, account: list.account, writable: list.isWritable, color: list.color),
                    summary: "Created the list “\(list.title)” in \(list.account)."
                )
            }
        }
    }

    struct DeleteListInput: ToolInput {
        var listId: String
        var expectedReminderCount: Int

        enum CodingKeys: String, CodingKey, CaseIterable {
            case listId = "list_id"
            case expectedReminderCount = "expected_reminder_count"
        }

        static let schema = Schema.object(nil, [
            "list_id": .string("The list to delete."),
            "expected_reminder_count": .integer("How many reminders (completed included) the list holds, from reminders_search with status all. The call is refused if it differs.", min: 0),
        ], required: ["list_id", "expected_reminder_count"])
    }

    var deleteList: ToolDefinition {
        ToolDefinition(
            "reminders_delete_list",
            title: "Delete reminder list",
            description: "Permanently deletes a shared reminder list and every reminder in it; it can't be recovered. Confirm with the user first, and pass expected_reminder_count so the call is refused if the list changed.",
            integration: .reminders,
            access: .delete,
            input: DeleteListInput.self
        ) { input, context in
            let grant = try await ready(context, .delete)
            let lists = try await sharedLists(grant)
            let list = try writableList(input.listId, in: lists, grant: grant)
            let count = try await backendCall("Reading reminders") { try await backend.reminders(in: [list.id]) }
                .filter { $0.listID == list.id }.count
            guard count == input.expectedReminderCount else {
                throw ToolError(
                    .conflict,
                    "The list “\(list.title)” has \(plural(count, "reminder")), not \(input.expectedReminderCount).",
                    remedy: "Tell the user how many reminders will be deleted, then retry with expected_reminder_count \(count).",
                    details: ["reminder_count": .int(count)]
                )
            }
            try await backendCall("Deleting the list") { try await backend.deleteList(id: list.id) }
            context.unshare(list.id, in: .reminders)
            struct Output: Encodable { var deleted: Bool; var listId: String; var deletedReminderCount: Int }
            return try .encoding(
                Output(deleted: true, listId: list.id, deletedReminderCount: count),
                summary: "Deleted the list “\(list.title)” and \(plural(count, "reminder"))."
            )
        }
    }

    // MARK: Reading

    enum StatusFilter: String, Decodable, CaseIterable { case incomplete, completed, all }
    enum DueFilter: String, Decodable, CaseIterable { case any, overdue, undated, dated }

    struct SearchInput: ToolInput {
        var query: String?
        var listIds: [String]?
        var status: StatusFilter?
        var due: DueFilter?
        var dueAfter: DateInput?
        var dueBefore: DateInput?
        var timeZone: String?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case query
            case listIds = "list_ids"
            case status, due
            case dueAfter = "due_after"
            case dueBefore = "due_before"
            case timeZone = "time_zone"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "query": .string("Only reminders whose title or notes contain this text.", maxLength: 200),
            "list_ids": .array(of: .string(), "Only these shared lists. Defaults to all shared lists.", maxItems: 100),
            "status": .string("Completion status (default incomplete).", oneOf: StatusFilter.allCases.map(\.rawValue)),
            "due": .string("overdue, undated (no due date), dated, or any (default).", oneOf: DueFilter.allCases.map(\.rawValue)),
            "due_after": .string("Only reminders due at or after this date or date-time."),
            "due_before": .string("Only reminders due before this date or date-time. A date includes that whole day."),
            "time_zone": .timeZone,
            "limit": .limit,
            "cursor": .cursor,
        ])
    }

    var search: ToolDefinition {
        ToolDefinition(
            "reminders_search",
            title: "Search reminders",
            description: "Finds reminders in shared lists. Filter by status, overdue, undated, due range or text. Returns compact results sorted by due date; use reminders_get for notes.",
            integration: .reminders,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let macZone = context.environment.timeZone
            let now = context.now
            let scope = try grant.scope(input.listIds, noun: "list", in: .reminders)
            let ids = scope.intersection(try await sharedLists(grant).keys)
            var reminders = ids.isEmpty ? [] : try await backendCall("Searching reminders") { try await backend.reminders(in: ids) }
            reminders.removeAll { !ids.contains($0.listID) }

            switch input.status ?? .incomplete {
            case .incomplete: reminders.removeAll(where: \.isCompleted)
            case .completed: reminders.removeAll { !$0.isCompleted }
            case .all: break
            }
            switch input.due ?? .any {
            case .any: break
            case .undated: reminders.removeAll { $0.due != nil }
            case .dated: reminders.removeAll { $0.due == nil }
            case .overdue: reminders.removeAll { $0.isCompleted || !($0.due?.isOverdue(at: now, macZone: macZone) ?? false) }
            }
            let after = input.dueAfter?.instant(in: zone)
            let before = input.dueBefore?.exclusiveEnd(in: zone)
            if let after, let before, before <= after { throw ToolError.invalidArgument("“due_before” must be after “due_after”.") }
            if after != nil || before != nil {
                reminders.removeAll { reminder in
                    guard let due = reminder.due?.instant(macZone: macZone) else { return true }
                    return (after.map { due < $0 } ?? false) || (before.map { due >= $0 } ?? false)
                }
            }
            if let query = input.query?.nonEmpty {
                reminders.removeAll { !($0.title.matches(query) || $0.notes.matches(query)) }
            }
            // Dated first, soonest first; then undated, newest first.
            reminders.sort { lhs, rhs in
                switch (lhs.due?.instant(macZone: macZone), rhs.due?.instant(macZone: macZone)) {
                case let (l?, r?) where l != r: return l < r
                case (.some, nil): return true
                case (nil, .some): return false
                default:
                    let (l, r) = (lhs.creationDate ?? .distantPast, rhs.creationDate ?? .distantPast)
                    return l != r ? l > r : (lhs.title, lhs.id) < (rhs.title, rhs.id)
                }
            }

            let page = try Paging.page(reminders, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var reminders: [ReminderJSON]; var total: Int; var nextCursor: String? }
            let output = Output(
                reminders: page.items.map { ReminderJSON(summary: $0, now: now, zone: zone, macZone: macZone) },
                total: page.total,
                nextCursor: page.nextCursor
            )
            return try .encoding(output, summary: "\(plural(page.total, "reminder")) found" + (page.nextCursor == nil ? "." : "; showing \(page.items.count)."))
        }
    }

    struct GetInput: ToolInput {
        var id: String
        var timeZone: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id
            case timeZone = "time_zone"
        }

        static let schema = Schema.object(nil, ["id": ReminderFields.id, "time_zone": .timeZone], required: ["id"])
    }

    var get: ToolDefinition {
        ToolDefinition(
            "reminders_get",
            title: "Get reminder",
            description: "Returns full details of one reminder, including notes.",
            integration: .reminders,
            access: .read,
            input: GetInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let reminder = try await sharedReminder(input.id, grant: grant)
            let list = try await sharedLists(grant)[reminder.listID]
            return try .encoding(ReminderJSON(detail: reminder, list: list, now: context.now, zone: zone, macZone: context.environment.timeZone))
        }
    }

    // MARK: Writing

    struct NewReminder: Decodable, Sendable {
        var title: String
        var notes: String?
        var dueDate: DateInput?
        var dueTime: TimeOfDay?
        var alertAtDueTime: Bool?
        var priority: ReminderPriority?
        var url: String?

        enum CodingKeys: String, CodingKey {
            case title, notes
            case dueDate = "due_date"
            case dueTime = "due_time"
            case alertAtDueTime = "alert_at_due_time"
            case priority, url
        }

        static let schema = Schema.object(nil, [
            "title": .string("Reminder title.", minLength: 1, maxLength: 1000),
            "notes": ReminderFields.notes,
            "due_date": ReminderFields.dueDate,
            "due_time": ReminderFields.dueTime,
            "alert_at_due_time": ReminderFields.alert,
            "priority": ReminderFields.priority,
            "url": ReminderFields.url,
        ], required: ["title"])
    }

    struct CreateInput: ToolInput {
        var listId: String
        var items: [NewReminder]
        var timeZone: String?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case listId = "list_id"
            case items
            case timeZone = "time_zone"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "list_id": .string("A shared, writable list from reminders_list_lists."),
            "items": .array(of: NewReminder.schema, "One reminder per item, each separately checkable.", minItems: 1, maxItems: RemindersService.maxBatch),
            "time_zone": .timeZone,
            "idempotency_key": .idempotencyKey,
        ], required: ["list_id", "items"])
    }

    var create: ToolDefinition {
        ToolDefinition(
            "reminders_create",
            title: "Create reminders",
            description: "Adds one or more reminders to one shared list. Returns an outcome per item. With idempotency_key, a retry skips items that already succeeded.",
            integration: .reminders,
            access: .write,
            input: CreateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let zone = try context.timeZone(input.timeZone)
            let lists = try await sharedLists(grant)
            let list = try writableList(input.listId, in: lists, grant: grant)
            return try await context.idempotent(key: input.idempotencyKey) { journal in
                let batch = try await Batch.run(input.items, journal: journal, context: context) { index, item in
                    let draft = try Self.draft(item, list: list.id, zone: zone, index: index)
                    let reminder = try await backendCall("Creating the reminder") { try await backend.create(draft) }
                    return ["id": .string(reminder.id), "title": .string(reminder.title)]
                }
                let summary = batch.failedCount == 0
                    ? "Added \(plural(batch.succeededCount, "reminder")) to \(list.title)."
                    : "Added \(batch.succeededCount) of \(input.items.count) reminders to \(list.title); \(batch.failedCount) failed. Retry with the same idempotency_key to finish."
                return ToolResult(structured: batch.structured(extra: ["list_id": .string(list.id)]), summary: summary)
            }
        }
    }

    static func draft(_ item: NewReminder, list: String, zone: TimeZone, index: Int) throws(ToolError) -> ReminderDraft {
        guard let title = item.title.nonEmpty else { throw .invalidArgument("items[\(index)].title must not be blank.") }
        var draft = ReminderDraft(listID: list, title: title, notes: item.notes?.nonEmpty, priority: item.priority ?? .none)
        if let date = item.dueDate {
            draft.due = try due(date: date, time: item.dueTime, zone: zone)
            draft.alertAtDueTime = item.dueTime != nil && (item.alertAtDueTime ?? true)
        } else if item.dueTime != nil {
            throw .invalidArgument("items[\(index)].due_time needs a due_date.")
        }
        if let url = item.url?.nonEmpty { draft.url = try parseURL(url, argument: "items[\(index)].url") }
        return draft
    }

    struct UpdateInput: ToolInput {
        var id: String
        var title: String?
        var notes: Patch<String>
        var url: Patch<String>
        var priority: ReminderPriority?
        var dueDate: Patch<DateInput>
        var dueTime: Patch<TimeOfDay>
        var alertAtDueTime: Bool?
        var listId: String?
        var timeZone: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, title, notes, url, priority
            case dueDate = "due_date"
            case dueTime = "due_time"
            case alertAtDueTime = "alert_at_due_time"
            case listId = "list_id"
            case timeZone = "time_zone"
        }

        static let schema = Schema.object(nil, [
            "id": ReminderFields.id,
            "title": .string("New title.", minLength: 1, maxLength: 1000),
            "notes": .string("New notes; null clears them.", maxLength: 20000),
            "url": .string("New URL; null clears it.", maxLength: 2000),
            "priority": ReminderFields.priority,
            "due_date": .string("New due date, YYYY-MM-DD; null removes the due date and time."),
            "due_time": .string("New due time, HH:mm; null keeps the date but removes the time."),
            "alert_at_due_time": ReminderFields.alert,
            "list_id": .string("Move to this shared, writable list."),
            "time_zone": .timeZone,
        ], required: ["id"])
    }

    var update: ToolDefinition {
        ToolDefinition(
            "reminders_update",
            title: "Update reminder",
            description: "Changes fields of a reminder. Pass due_date: null to remove the due date. Moving to another list requires both lists to be shared and writable. Use reminders_set_completed to complete.",
            integration: .reminders,
            access: .write,
            hints: ToolHints(idempotent: true),
            input: UpdateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let zone = try context.timeZone(input.timeZone)
            let reminder = try await sharedReminder(input.id, grant: grant)
            let lists = try await sharedLists(grant)
            _ = try writableList(reminder.listID, in: lists, grant: grant)

            var changes = ReminderChanges()
            if let title = input.title {
                guard let title = title.nonEmpty else { throw ToolError.invalidArgument("“title” must not be blank.") }
                changes.title = title
            }
            switch input.notes {
            case .unchanged: break
            case .clear: changes.notes = .some(nil)
            case .set(let notes): changes.notes = .some(notes.nonEmpty)
            }
            switch input.url {
            case .unchanged: break
            case .clear: changes.url = .some(nil)
            case .set(let raw): changes.url = .some(try raw.nonEmpty.map { raw throws(ToolError) in try parseURL(raw, argument: "url") })
            }
            changes.priority = input.priority
            switch (input.dueDate, input.dueTime) {
            case (.clear, .set):
                throw ToolError.invalidArgument("“due_time” needs a due date; don't clear due_date while setting due_time.")
            case (.clear, _):
                changes.due = .some(nil)
            case (.unchanged, .unchanged):
                break
            case (let datePatch, let timePatch):
                var due: ReminderDue
                if case .set(let date) = datePatch {
                    due = try Self.due(date: date, time: nil, zone: nil)
                } else if let current = reminder.due {
                    due = current
                } else {
                    throw ToolError.invalidArgument("This reminder has no due date, so pass “due_date” with “due_time”.")
                }
                due.time = timePatch.resolved(reminder.due?.time)
                // Keep the reminder's own time zone unless the time or zone changes.
                let keepsZone = timePatch.isUnchanged && input.timeZone == nil && reminder.due?.timeZone != nil
                due.timeZone = due.time == nil ? nil : (keepsZone ? reminder.due?.timeZone : zone)
                changes.due = .some(due)
                if due.time != nil, reminder.due?.time == nil, input.alertAtDueTime == nil { changes.alertAtDueTime = true }
            }
            if let alert = input.alertAtDueTime { changes.alertAtDueTime = alert }
            if let id = input.listId, id != reminder.listID {
                _ = try writableList(id, in: lists, grant: grant)
                changes.listID = id
            }
            guard !changes.isEmpty else { throw ToolError.invalidArgument("Nothing to change. Pass at least one field, such as title or due_date.") }

            let updated = try await backendCall("Updating the reminder") { try await backend.update(id: reminder.id, changes) }
            return try .encoding(
                ReminderJSON(detail: updated, list: lists[updated.listID], now: context.now, zone: zone, macZone: context.environment.timeZone),
                summary: "Updated “\(updated.title)”."
            )
        }
    }

    struct SetCompletedInput: ToolInput {
        var id: String
        var completed: Bool

        enum CodingKeys: String, CodingKey, CaseIterable { case id, completed }

        static let schema = Schema.object(nil, [
            "id": ReminderFields.id,
            "completed": .boolean("true to complete, false to mark incomplete."),
        ], required: ["id", "completed"])
    }

    var setCompleted: ToolDefinition {
        ToolDefinition(
            "reminders_set_completed",
            title: "Complete reminder",
            description: "Sets a reminder's completion to the value given. Repeating the call has no further effect. Completing a repeating reminder advances it to its next occurrence.",
            integration: .reminders,
            access: .write,
            hints: ToolHints(idempotent: true),
            input: SetCompletedInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let reminder = try await sharedReminder(input.id, grant: grant)
            let lists = try await sharedLists(grant)
            _ = try writableList(reminder.listID, in: lists, grant: grant)
            var result = reminder
            if reminder.isCompleted != input.completed {
                var changes = ReminderChanges()
                changes.isCompleted = input.completed
                result = try await backendCall("Updating the reminder") { try await backend.update(id: reminder.id, changes) }
            }
            let zone = context.environment.timeZone
            return try .encoding(
                ReminderJSON(summary: result, now: context.now, zone: zone, macZone: zone),
                summary: "“\(result.title)” is \(input.completed ? "completed" : "not completed")."
            )
        }
    }

    struct DeleteInput: ToolInput {
        var id: String
        enum CodingKeys: String, CodingKey, CaseIterable { case id }
        static let schema = Schema.object(nil, ["id": ReminderFields.id], required: ["id"])
    }

    var delete: ToolDefinition {
        ToolDefinition(
            "reminders_delete",
            title: "Delete reminder",
            description: "Deletes a reminder from a shared list. Confirm with the user first.",
            integration: .reminders,
            access: .write,
            hints: ToolHints(destructive: true),
            input: DeleteInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let reminder = try await sharedReminder(input.id, grant: grant)
            _ = try writableList(reminder.listID, in: try await sharedLists(grant), grant: grant)
            try await backendCall("Deleting the reminder") { try await backend.delete(id: reminder.id) }
            struct Output: Encodable { var deleted: Bool; var id: String }
            return try .encoding(Output(deleted: true, id: reminder.id), summary: "Deleted “\(reminder.title)”.")
        }
    }
}
