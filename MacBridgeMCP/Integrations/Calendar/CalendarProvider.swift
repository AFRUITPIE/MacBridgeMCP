import EventKit
import Foundation

// MARK: - Backend abstraction

struct CalendarInfo: Sendable, Equatable {
    let id: String
    let title: String
    let account: String
    let allowsContentModifications: Bool
}

struct CalendarAttendee: Sendable, Equatable {
    let name: String?
    let email: String?
    let status: String
    let isCurrentUser: Bool
}

struct CalendarRecurrence: Sendable, Equatable {
    let frequency: String
    let interval: Int
    let count: Int?
    let until: String?
}

struct CalendarEvent: Sendable, Equatable {
    let eventID: String
    let occurrenceDate: Date
    let title: String
    let isAllDay: Bool
    let startDate: Date
    let endDate: Date
    /// Inclusive end date for all-day events (YYYY-MM-DD in local time).
    let allDayStartDate: String?
    let allDayEndDate: String?
    let timeZoneIdentifier: String?
    let calendarID: String
    let calendarTitle: String
    let calendarAccount: String
    let calendarWritable: Bool
    let isRecurring: Bool
    let isDetached: Bool
    let location: String?
    let notes: String?
    let url: String?
    let availability: String
    let status: String
    let recurrence: CalendarRecurrence?
    let alertsMinutesBefore: [Int]
    let organizerName: String?
    let attendees: [CalendarAttendee]
    let lastModified: Date?
}

struct CalendarEventDraft: Sendable {
    var calendarID: String
    var title: String
    var isAllDay: Bool
    var startDate: Date
    var endDate: Date
    var timeZone: TimeZone?
    var location: String?
    var notes: String?
    var url: URL?
    var alertsMinutesBefore: [Int]?
    var recurrence: CalendarRecurrence?
}

struct CalendarEventPatch: Sendable {
    var targetCalendarID: String?
    var title: String?
    var isAllDay: Bool?
    var startDate: Date?
    var endDate: Date?
    var timeZone: TimeZone?
    var updateTimeZone = false
    var location: String?
    var updateLocation = false
    var notes: String?
    var updateNotes = false
    var url: URL?
    var updateURL = false
    var alertsMinutesBefore: [Int]?
    var updateAlerts = false
}

enum CalendarMutationSpan: String, Sendable {
    case thisEvent
    case futureEvents
}

protocol CalendarBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func calendars() async throws -> [CalendarInfo]
    func calendarExists(id: String) async -> Bool
    func events(from start: Date, to end: Date, calendarIDs: [String]) async throws -> [CalendarEvent]
    func event(id: String) async throws -> CalendarEvent?
    func occurrence(eventID: String, occurrenceDate: Date) async throws -> CalendarEvent?
    func createEvent(_ draft: CalendarEventDraft) async throws -> CalendarEvent
    func updateEvent(
        eventID: String,
        occurrenceDate: Date?,
        span: CalendarMutationSpan,
        patch: CalendarEventPatch
    ) async throws -> CalendarEvent
    func deleteEvent(eventID: String, occurrenceDate: Date?, span: CalendarMutationSpan) async throws
}

// MARK: - Live EventKit backend

final class EventKitCalendarBackend: CalendarBackend {
    private let sharedStore: SharedEventStore

    init(sharedStore: SharedEventStore = .shared) {
        self.sharedStore = sharedStore
    }

    func permission() async -> PermissionState { SharedEventStore.state(.event) }
    func requestPermission() async -> PermissionState { await sharedStore.request(.event) }

    func calendars() async throws -> [CalendarInfo] {
        try await sharedStore.perform { store in
            store.calendars(for: .event).map(Self.calendarInfo)
        }
    }

    func calendarExists(id: String) async -> Bool {
        (try? await sharedStore.perform { $0.calendar(withIdentifier: id) != nil }) ?? false
    }

    func events(from start: Date, to end: Date, calendarIDs: [String]) async throws -> [CalendarEvent] {
        try await sharedStore.perform { store in
            let idSet = Set(calendarIDs)
            let cals = store.calendars(for: .event).filter { idSet.contains($0.calendarIdentifier) }
            guard !cals.isEmpty else { return [] }
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: cals)
            return store.events(matching: predicate).map(Self.eventSnapshot)
        }
    }

    func event(id: String) async throws -> CalendarEvent? {
        try await sharedStore.perform { store in
            store.event(withIdentifier: id).map(Self.eventSnapshot)
        }
    }

    func occurrence(eventID: String, occurrenceDate: Date) async throws -> CalendarEvent? {
        try await sharedStore.perform { store in
            guard let master = store.event(withIdentifier: eventID),
                  let calendar = master.calendar else { return nil }
            let predicate = store.predicateForEvents(
                withStart: occurrenceDate.addingTimeInterval(-86400 * 2),
                end: occurrenceDate.addingTimeInterval(86400 * 2),
                calendars: [calendar]
            )
            return store.events(matching: predicate)
                .first {
                    $0.eventIdentifier == eventID
                        && abs(($0.occurrenceDate ?? $0.startDate).timeIntervalSince(occurrenceDate)) < 1
                }
                .map(Self.eventSnapshot)
        }
    }

    func createEvent(_ draft: CalendarEventDraft) async throws -> CalendarEvent {
        try await sharedStore.perform { store in
            guard let calendar = store.calendar(withIdentifier: draft.calendarID) else {
                throw ToolError.stale("Calendar \(draft.calendarID)")
            }
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = draft.title
            event.isAllDay = draft.isAllDay
            event.startDate = draft.startDate
            event.endDate = draft.endDate
            event.timeZone = draft.isAllDay ? nil : draft.timeZone
            event.location = draft.location
            event.notes = draft.notes
            event.url = draft.url
            if let alerts = draft.alertsMinutesBefore {
                event.alarms = alerts.map { EKAlarm(relativeOffset: TimeInterval(-$0 * 60)) }
            }
            if let recurrence = draft.recurrence {
                event.recurrenceRules = [try Self.makeRecurrenceRule(recurrence, timeZone: draft.timeZone ?? .current)]
            }
            do {
                try store.save(event, span: .thisEvent, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "create the event")
            }
            return Self.eventSnapshot(event)
        }
    }

    func updateEvent(
        eventID: String,
        occurrenceDate: Date?,
        span: CalendarMutationSpan,
        patch: CalendarEventPatch
    ) async throws -> CalendarEvent {
        try await sharedStore.perform { store in
            let event = try Self.liveEvent(in: store, eventID: eventID, occurrenceDate: occurrenceDate)
            if let targetID = patch.targetCalendarID, targetID != event.calendar?.calendarIdentifier {
                guard let target = store.calendar(withIdentifier: targetID) else {
                    throw ToolError.stale("Calendar \(targetID)")
                }
                event.calendar = target
            }
            if let title = patch.title { event.title = title }
            if let isAllDay = patch.isAllDay { event.isAllDay = isAllDay }
            if let startDate = patch.startDate { event.startDate = startDate }
            if let endDate = patch.endDate { event.endDate = endDate }
            if patch.updateTimeZone { event.timeZone = patch.timeZone }
            if patch.updateLocation { event.location = patch.location }
            if patch.updateNotes { event.notes = patch.notes }
            if patch.updateURL { event.url = patch.url }
            if patch.updateAlerts {
                event.alarms = (patch.alertsMinutesBefore ?? []).map { EKAlarm(relativeOffset: TimeInterval(-$0 * 60)) }
            }
            do {
                try store.save(event, span: span == .futureEvents ? .futureEvents : .thisEvent, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "update the event")
            }
            return Self.eventSnapshot(event)
        }
    }

    func deleteEvent(eventID: String, occurrenceDate: Date?, span: CalendarMutationSpan) async throws {
        try await sharedStore.perform { store in
            let event = try Self.liveEvent(in: store, eventID: eventID, occurrenceDate: occurrenceDate)
            do {
                try store.remove(event, span: span == .futureEvents ? .futureEvents : .thisEvent, commit: true)
            } catch {
                throw SharedEventStore.error(error, action: "delete the event")
            }
        }
    }

    private static func liveEvent(in store: EKEventStore, eventID: String, occurrenceDate: Date?) throws -> EKEvent {
        guard let master = store.event(withIdentifier: eventID) else {
            throw ToolError.stale("The event")
        }
        guard let occurrenceDate, let calendar = master.calendar else { return master }
        let predicate = store.predicateForEvents(
            withStart: occurrenceDate.addingTimeInterval(-86400 * 2),
            end: occurrenceDate.addingTimeInterval(86400 * 2),
            calendars: [calendar]
        )
        if let occurrence = store.events(matching: predicate).first(where: {
            $0.eventIdentifier == eventID
                && abs(($0.occurrenceDate ?? $0.startDate).timeIntervalSince(occurrenceDate)) < 1
        }) {
            return occurrence
        }
        throw ToolError.stale("That occurrence")
    }

    private static func calendarInfo(_ calendar: EKCalendar) -> CalendarInfo {
        CalendarInfo(
            id: calendar.calendarIdentifier,
            title: calendar.title,
            account: SharedEventStore.sourceName(calendar),
            allowsContentModifications: calendar.allowsContentModifications
        )
    }

    private static func eventSnapshot(_ event: EKEvent) -> CalendarEvent {
        let local = TimeZone.current
        let allDayStart: String?
        let allDayEnd: String?
        if event.isAllDay {
            allDayStart = DateCodec.dateOnly(event.startDate, tz: local)
            // EventKit stores all-day endDate as either 23:59:59 of the last inclusive day
            // (persisted) or 00:00:00 of the last inclusive day (just set before reload).
            // Only step back 1 second if endDate is strictly after startDate AND at 00:00:00
            // when produced by exclusive midnight; here we inspect local hour/minute/second.
            let localCal = DateCodec.calendar(local)
            let comps = localCal.dateComponents([.hour, .minute, .second], from: event.endDate)
            let isMidnight = comps.hour == 0 && comps.minute == 0 && comps.second == 0
            // When EventKit returns 23:59:59 (inclusive), dateOnly is already the inclusive day.
            // When EventKit holds midnight of the inclusive day right after save, dateOnly is also that day.
            let inclusiveEnd = isMidnight ? max(event.startDate, event.endDate) : max(event.startDate, event.endDate)
            allDayEnd = DateCodec.dateOnly(inclusiveEnd, tz: local)
        } else {
            allDayStart = nil
            allDayEnd = nil
        }

        let recurrence = event.recurrenceRules?.first.map { rule -> CalendarRecurrence in
            let frequency: String
            switch rule.frequency {
            case .daily: frequency = "daily"
            case .weekly: frequency = "weekly"
            case .monthly: frequency = "monthly"
            case .yearly: frequency = "yearly"
            @unknown default: frequency = "daily"
            }
            let count = rule.recurrenceEnd.flatMap { $0.occurrenceCount > 0 ? $0.occurrenceCount : nil }
            let until = rule.recurrenceEnd?.endDate.map { DateCodec.dateOnly($0, tz: .current) }
            return CalendarRecurrence(frequency: frequency, interval: rule.interval, count: count, until: until)
        }

        let attendees: [CalendarAttendee] = (event.attendees ?? []).prefix(50).map { participant in
            let rawURL = participant.url.absoluteString
            let email = rawURL.hasPrefix("mailto:") ? String(rawURL.dropFirst(7)) : nil
            return CalendarAttendee(
                name: participant.name,
                email: email,
                status: participantStatus(participant.participantStatus),
                isCurrentUser: participant.isCurrentUser
            )
        }

        let status: String
        switch event.status {
        case .none: status = "none"
        case .confirmed: status = "confirmed"
        case .tentative: status = "tentative"
        case .canceled: status = "canceled"
        @unknown default: status = "none"
        }

        return CalendarEvent(
            eventID: event.eventIdentifier ?? "",
            occurrenceDate: event.occurrenceDate ?? event.startDate,
            title: event.title ?? "(No title)",
            isAllDay: event.isAllDay,
            startDate: event.startDate,
            endDate: event.endDate,
            allDayStartDate: allDayStart,
            allDayEndDate: allDayEnd,
            timeZoneIdentifier: event.timeZone?.identifier,
            calendarID: event.calendar?.calendarIdentifier ?? "",
            calendarTitle: event.calendar?.title ?? "",
            calendarAccount: event.calendar.map(SharedEventStore.sourceName) ?? "",
            calendarWritable: event.calendar?.allowsContentModifications ?? false,
            isRecurring: event.hasRecurrenceRules || event.isDetached,
            isDetached: event.isDetached,
            location: event.location,
            notes: event.notes,
            url: event.url?.absoluteString,
            availability: availabilityName(event.availability),
            status: status,
            recurrence: recurrence,
            alertsMinutesBefore: (event.alarms ?? []).compactMap { alarm in
                alarm.absoluteDate == nil ? Int(-alarm.relativeOffset / 60) : nil
            },
            organizerName: event.organizer?.name,
            attendees: attendees,
            lastModified: event.lastModifiedDate
        )
    }

    private static func availabilityName(_ availability: EKEventAvailability) -> String {
        switch availability {
        case .busy: "busy"
        case .free: "free"
        case .tentative: "tentative"
        case .unavailable: "unavailable"
        default: "not_supported"
        }
    }

    private static func participantStatus(_ status: EKParticipantStatus) -> String {
        switch status {
        case .accepted: "accepted"
        case .declined: "declined"
        case .tentative: "tentative"
        case .pending: "pending"
        case .delegated: "delegated"
        default: "unknown"
        }
    }

    private static func makeRecurrenceRule(_ spec: CalendarRecurrence, timeZone: TimeZone) throws -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency
        switch spec.frequency {
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default: throw ToolError.invalid("“recurrence.frequency” must be daily, weekly, monthly, or yearly.")
        }
        var end: EKRecurrenceEnd?
        if let count = spec.count {
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else if let until = spec.until {
            let endExclusive = try DateCodec.exclusiveRangeEnd(until, field: "recurrence.until", tz: timeZone)
            end = EKRecurrenceEnd(end: endExclusive.addingTimeInterval(-1))
        }
        return EKRecurrenceRule(recurrenceWith: frequency, interval: spec.interval, end: end)
    }
}

// MARK: - Provider

final class CalendarProvider: IntegrationProvider {
    static let shared = CalendarProvider()
    let integration = Integration.calendar
    let privacySettingsURL = Providers.privacyURL("Privacy_Calendars")
    private let backend: any CalendarBackend

    init(backend: any CalendarBackend = EventKitCalendarBackend()) {
        self.backend = backend
    }

    func permission() async -> PermissionState { await backend.permission() }
    func requestPermission() async -> PermissionState { await backend.requestPermission() }

    func resources() async throws -> [ResourceItem] {
        try await requirePermission()
        return try await backend.calendars()
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
            .map { ResourceItem(id: $0.id, title: $0.title, group: $0.account) }
    }

    // MARK: Grant helpers

    private func sharedCalendars(_ grant: IntegrationGrant) async throws -> [CalendarInfo] {
        try await backend.calendars().filter { grant.selected.contains($0.id) }
    }

    private func resolveCalendars(_ ids: [String]?, _ grant: IntegrationGrant) async throws -> [CalendarInfo] {
        let shared = try await sharedCalendars(grant)
        guard let ids, !ids.isEmpty else {
            guard !shared.isEmpty else {
                throw ToolError(
                    .notShared,
                    "No calendars are shared.",
                    remedy: "Ask the user to choose calendars in MacBridgeMCP Settings › Calendar."
                )
            }
            return shared
        }
        var resolved: [CalendarInfo] = []
        for id in ids {
            if let calendar = shared.first(where: { $0.id == id }) {
                resolved.append(calendar)
            } else if await backend.calendarExists(id: id) {
                throw ToolError.notShared("Calendar \(id)", integration: .calendar)
            } else {
                throw ToolError.stale("Calendar \(id)")
            }
        }
        return resolved
    }

    private func writableCalendar(_ id: String?, _ grant: IntegrationGrant) async throws -> CalendarInfo {
        if let id {
            let calendar = try await resolveCalendars([id], grant)[0]
            guard calendar.allowsContentModifications else {
                throw ToolError(.readOnly, "Calendar “\(calendar.title)” does not allow changes.")
            }
            return calendar
        }
        let writable = try await sharedCalendars(grant).filter(\.allowsContentModifications)
        if writable.count == 1 { return writable[0] }
        throw ToolError(
            .ambiguous,
            writable.isEmpty ? "No shared calendar allows changes." : "More than one shared calendar could be used.",
            remedy: writable.isEmpty
                ? "Ask the user to share a writable calendar."
                : "Pass “calendar_id” from calendar_list_calendars.",
            details: .array(writable.map {
                ["id": .string($0.id), "name": .string($0.title), "account": .string($0.account)]
            })
        )
    }

    private func checkShared(_ event: CalendarEvent, _ grant: IntegrationGrant, write: Bool) throws {
        guard grant.selected.contains(event.calendarID) else {
            throw ToolError.notShared("This event's calendar", integration: .calendar)
        }
        if write && !event.calendarWritable {
            throw ToolError(.readOnly, "Calendar “\(event.calendarTitle)” does not allow changes.")
        }
    }

    // MARK: References

    private func occurrenceID(_ event: CalendarEvent) -> String {
        OpaqueRef.encode("occ", [
            "e": .string(event.eventID),
            "o": .double(event.occurrenceDate.timeIntervalSince1970),
        ])
    }

    /// Resolves `occurrence_id` or `event_id` to a live event and re-checks its calendar grant.
    private func resolveEvent(
        _ args: Args,
        _ grant: IntegrationGrant,
        write: Bool
    ) async throws -> (event: CalendarEvent, fromOccurrenceID: Bool) {
        if let occ = try args.string("occurrence_id") {
            let fields = try OpaqueRef.decode("occ", occ, field: "occurrence_id")
            guard let eventID = fields["e"]?.stringValue,
                  let timestamp = fields["o"]?.doubleValue else {
                throw ToolError.invalid("“occurrence_id” is malformed.")
            }
            let when = Date(timeIntervalSince1970: timestamp)
            guard let master = try await backend.event(id: eventID) else {
                throw ToolError.stale("The event")
            }
            try checkShared(master, grant, write: write)
            guard let occurrence = try await backend.occurrence(eventID: eventID, occurrenceDate: when) else {
                throw ToolError.stale("That occurrence")
            }
            try checkShared(occurrence, grant, write: write)
            return (occurrence, true)
        }
        let eventID = try args.requiredString("event_id")
        guard let event = try await backend.event(id: eventID) else {
            throw ToolError.stale("The event")
        }
        try checkShared(event, grant, write: write)
        return (event, false)
    }

    // MARK: JSON formatting

    private func eventJSON(_ event: CalendarEvent, tz: TimeZone, detail: Bool) -> JSONValue {
        var object: [String: JSONValue] = [
            "occurrence_id": .string(occurrenceID(event)),
            "event_id": .string(event.eventID),
            "title": .string(event.title),
            "all_day": .bool(event.isAllDay),
            "calendar": [
                "id": .string(event.calendarID),
                "name": .string(event.calendarTitle),
                "account": .string(event.calendarAccount),
            ],
            "recurring": .bool(event.isRecurring),
        ]
        if event.isAllDay {
            let local = TimeZone.current
            object["start_date"] = .string(event.allDayStartDate ?? DateCodec.dateOnly(event.startDate, tz: local))
            object["end_date"] = .string(event.allDayEndDate ?? DateCodec.dateOnly(max(event.startDate, event.endDate), tz: local))
        } else {
            object["start"] = .string(DateCodec.iso(event.startDate, tz: tz))
            object["end"] = .string(DateCodec.iso(event.endDate, tz: tz))
            object["event_time_zone"] = .from(event.timeZoneIdentifier)
        }
        if let location = event.location, !location.isEmpty {
            object["location"] = .string(location)
        }
        if detail {
            object["notes"] = .from(event.notes.map { String($0.prefix(4000)) })
            object["url"] = .from(event.url)
            object["availability"] = .string(event.availability)
            object["status"] = .string(event.status)
            object["is_detached_occurrence"] = .bool(event.isDetached)
            if let rule = event.recurrence {
                object["recurrence"] = .compact([
                    "frequency": .string(rule.frequency),
                    "interval": .int(rule.interval),
                    "count": .from(rule.count),
                    "until": .from(rule.until),
                ])
            }
            object["alerts_minutes_before"] = .array(event.alertsMinutesBefore.map { .int($0) })
            if let organizer = event.organizerName {
                object["organizer"] = .string(organizer)
            }
            object["attendees"] = .array(event.attendees.map { attendee in
                .compact([
                    "name": .from(attendee.name),
                    "email": .from(attendee.email),
                    "status": .string(attendee.status),
                    "is_me": .bool(attendee.isCurrentUser),
                ])
            })
            object["last_modified"] = .from(event.lastModified.map { DateCodec.iso($0, tz: tz) })
        }
        return .object(object)
    }

    // MARK: Range parsing

    private func parseRange(_ args: Args, tz: TimeZone, maxDays: Int) throws -> (Date, Date) {
        let startRaw = try args.requiredString("start")
        let endRaw = try args.requiredString("end")
        let start = try DateCodec.instant(startRaw, field: "start", tz: tz)
        let end = try DateCodec.exclusiveRangeEnd(endRaw, field: "end", tz: tz)
        guard end > start else {
            throw ToolError.invalid("“end” must be after “start”.")
        }
        guard end.timeIntervalSince(start) <= Double(maxDays) * 86400 + 7200 else {
            throw ToolError.invalid("The date range can be at most \(maxDays) days. Split the request into smaller ranges.")
        }
        return (start, end)
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let eventItem = Schema.anyObject
        let occurrenceInput: [String: JSONValue] = [
            "occurrence_id": Schema.string("Occurrence reference from calendar_search_events. Identifies one occurrence of a recurring event."),
            "event_id": Schema.string("Event ID. For recurring events prefer occurrence_id."),
        ]
        let scope = Schema.string(
            "Required for recurring events: which occurrences to change.",
            enum: ["this_occurrence", "this_and_future", "all_occurrences"]
        )
        let recurrence = Schema.object([
            "frequency": Schema.string("Repeat frequency", enum: ["daily", "weekly", "monthly", "yearly"]),
            "interval": Schema.integer("Repeat every N periods (default 1)", min: 1, max: 999),
            "count": Schema.integer("Stop after this many occurrences", min: 1, max: 999),
            "until": Schema.string("Last date (YYYY-MM-DD)"),
        ], required: ["frequency"], description: "Optional simple recurrence")
        let eventFields: [String: JSONValue] = [
            "title": Schema.string("Event title"),
            "start": Schema.string("Start: 2026-11-27T09:00 (in time_zone) or with offset. For all-day events, a date (2026-11-27)."),
            "end": Schema.string("End, same format as start. For all-day events, the last day (inclusive)."),
            "all_day": Schema.boolean("All-day event"),
            "time_zone": Schema.timeZone,
            "location": Schema.string("Location"),
            "notes": Schema.string("Notes"),
            "url": Schema.string("URL"),
            "alerts_minutes_before": Schema.array(["type": "integer"], "Alerts, in minutes before start", maxItems: 5),
        ]

        return [
            ToolSpec(
                name: "calendar_list_calendars",
                integration: .calendar,
                access: .read,
                title: "List calendars",
                description: "Lists the calendars the user shared, with account names to tell apart calendars with the same name and whether each accepts changes.",
                input: Schema.object([:]),
                output: Schema.listOutput("calendars", item: Schema.anyObject, paged: false),
                handler: { [self] args, ctx in try await listCalendars(args, ctx) }
            ),
            ToolSpec(
                name: "calendar_search_events",
                integration: .calendar,
                access: .read,
                title: "Search events",
                description: "Finds event occurrences in shared calendars within a bounded date range (max 366 days). Recurring events appear once per occurrence. Returns compact results; use calendar_get_event for details.",
                input: Schema.object([
                    "start": Schema.string("Range start (date or date-time)"),
                    "end": Schema.string("Range end. A date (YYYY-MM-DD) includes that whole day."),
                    "query": Schema.string("Optional text matched against title, location, and notes"),
                    "calendar_ids": Schema.stringArray("Optional subset of shared calendar IDs"),
                    "time_zone": Schema.timeZone,
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ], required: ["start", "end"]),
                output: Schema.listOutput("events", item: eventItem),
                handler: { [self] args, ctx in try await searchEvents(args, ctx) }
            ),
            ToolSpec(
                name: "calendar_get_event",
                integration: .calendar,
                access: .read,
                title: "Get event",
                description: "Returns full details of one event occurrence: notes, attendees, recurrence, alerts.",
                input: Schema.object(occurrenceInput.merging(["time_zone": Schema.timeZone]) { a, _ in a }),
                output: Schema.output(["event": eventItem], required: ["event"]),
                handler: { [self] args, ctx in try await getEvent(args, ctx) }
            ),
            ToolSpec(
                name: "calendar_find_free_time",
                integration: .calendar,
                access: .read,
                title: "Find free time",
                description: "Computes free time on the Mac across shared calendars and returns candidate slots. Event titles are never returned. Events marked free, canceled, or declined do not block time.",
                input: Schema.object([
                    "start": Schema.string("Range start (date or date-time)"),
                    "end": Schema.string("Range end; a date includes that whole day. Max 62 days."),
                    "duration_minutes": Schema.integer("Required slot length", min: 5, max: 1440),
                    "calendar_ids": Schema.stringArray("Optional subset of shared calendars to treat as busy"),
                    "working_hours_start": Schema.string("Daily start, HH:mm (default 09:00)"),
                    "working_hours_end": Schema.string("Daily end, HH:mm (default 17:00; 24:00 allowed)"),
                    "working_days": Schema.array(Schema.string("Day", enum: ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]), "Days to consider (default mon–fri)"),
                    "all_day_events_block": Schema.boolean("Treat busy all-day events as blocking (default false)"),
                    "time_zone": Schema.timeZone,
                    "limit": Schema.integer("Maximum slots (default 20)", min: 1, max: 100),
                ], required: ["start", "end", "duration_minutes"]),
                output: Schema.output([
                    "slots": ["type": "array", "items": Schema.object([
                        "start": Schema.string("Slot start"),
                        "end": Schema.string("Slot end"),
                        "duration_minutes": Schema.integer("Length"),
                    ])],
                    "time_zone": ["type": "string"],
                    "truncated": ["type": "boolean"],
                ], required: ["slots"]),
                handler: { [self] args, ctx in try await findFreeTime(args, ctx) }
            ),
            ToolSpec(
                name: "calendar_create_event",
                integration: .calendar,
                access: .write,
                title: "Create event",
                description: "Creates an event in a shared, writable calendar. Supports all-day events, time zones, alerts, and simple recurrence. Use idempotency_key to avoid duplicates on retry.",
                input: Schema.object(eventFields.merging([
                    "calendar_id": Schema.string("Target calendar. Optional if only one shared calendar is writable."),
                    "recurrence": recurrence,
                    "idempotency_key": Schema.idempotencyKey,
                ]) { a, _ in a }, required: ["title", "start", "end"]),
                output: Schema.output(["event": eventItem], required: ["event"]),
                handler: { [self] args, ctx in try await createEvent(args, ctx) }
            ),
            ToolSpec(
                name: "calendar_update_event",
                integration: .calendar,
                access: .write,
                title: "Update event",
                description: "Changes fields of an event. For recurring events, “scope” is required. Moving to another calendar requires both calendars to be shared and writable. Pass null to clear location, notes, or url.",
                input: Schema.object(
                    occurrenceInput
                        .merging(eventFields) { a, _ in a }
                        .merging(["scope": scope, "calendar_id": Schema.string("Move to this shared calendar")]) { a, _ in a }
                ),
                output: Schema.output(["event": eventItem], required: ["event"]),
                handler: { [self] args, ctx in try await updateEvent(args, ctx) }
            ),
            ToolSpec(
                name: "calendar_delete_event",
                integration: .calendar,
                access: .write,
                title: "Delete event",
                description: "Deletes an event. For recurring events, “scope” is required: this_occurrence, this_and_future, or all_occurrences.",
                input: Schema.object(occurrenceInput.merging(["scope": scope]) { a, _ in a }),
                output: Schema.output(["deleted": ["type": "boolean"], "scope": ["type": "string"]]),
                destructive: true,
                handler: { [self] args, ctx in try await deleteEvent(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func listCalendars(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .read)
        try await requirePermission()
        let list = try await sharedCalendars(grant).map { cal -> JSONValue in
            [
                "id": .string(cal.id),
                "name": .string(cal.title),
                "account": .string(cal.account),
                "writable": .bool(cal.allowsContentModifications && grant.writesEnabled),
            ]
        }
        return ToolOutput(["calendars": .array(list)])
    }

    private func searchEvents(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .read)
        try await requirePermission()
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        let (start, end) = try parseRange(args, tz: tz, maxDays: 366)
        let cals = try await resolveCalendars(args.stringArray("calendar_ids"), grant)
        var events = try await backend.events(from: start, to: end, calendarIDs: cals.map(\.id))
        if let query = try args.string("query")?.lowercased(), !query.isEmpty {
            events = events.filter { event in
                [event.title, event.location, event.notes].contains { $0?.lowercased().contains(query) ?? false }
            }
        }
        events.sort { ($0.startDate, $0.title) < ($1.startDate, $1.title) }
        let page = try Paging.page(events, args: args, limit: args.limit())
        return ToolOutput(.compact([
            "events": .array(page.items.map { eventJSON($0, tz: tz, detail: false) }),
            "total": .int(events.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func getEvent(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .read)
        try await requirePermission()
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        let (event, _) = try await resolveEvent(args, grant, write: false)
        return ToolOutput(["event": eventJSON(event, tz: tz, detail: true)])
    }

    private func createEvent(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .write)
        try await requirePermission()
        return try await Idempotent.run(tool: "calendar_create_event", args: args, context: ctx) { _ in
            let calendar = try await writableCalendar(args.string("calendar_id"), grant)
            let tz = try DateCodec.timeZone(args.string("time_zone"))
            let title = try args.requiredString("title")
            let isAllDay = try args.bool("all_day") ?? false
            let startRaw = try args.requiredString("start")
            let endRaw = try args.requiredString("end")

            let startDate: Date
            let endDate: Date
            if isAllDay {
                let local = TimeZone.current
                let cal = DateCodec.calendar(local)
                let startParsed = try DateCodec.parse(startRaw, field: "start")
                let endParsed = try DateCodec.parse(endRaw, field: "end")
                startDate = cal.startOfDay(for: try DateCodec.instant(startParsed, field: "start", tz: local))
                endDate = cal.startOfDay(for: try DateCodec.instant(endParsed, field: "end", tz: local))
                guard endDate >= startDate else {
                    throw ToolError.invalid("“end” must be on or after “start”.")
                }
            } else {
                startDate = try DateCodec.instant(startRaw, field: "start", tz: tz)
                endDate = try DateCodec.instant(endRaw, field: "end", tz: tz)
                guard endDate > startDate else {
                    throw ToolError.invalid("“end” must be after “start”.")
                }
            }

            let url = try parseOptionalURL(args)
            let alerts = try args.intArray("alerts_minutes_before", min: 0, max: 40320)
            let recurrence = try parseRecurrence(args)

            let draft = CalendarEventDraft(
                calendarID: calendar.id,
                title: title,
                isAllDay: isAllDay,
                startDate: startDate,
                endDate: endDate,
                timeZone: isAllDay ? nil : tz,
                location: try args.string("location"),
                notes: try args.string("notes"),
                url: url,
                alertsMinutesBefore: alerts,
                recurrence: recurrence
            )
            let created = try await backend.createEvent(draft)
            return ToolOutput(["event": eventJSON(created, tz: tz, detail: false)], summary: "Created event.")
        }
    }

    private func updateEvent(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .write)
        try await requirePermission()
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        let (event, fromOccurrenceID) = try await resolveEvent(args, grant, write: true)
        let (mutationSpan, targetOccurrenceDate) = try await resolveSpan(
            args,
            event: event,
            fromOccurrenceID: fromOccurrenceID
        )

        var patch = CalendarEventPatch()
        if let targetID = try args.string("calendar_id"), targetID != event.calendarID {
            patch.targetCalendarID = try await writableCalendar(targetID, grant).id
        }
        if let title = try args.string("title") {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolError.invalid("“title” cannot be empty.")
            }
            patch.title = title
        }

        let isAllDay = try args.bool("all_day") ?? event.isAllDay
        let startRaw = try args.string("start")
        let endRaw = try args.string("end")
        if startRaw != nil || endRaw != nil || args.has("all_day") {
            patch.isAllDay = isAllDay
            if isAllDay {
                let local = TimeZone.current
                let cal = DateCodec.calendar(local)
                let startDate = try startRaw.map {
                    cal.startOfDay(for: try DateCodec.instant(try DateCodec.parse($0, field: "start"), field: "start", tz: local))
                } ?? cal.startOfDay(for: event.startDate)
                let endDate = try endRaw.map {
                    cal.startOfDay(for: try DateCodec.instant(try DateCodec.parse($0, field: "end"), field: "end", tz: local))
                } ?? cal.startOfDay(for: max(event.startDate, event.endDate))
                guard endDate >= startDate else {
                    throw ToolError.invalid("“end” must be on or after “start”.")
                }
                patch.startDate = startDate
                patch.endDate = endDate
                patch.timeZone = nil
                patch.updateTimeZone = true
            } else {
                let duration = max(60, event.endDate.timeIntervalSince(event.startDate))
                let startDate = try startRaw.map { try DateCodec.instant($0, field: "start", tz: tz) } ?? event.startDate
                let endDate = try endRaw.map { try DateCodec.instant($0, field: "end", tz: tz) } ?? startDate.addingTimeInterval(duration)
                guard endDate > startDate else {
                    throw ToolError.invalid("“end” must be after “start”.")
                }
                patch.startDate = startDate
                patch.endDate = endDate
                if args.has("time_zone") {
                    patch.timeZone = tz
                    patch.updateTimeZone = true
                }
            }
        } else if args.has("time_zone") && !event.isAllDay {
            patch.timeZone = tz
            patch.updateTimeZone = true
        }

        if args.isPresent("location") {
            patch.location = try args.string("location")
            patch.updateLocation = true
        }
        if args.isPresent("notes") {
            patch.notes = try args.string("notes")
            patch.updateNotes = true
        }
        if args.isPresent("url") {
            patch.url = try parseOptionalURL(args)
            patch.updateURL = true
        }
        if args.has("alerts_minutes_before") {
            patch.alertsMinutesBefore = try args.intArray("alerts_minutes_before", min: 0, max: 40320) ?? []
            patch.updateAlerts = true
        }

        let updated = try await backend.updateEvent(
            eventID: event.eventID,
            occurrenceDate: targetOccurrenceDate,
            span: mutationSpan,
            patch: patch
        )
        return ToolOutput(["event": eventJSON(updated, tz: tz, detail: false)], summary: "Updated event.")
    }

    private func deleteEvent(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .write)
        try await requirePermission()
        let (event, fromOccurrenceID) = try await resolveEvent(args, grant, write: true)
        let (mutationSpan, targetOccurrenceDate) = try await resolveSpan(
            args,
            event: event,
            fromOccurrenceID: fromOccurrenceID
        )
        try await backend.deleteEvent(eventID: event.eventID, occurrenceDate: targetOccurrenceDate, span: mutationSpan)
        return ToolOutput([
            "deleted": true,
            "scope": .string(try args.string("scope") ?? "single_event"),
        ])
    }

    /// Picks the mutation span and, for `all_occurrences`, rebases onto the series master (`occurrenceDate = nil`).
    private func resolveSpan(
        _ args: Args,
        event: CalendarEvent,
        fromOccurrenceID: Bool
    ) async throws -> (CalendarMutationSpan, Date?) {
        guard let scope = try args.oneOf("scope", ["this_occurrence", "this_and_future", "all_occurrences"]) else {
            if event.isRecurring {
                throw ToolError(
                    .ambiguous,
                    "This is a recurring event, so “scope” is required.",
                    remedy: "Pass scope = this_occurrence, this_and_future, or all_occurrences."
                )
            }
            return (.thisEvent, fromOccurrenceID ? event.occurrenceDate : nil)
        }
        if !event.isRecurring {
            return (.thisEvent, fromOccurrenceID ? event.occurrenceDate : nil)
        }
        switch scope {
        case "this_occurrence":
            guard fromOccurrenceID else {
                throw ToolError(
                    .ambiguous,
                    "Changing one occurrence requires “occurrence_id”.",
                    remedy: "Find the occurrence with calendar_search_events."
                )
            }
            return (.thisEvent, event.occurrenceDate)
        case "this_and_future":
            return (.futureEvents, fromOccurrenceID ? event.occurrenceDate : nil)
        default:
            // Rebase onto the series master so futureEvents covers every occurrence.
            return (.futureEvents, nil)
        }
    }

    private func parseOptionalURL(_ args: Args) throws -> URL? {
        guard let raw = try args.string("url") else { return nil }
        guard let url = URL(string: raw), url.scheme != nil else {
            throw ToolError.invalid("“url” is not a valid URL.")
        }
        return url
    }

    private func parseRecurrence(_ args: Args) throws -> CalendarRecurrence? {
        guard let obj = try args.object("recurrence") else { return nil }
        guard let frequency = try obj.oneOf("frequency", ["daily", "weekly", "monthly", "yearly"]) else {
            throw ToolError.invalid("“recurrence.frequency” is required.")
        }
        let interval = try obj.int("interval", min: 1, max: 999) ?? 1
        let count = try obj.int("count", min: 1, max: 999)
        let until = try obj.string("until")
        if let until {
            _ = try DateCodec.parse(until, field: "recurrence.until")
        }
        return CalendarRecurrence(frequency: frequency, interval: interval, count: count, until: until)
    }

    // MARK: Free time

    private func findFreeTime(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.calendar, .read)
        try await requirePermission()
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        let cal = DateCodec.calendar(tz)
        let (start, end) = try parseRange(args, tz: tz, maxDays: 62)
        let duration = TimeInterval(try args.requiredInt("duration_minutes", min: 5, max: 1440) * 60)
        let workStart = try DateCodec.minutesOfDay(args.string("working_hours_start") ?? "09:00", field: "working_hours_start")
        let workEnd = try DateCodec.minutesOfDay(args.string("working_hours_end") ?? "17:00", field: "working_hours_end")
        guard workEnd > workStart else {
            throw ToolError.invalid("“working_hours_end” must be after “working_hours_start”.")
        }
        let dayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        let workingDays = Set(try args.stringArray("working_days") ?? ["mon", "tue", "wed", "thu", "fri"])
        guard workingDays.isSubset(of: Set(dayNames)), !workingDays.isEmpty else {
            throw ToolError.invalid("“working_days” must use mon, tue, wed, thu, fri, sat, sun.")
        }
        let allDayBlocks = try args.bool("all_day_events_block") ?? false
        let limit = try args.int("limit", min: 1, max: 100) ?? 20
        let cals = try await resolveCalendars(args.stringArray("calendar_ids"), grant)

        let events = try await backend.events(from: start, to: end, calendarIDs: cals.map(\.id))
        var busy: [(Date, Date)] = events.compactMap { event in
            if event.status == "canceled" || event.availability == "free" { return nil }
            if event.isAllDay && !allDayBlocks { return nil }
            if let me = event.attendees.first(where: \.isCurrentUser), me.status == "declined" { return nil }
            return (event.startDate, event.endDate)
        }
        busy.sort { $0.0 < $1.0 }
        var merged: [(Date, Date)] = []
        for interval in busy {
            if let last = merged.last, interval.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, interval.1)
            } else {
                merged.append(interval)
            }
        }

        var slots: [JSONValue] = []
        var truncated = false
        var day = cal.startOfDay(for: start)
        outer: while day < end {
            let weekdayIndex = cal.component(.weekday, from: day) - 1
            if (0..<dayNames.count).contains(weekdayIndex), workingDays.contains(dayNames[weekdayIndex]) {
                let dayStart = cal.date(bySettingHour: workStart / 60, minute: workStart % 60, second: 0, of: day)
                let dayEnd: Date? = workEnd == 1440
                    ? cal.date(byAdding: .day, value: 1, to: day)
                    : cal.date(bySettingHour: workEnd / 60, minute: workEnd % 60, second: 0, of: day)
                if let dayStart, let dayEnd, dayEnd > dayStart {
                    var cursor = max(dayStart, start)
                    let windowEnd = min(dayEnd, end)
                    for busyInterval in merged where busyInterval.1 > cursor && busyInterval.0 < windowEnd {
                        if busyInterval.0.timeIntervalSince(cursor) >= duration {
                            if slots.count >= limit { truncated = true; break outer }
                            slots.append(slotJSON(cursor, busyInterval.0, tz))
                        }
                        cursor = max(cursor, busyInterval.1)
                    }
                    if windowEnd.timeIntervalSince(cursor) >= duration {
                        if slots.count >= limit { truncated = true; break outer }
                        slots.append(slotJSON(cursor, windowEnd, tz))
                    }
                }
            }
            guard let nextDay = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = nextDay
        }
        return ToolOutput(
            [
                "slots": .array(slots),
                "time_zone": .string(tz.identifier),
                "truncated": .bool(truncated),
            ],
            summary: "\(slots.count) free slot\(slots.count == 1 ? "" : "s") of at least \(Int(duration / 60)) minutes."
        )
    }

    private func slotJSON(_ start: Date, _ end: Date, _ tz: TimeZone) -> JSONValue {
        [
            "start": .string(DateCodec.iso(start, tz: tz)),
            "end": .string(DateCodec.iso(end, tz: tz)),
            "duration_minutes": .int(Int(end.timeIntervalSince(start) / 60)),
        ]
    }
}
