import Foundation
import MacBridgeCore

extension CalendarService {
    struct RecurrenceInput: Decodable, Sendable {
        var frequency: RecurrenceFrequency
        var interval: Int?
        var count: Int?
        var until: DateInput?

        static let schema = Schema.object("Repeat rule.", [
            "frequency": .string("How often it repeats.", oneOf: RecurrenceFrequency.allCases.map(\.rawValue)),
            "interval": .integer("Repeat every N periods (default 1).", min: 1, max: 999),
            "count": .integer("Stop after this many occurrences. Don't combine with until.", min: 1, max: 999),
            "until": .string("Last date an occurrence may start on (YYYY-MM-DD). Don't combine with count."),
        ], required: ["frequency"])

        func rule(startingOn start: Date, zone: TimeZone) throws(ToolError) -> CalendarRecurrence {
            if count != nil, until != nil {
                throw .invalidArgument("Pass “recurrence.count” or “recurrence.until”, not both.")
            }
            if let until, until.instant(in: zone) < Calendar.gregorian(in: zone).startOfDay(for: start) {
                throw .invalidArgument("“recurrence.until” must not be before the event starts.")
            }
            return CalendarRecurrence(frequency: frequency, interval: interval ?? 1, count: count, until: until?.dateComponents)
        }
    }

    struct CreateInput: ToolInput {
        var title: String
        var start: DateInput
        var end: DateInput?
        var allDay: Bool?
        var calendarId: String?
        var location: String?
        var notes: String?
        var url: String?
        var alertsMinutesBefore: [Int]?
        var recurrence: RecurrenceInput?
        var timeZone: String?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case title, start, end
            case allDay = "all_day"
            case calendarId = "calendar_id"
            case location, notes, url
            case alertsMinutesBefore = "alerts_minutes_before"
            case recurrence
            case timeZone = "time_zone"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "title": .string("Event title.", minLength: 1, maxLength: 1000),
            "start": .string("Start date-time (2026-12-01T09:00, or with an offset). For all-day events, a date."),
            "end": .string("End date-time. Required unless all_day; for all-day events, the last day (inclusive, default the start day)."),
            "all_day": .boolean("Create an all-day event (default false)."),
            "calendar_id": .string("A writable calendar from calendar_list_calendars. Optional when exactly one shared calendar accepts changes."),
            "location": CalendarFields.location,
            "notes": CalendarFields.notes,
            "url": CalendarFields.url,
            "alerts_minutes_before": CalendarFields.alerts,
            "recurrence": RecurrenceInput.schema,
            "time_zone": .timeZone,
            "idempotency_key": .idempotencyKey,
        ], required: ["title", "start"])
    }

    var createEvent: ToolDefinition {
        ToolDefinition(
            "calendar_create_event",
            title: "Create event",
            description: "Creates an event in a shared, writable calendar. Supports all-day events, time zones, alerts and simple recurrence. Pass idempotency_key so a retry can't create a duplicate.",
            integration: .calendar,
            access: .write,
            input: CreateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                let zone = try context.timeZone(input.timeZone)
                let calendars = try await sharedCalendars(grant)
                let calendar = try pickCalendar(input.calendarId, calendars: calendars, grant: grant)
                guard let title = input.title.nonEmpty else { throw ToolError.invalidArgument("“title” must not be blank.") }

                let allDay = input.allDay ?? false
                let (start, end) = try times(start: input.start, end: input.end, allDay: allDay, zone: zone, macZone: context.environment.timeZone)
                var draft = CalendarEventDraft(
                    calendarID: calendar.id, title: title, start: start, end: end, isAllDay: allDay, timeZone: zone,
                    location: input.location?.nonEmpty, notes: input.notes?.nonEmpty,
                    alertMinutesBefore: Self.normalizedAlerts(input.alertsMinutesBefore ?? [])
                )
                if let url = input.url?.nonEmpty { draft.url = try parseURL(url, argument: "url") }
                draft.recurrence = try input.recurrence?.rule(startingOn: start, zone: allDay ? context.environment.timeZone : zone)

                let event = try await backendCall("Creating the event") { try await backend.create(draft) }
                let output = EventJSON(detail: event, calendar: calendar, zone: zone, macZone: context.environment.timeZone)
                return try .encoding(output, summary: "Created “\(event.title)” in \(calendar.title).")
            }
        }
    }

    /// Start and end for a new event. All-day events use whole days on the Mac's calendar.
    func times(start: DateInput, end: DateInput?, allDay: Bool, zone: TimeZone, macZone: TimeZone) throws(ToolError) -> (Date, Date) {
        if allDay {
            let calendar = Calendar.gregorian(in: macZone)
            let first = calendar.startOfDay(for: day(start).instant(in: macZone))
            let last = calendar.startOfDay(for: day(end ?? start).instant(in: macZone))
            guard last >= first else { throw .invalidArgument("“end” must not be before “start”.") }
            return (first, calendar.date(byAdding: .day, value: 1, to: last) ?? last)
        }
        guard start.hasTime else {
            throw .invalidArgument("“start” needs a time, such as 2026-12-01T09:00. For an all-day event, set all_day to true.")
        }
        guard let end else { throw .invalidArgument("“end” is required for an event that isn't all-day.") }
        guard end.hasTime else { throw .invalidArgument("“end” needs a time, such as 2026-12-01T10:00.") }
        let lower = start.instant(in: zone)
        let upper = end.instant(in: zone)
        guard upper > lower else { throw .invalidArgument("“end” must be after “start”.") }
        return (lower, upper)
    }

    /// The date part of an input, so “2026-12-01T09:00” means the 1st for all-day events.
    private func day(_ input: DateInput) -> DateInput {
        var date = input
        date.hour = nil
        date.minute = nil
        date.second = nil
        date.offset = nil
        return date
    }

    /// The requested calendar, or the only writable one.
    func pickCalendar(_ id: String?, calendars: [String: CalendarInfo], grant: IntegrationGrant) throws(ToolError) -> CalendarInfo {
        if let id { return try writableCalendar(id, in: calendars, grant: grant) }
        let writable = calendars.values.filter(\.isWritable).sorted { ($0.account, $0.title) < ($1.account, $1.title) }
        switch writable.count {
        case 1:
            return writable[0]
        case 0:
            throw ToolError(.readOnly, "None of the shared calendars accept changes.",
                            remedy: "Ask the user to share a writable calendar in MacBridgeMCP Settings › Calendar.")
        default:
            throw ToolError(
                .ambiguous,
                "Several shared calendars accept changes, so “calendar_id” is required.",
                remedy: "Ask the user which calendar to use, then pass its id.",
                details: ["calendars": .array(writable.map { ["id": .string($0.id), "title": .string($0.title), "account": .string($0.account)] })]
            )
        }
    }

    static func normalizedAlerts(_ alerts: [Int]) -> [Int] {
        Array(Set(alerts)).sorted()
    }

    struct UpdateInput: ToolInput {
        var eventId: String?
        var occurrenceId: String?
        var scope: CalendarSpan?
        var title: String?
        var start: DateInput?
        var end: DateInput?
        var allDay: Bool?
        var calendarId: String?
        var location: Patch<String>
        var notes: Patch<String>
        var url: Patch<String>
        var alertsMinutesBefore: Patch<[Int]>
        var timeZone: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case eventId = "event_id"
            case occurrenceId = "occurrence_id"
            case scope, title, start, end
            case allDay = "all_day"
            case calendarId = "calendar_id"
            case location, notes, url
            case alertsMinutesBefore = "alerts_minutes_before"
            case timeZone = "time_zone"
        }

        static let schema = Schema.object(nil, [
            "occurrence_id": CalendarFields.occurrenceID,
            "event_id": CalendarFields.eventID,
            "scope": CalendarFields.scope,
            "title": .string("New title.", minLength: 1, maxLength: 1000),
            "start": .string("New start. If end is omitted, the event keeps its length."),
            "end": .string("New end. For all-day events, the last day (inclusive)."),
            "all_day": .boolean("Make the event all-day (true) or timed (false; pass start and end)."),
            "calendar_id": .string("Move to this shared, writable calendar. Not possible for a single occurrence."),
            "location": .string("New location; null clears it.", maxLength: 1000),
            "notes": .string("New notes; null clears them. Replaces the existing notes.", maxLength: 20000),
            "url": .string("New URL; null clears it.", maxLength: 2000),
            "alerts_minutes_before": .array(of: .integer(nil, min: 0, max: 40320), "Replaces all alerts; [] or null removes them.", maxItems: 5),
            "time_zone": .timeZone,
        ])
    }

    var updateEvent: ToolDefinition {
        ToolDefinition(
            "calendar_update_event",
            title: "Update event",
            description: "Changes fields of an event. For recurring events, “scope” is required. Moving to another calendar requires both calendars to be shared and writable. Pass null to clear location, notes or url.",
            integration: .calendar,
            access: .write,
            hints: ToolHints(idempotent: true),
            input: UpdateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let zone = try context.timeZone(input.timeZone)
            let macZone = context.environment.timeZone
            let (event, occurrence) = try await resolve(eventID: input.eventId, occurrenceID: input.occurrenceId, grant: grant)
            let calendars = try await sharedCalendars(grant)
            _ = try writableCalendar(event.calendarID, in: calendars, grant: grant)
            let span = try span(for: event, occurrence: occurrence, scope: input.scope, verb: "change")

            var changes = CalendarEventChanges()
            if let title = input.title {
                guard let title = title.nonEmpty else { throw ToolError.invalidArgument("“title” must not be blank.") }
                changes.title = title
            }
            if input.start != nil || input.end != nil || input.allDay != nil {
                let allDay = input.allDay ?? event.isAllDay
                let (start, end) = try updatedTimes(event, start: input.start, end: input.end, allDay: allDay, zone: zone, macZone: macZone)
                changes.start = start
                changes.end = end
                if allDay != event.isAllDay { changes.isAllDay = allDay }
                if !allDay, input.timeZone != nil { changes.timeZone = zone }
            }
            if let id = input.calendarId, id != event.calendarID {
                _ = try writableCalendar(id, in: calendars, grant: grant)
                if event.isRecurring, span == .thisOccurrence {
                    throw ToolError(.unsupported, "A single occurrence can't move to another calendar.",
                                    remedy: "Use scope all_occurrences to move the whole series.")
                }
                changes.calendarID = id
            }
            changes.location = try patch(input.location)
            changes.notes = try patch(input.notes)
            switch input.url {
            case .unchanged: break
            case .clear: changes.url = .some(nil)
            case .set(let raw): changes.url = .some(try raw.nonEmpty.map { raw throws(ToolError) in try parseURL(raw, argument: "url") })
            }
            switch input.alertsMinutesBefore {
            case .unchanged: break
            case .clear: changes.alertMinutesBefore = []
            case .set(let alerts): changes.alertMinutesBefore = Self.normalizedAlerts(alerts)
            }
            guard !changes.isEmpty else {
                throw ToolError.invalidArgument("Nothing to change. Pass at least one field, such as title or start.")
            }

            let target = CalendarEventTarget(eventID: event.id, originalStart: span == .allOccurrences ? nil : occurrence)
            let updated = try await backendCall("Updating the event") { try await backend.update(target, changes, span: span) }
            let output = EventJSON(detail: updated, calendar: calendars[updated.calendarID], zone: zone, macZone: macZone)
            return try .encoding(output, summary: "Updated “\(updated.title)”" + (event.isRecurring ? " (\(span.rawValue.replacingOccurrences(of: "_", with: " ")))." : "."))
        }
    }

    /// A text patch: empty text clears the field like null does.
    private func patch(_ patch: Patch<String>) throws(ToolError) -> String?? {
        switch patch {
        case .unchanged: nil
        case .clear: .some(nil)
        case .set(let text): .some(text.nonEmpty)
        }
    }

    /// New start and end for an update. A start without an end keeps the event's length.
    func updatedTimes(_ event: CalendarEvent, start: DateInput?, end: DateInput?, allDay: Bool, zone: TimeZone, macZone: TimeZone) throws(ToolError) -> (Date, Date) {
        if allDay {
            let calendar = Calendar.gregorian(in: macZone)
            let currentFirst = calendar.startOfDay(for: event.start)
            let currentDays = max(1, calendar.dateComponents([.day], from: currentFirst, to: calendar.startOfDay(for: max(event.start, event.end.addingTimeInterval(-1)))).day.map { $0 + 1 } ?? 1)
            let first = start.map { calendar.startOfDay(for: day($0).instant(in: macZone)) } ?? currentFirst
            let last: Date
            if let end {
                last = calendar.startOfDay(for: day(end).instant(in: macZone))
            } else {
                last = calendar.date(byAdding: .day, value: currentDays - 1, to: first) ?? first
            }
            guard last >= first else { throw .invalidArgument("“end” must not be before “start”.") }
            return (first, calendar.date(byAdding: .day, value: 1, to: last) ?? last)
        }
        if event.isAllDay, start == nil || end == nil {
            throw .invalidArgument("To make an all-day event timed, pass both “start” and “end” with times.")
        }
        if let start, !start.hasTime { throw .invalidArgument("“start” needs a time, such as 2026-12-01T09:00.") }
        if let end, !end.hasTime { throw .invalidArgument("“end” needs a time, such as 2026-12-01T10:00.") }
        let lower = start?.instant(in: zone) ?? event.start
        let upper = end?.instant(in: zone) ?? (start != nil ? lower.addingTimeInterval(event.end.timeIntervalSince(event.start)) : event.end)
        guard upper > lower else { throw .invalidArgument("“end” must be after “start”.") }
        return (lower, upper)
    }

    struct DeleteInput: ToolInput {
        var eventId: String?
        var occurrenceId: String?
        var scope: CalendarSpan?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case eventId = "event_id"
            case occurrenceId = "occurrence_id"
            case scope
        }

        static let schema = Schema.object(nil, [
            "occurrence_id": CalendarFields.occurrenceID,
            "event_id": CalendarFields.eventID,
            "scope": CalendarFields.scope,
        ])
    }

    var deleteEvent: ToolDefinition {
        ToolDefinition(
            "calendar_delete_event",
            title: "Delete event",
            description: "Deletes an event. For recurring events, “scope” is required: this_occurrence, this_and_future, or all_occurrences. Confirm with the user before deleting.",
            integration: .calendar,
            access: .write,
            hints: ToolHints(destructive: true),
            input: DeleteInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let (event, occurrence) = try await resolve(eventID: input.eventId, occurrenceID: input.occurrenceId, grant: grant)
            let calendars = try await sharedCalendars(grant)
            _ = try writableCalendar(event.calendarID, in: calendars, grant: grant)
            let span = try span(for: event, occurrence: occurrence, scope: input.scope, verb: "delete")
            let target = CalendarEventTarget(eventID: event.id, originalStart: span == .allOccurrences ? nil : occurrence)
            try await backendCall("Deleting the event") { try await backend.delete(target, span: span) }
            struct Output: Encodable { var deleted: Bool; var eventId: String; var scope: CalendarSpan? }
            return try .encoding(
                Output(deleted: true, eventId: event.id, scope: event.isRecurring ? span : nil),
                summary: "Deleted “\(event.title)”" + (event.isRecurring ? " (\(span.rawValue.replacingOccurrences(of: "_", with: " ")))." : ".")
            )
        }
    }
}
