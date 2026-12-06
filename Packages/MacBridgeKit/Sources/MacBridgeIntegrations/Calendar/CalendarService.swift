public import Foundation
public import MacBridgeCore

/// Calendar tools over a ``CalendarBackend``.
public struct CalendarService: IntegrationService {
    public let backend: any CalendarBackend
    public var integration: Integration { .calendar }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Calendars") }

    /// Longest range `calendar_search_events` accepts.
    static let maxSearchDays = 366
    /// Longest range `calendar_find_free_time` accepts.
    static let maxFreeTimeDays = 62
    static let notesLimit = 4000
    static let attendeeLimit = 50

    public init(backend: any CalendarBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }

    public func resources() async throws -> [ShareableResource] {
        try await backend.calendars().map {
            ShareableResource(id: $0.id, title: $0.title, group: $0.account, isReadOnly: !$0.isWritable)
        }
    }

    public var tools: [ToolDefinition] {
        [listCalendars, searchEvents, getEvent, findFreeTime, createEvent, updateEvent, deleteEvent]
    }

    // MARK: Shared steps

    func ready(_ context: ToolContext, _ access: Access) async throws -> IntegrationGrant {
        let grant = try context.require(.calendar, access)
        try await backend.permission().require(for: .calendar)
        return grant
    }

    /// Shared calendars that still exist, keyed by ID.
    func sharedCalendars(_ grant: IntegrationGrant) async throws -> [String: CalendarInfo] {
        let all = try await backendCall("Reading calendars") { try await backend.calendars() }
        return Dictionary(all.filter { grant.selected.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A shared calendar that accepts changes.
    func writableCalendar(_ id: String, in calendars: [String: CalendarInfo], grant: IntegrationGrant) throws(ToolError) -> CalendarInfo {
        guard grant.selected.contains(id) else { throw .notShared("The calendar “\(id)”", in: .calendar) }
        guard let calendar = calendars[id] else { throw .stale("The calendar “\(id)”") }
        guard calendar.isWritable else {
            throw ToolError(.readOnly, "The calendar “\(calendar.title)” doesn't accept changes (it's a subscribed or delegated calendar).",
                            remedy: "Choose a different calendar from calendar_list_calendars.")
        }
        return calendar
    }

    /// The event (and occurrence) a call refers to, if it's in a shared calendar.
    func resolve(eventID: String?, occurrenceID: String?, grant: IntegrationGrant) async throws -> (event: CalendarEvent, occurrence: Date?) {
        let id: String
        var originalStart: Date?
        switch (eventID, occurrenceID) {
        case (nil, nil):
            throw ToolError.invalidArgument("Pass “occurrence_id” or “event_id” from calendar_search_events.")
        case (.some, .some):
            throw ToolError.invalidArgument("Pass either “occurrence_id” or “event_id”, not both.")
        case (let eventID?, nil):
            id = eventID
        case (nil, let occurrenceID?):
            let fields = try OpaqueReference.decode("occ", occurrenceID, argument: "occurrence_id")
            guard let event = fields["e"]?.stringValue, let seconds = fields["o"]?.doubleValue else {
                throw ToolError.invalidArgument("“occurrence_id” is not a valid reference.")
            }
            id = event
            originalStart = Date(timeIntervalSince1970: seconds)
        }
        let event = try await backendCall("Reading the event") { try await backend.event(id: id) }
        guard let event, grant.selected.contains(event.calendarID) else { throw ToolError.notFound("The event") }
        guard event.isRecurring, let originalStart else { return (event, nil) }
        let occurrence = try await backendCall("Reading the event") { try await backend.occurrence(eventID: id, originalStart: originalStart) }
        guard let occurrence, grant.selected.contains(occurrence.calendarID) else { throw ToolError.stale("That occurrence") }
        return (occurrence, originalStart)
    }

    /// Which part of a series a change applies to.
    func span(for event: CalendarEvent, occurrence: Date?, scope: CalendarSpan?, verb: String) throws(ToolError) -> CalendarSpan {
        guard event.isRecurring else { return .thisOccurrence }
        guard let scope else {
            throw .invalidArgument(
                "This is a recurring event, so “scope” is required: this_occurrence, this_and_future, or all_occurrences.",
                remedy: "Ask the user which occurrences to \(verb) if it isn't clear."
            )
        }
        if scope != .allOccurrences, occurrence == nil {
            throw .invalidArgument("To \(verb) \(scope == .thisOccurrence ? "one occurrence" : "this and future occurrences"), pass its “occurrence_id” from calendar_search_events instead of “event_id”.")
        }
        return scope
    }
}

// MARK: - Output

struct CalendarJSON: Encodable {
    var id: String
    var title: String
    var account: String
    var writable: Bool
    var color: String?

    init(_ calendar: CalendarInfo, grant: IntegrationGrant) {
        id = calendar.id
        title = calendar.title
        account = calendar.account
        writable = calendar.isWritable && grant.canWrite
        color = calendar.color
    }
}

struct EventJSON: Encodable {
    var occurrenceId: String
    var eventId: String
    var calendarId: String
    var title: String
    var start: String
    var end: String
    var allDay: Bool
    var location: String?
    var recurring: Bool
    var availability: CalendarAvailability?
    var myStatus: CalendarParticipation?
    // Details
    var calendarTitle: String?
    var timeZone: String?
    var notes: String?
    var notesTruncated: Bool?
    var url: String?
    var status: CalendarEventStatus?
    var attendees: [AttendeeJSON]?
    var attendeesTotal: Int?
    var recurrence: RecurrenceJSON?
    var alertsMinutesBefore: [Int]?

    struct AttendeeJSON: Encodable {
        var name: String?
        var email: String?
        var status: CalendarParticipation
        var organizer: Bool?
        var me: Bool?
    }

    struct RecurrenceJSON: Encodable {
        var frequency: RecurrenceFrequency
        var interval: Int
        var count: Int?
        var until: String?
        /// The rule has parts (such as specific weekdays) that MacBridge can't edit.
        var complex: Bool?
    }

    static func occurrenceID(_ event: CalendarEvent) -> String {
        let anchor = event.originalStart ?? event.start
        return OpaqueReference.encode("occ", ["e": .string(event.id), "o": .double(anchor.timeIntervalSince1970)])
    }

    /// Compact form for search results.
    init(summary event: CalendarEvent, zone: TimeZone, macZone: TimeZone) {
        occurrenceId = Self.occurrenceID(event)
        eventId = event.id
        calendarId = event.calendarID
        title = event.title
        allDay = event.isAllDay
        if event.isAllDay {
            // All-day events are floating: they're on the same days wherever the user is.
            start = DateOutput.day(event.start, in: macZone)
            end = DateOutput.day(max(event.start, event.end.addingTimeInterval(-1)), in: macZone)
        } else {
            start = DateOutput.instant(event.start, in: zone)
            end = DateOutput.instant(event.end, in: zone)
        }
        location = event.location?.nonEmpty
        recurring = event.isRecurring
        availability = event.availability == .busy ? nil : event.availability
        myStatus = event.myParticipation
    }

    /// Full form for get, create and update.
    init(detail event: CalendarEvent, calendar: CalendarInfo?, zone: TimeZone, macZone: TimeZone) {
        self.init(summary: event, zone: zone, macZone: macZone)
        calendarTitle = calendar?.title
        timeZone = event.timeZone?.identifier
        let notes = TruncatedText(event.notes, limit: CalendarService.notesLimit)
        self.notes = notes?.text
        notesTruncated = notes?.truncated == true ? true : nil
        url = event.url?.absoluteString
        status = event.status == .none ? nil : event.status
        if !event.attendees.isEmpty {
            attendees = event.attendees.prefix(CalendarService.attendeeLimit).map {
                AttendeeJSON(name: $0.name, email: $0.email, status: $0.status, organizer: $0.isOrganizer ? true : nil, me: $0.isCurrentUser ? true : nil)
            }
            attendeesTotal = event.attendees.count
        }
        recurrence = event.recurrence.map {
            RecurrenceJSON(frequency: $0.frequency, interval: $0.interval, count: $0.count, until: $0.until.flatMap(DateOutput.day), complex: $0.isComplex ? true : nil)
        }
        alertsMinutesBefore = event.alertMinutesBefore
    }
}

// MARK: - Shared schema fields

enum CalendarFields {
    static let eventID = Schema.string("The event_id from calendar_search_events. For recurring events, prefer occurrence_id.")
    static let occurrenceID = Schema.string("The occurrence_id from calendar_search_events. Identifies one occurrence of a recurring event.")
    static let scope = Schema.string(
        "Required for recurring events: which occurrences to change.",
        oneOf: CalendarSpan.allCases.map(\.rawValue)
    )
    static let calendarIDs = Schema.array(of: .string(), "Only these shared calendars (IDs from calendar_list_calendars). Defaults to all shared calendars.", maxItems: 100)
    static let alerts = Schema.array(
        of: .integer(nil, min: 0, max: 40320),
        "Alerts, in minutes before the start (0 to 40320, which is four weeks).",
        maxItems: 5
    )
    static let location = Schema.string("Location text.", maxLength: 1000)
    static let notes = Schema.string("Notes.", maxLength: 20000)
    static let url = Schema.string("A URL to attach, such as a video call link.", maxLength: 2000)
}
