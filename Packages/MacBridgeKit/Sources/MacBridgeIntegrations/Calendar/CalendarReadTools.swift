import Foundation
import MacBridgeCore

extension CalendarService {
    var listCalendars: ToolDefinition {
        ToolDefinition(
            "calendar_list_calendars",
            title: "List calendars",
            description: "Lists the calendars the user shared, with account names to tell apart calendars with the same name and whether each accepts changes.",
            integration: .calendar,
            access: .read,
            input: NoInput.self
        ) { _, context in
            let grant = try await ready(context, .read)
            let calendars = try await sharedCalendars(grant).values
                .sorted(using: [KeyPathComparator(\.account, comparator: .localizedStandard), KeyPathComparator(\.title, comparator: .localizedStandard)])
                .map { CalendarJSON($0, grant: grant) }
            struct Output: Encodable { var calendars: [CalendarJSON] }
            return try .encoding(Output(calendars: calendars), summary: plural(calendars.count, "shared calendar"))
        }
    }

    struct SearchInput: ToolInput {
        var start: DateInput
        var end: DateInput
        var query: String?
        var calendarIds: [String]?
        var timeZone: String?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case start, end, query
            case calendarIds = "calendar_ids"
            case timeZone = "time_zone"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "start": .string("Range start: a date (2026-12-01) or date-time (2026-12-01T09:00 or with an offset)."),
            "end": .string("Range end, exclusive. A date includes that whole day. At most 366 days after start."),
            "query": .string("Only events whose title, location or notes contain this text.", maxLength: 200),
            "calendar_ids": CalendarFields.calendarIDs,
            "time_zone": .timeZone,
            "limit": .limit,
            "cursor": .cursor,
        ], required: ["start", "end"])
    }

    var searchEvents: ToolDefinition {
        ToolDefinition(
            "calendar_search_events",
            title: "Search events",
            description: "Finds event occurrences in shared calendars within a date range (at most 366 days). Recurring events appear once per occurrence. Returns compact results; use calendar_get_event for notes, attendees and alerts.",
            integration: .calendar,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let (start, end) = try range(input.start, input.end, zone: zone, maxDays: Self.maxSearchDays)
            let scope = try grant.scope(input.calendarIds, noun: "calendar", in: .calendar)
            let calendars = try await sharedCalendars(grant)
            let ids = scope.intersection(calendars.keys)
            var events = ids.isEmpty ? [] : try await backendCall("Searching events") {
                try await backend.occurrences(in: ids, from: start, to: end)
            }
            events.removeAll { !ids.contains($0.calendarID) || $0.end <= start || $0.start >= end }
            if let query = input.query?.nonEmpty {
                events.removeAll { !($0.title.matches(query) || $0.location.matches(query) || $0.notes.matches(query)) }
            }
            events.sort { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }

            let page = try Paging.page(events, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var events: [EventJSON]; var total: Int; var nextCursor: String? }
            let output = Output(
                events: page.items.map { EventJSON(summary: $0, zone: zone, macZone: context.environment.timeZone) },
                total: page.total,
                nextCursor: page.nextCursor
            )
            return try .encoding(output, summary: "\(plural(page.total, "event")) found" + (page.nextCursor == nil ? "." : "; showing \(page.items.count)."))
        }
    }

    struct GetInput: ToolInput {
        var eventId: String?
        var occurrenceId: String?
        var timeZone: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case eventId = "event_id"
            case occurrenceId = "occurrence_id"
            case timeZone = "time_zone"
        }

        static let schema = Schema.object(nil, [
            "occurrence_id": CalendarFields.occurrenceID,
            "event_id": CalendarFields.eventID,
            "time_zone": .timeZone,
        ])
    }

    var getEvent: ToolDefinition {
        ToolDefinition(
            "calendar_get_event",
            title: "Get event",
            description: "Returns full details of one event occurrence: notes, attendees, recurrence and alerts. Pass occurrence_id or event_id.",
            integration: .calendar,
            access: .read,
            input: GetInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let (event, _) = try await resolve(eventID: input.eventId, occurrenceID: input.occurrenceId, grant: grant)
            let calendar = try await sharedCalendars(grant)[event.calendarID]
            return try .encoding(EventJSON(detail: event, calendar: calendar, zone: zone, macZone: context.environment.timeZone))
        }
    }

    /// A validated search range.
    func range(_ start: DateInput, _ end: DateInput, zone: TimeZone, maxDays: Int) throws(ToolError) -> (Date, Date) {
        let lower = start.instant(in: zone)
        let upper = end.exclusiveEnd(in: zone)
        guard upper > lower else { throw .invalidArgument("“end” must be after “start”.") }
        // Calendar days in the requested zone, so a range spanning a DST change still fits.
        let limit = Calendar.gregorian(in: zone).date(byAdding: .day, value: maxDays, to: lower) ?? lower
        guard upper <= limit else {
            throw .invalidArgument("The range can be at most \(maxDays) days.", remedy: "Split the request into smaller ranges.")
        }
        return (lower, upper)
    }
}
