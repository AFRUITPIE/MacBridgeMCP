public import Foundation

/// Access to the user's calendars. The live implementation wraps EventKit;
/// tests use ``FakeCalendarBackend``. Implementations do no grant checks:
/// the tools filter by what the user shared before and after every call.
public protocol CalendarBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func calendars() async throws -> [CalendarInfo]
    /// Occurrences overlapping `start..<end` in the given calendars, with recurring events expanded.
    func occurrences(in calendarIDs: Set<String>, from start: Date, to end: Date) async throws -> [CalendarEvent]
    /// An event by ID: its next occurrence for recurring events (as EventKit returns it).
    func event(id: String) async throws -> CalendarEvent?
    /// The occurrence of a recurring event that originally started at `originalStart`.
    func occurrence(eventID: String, originalStart: Date) async throws -> CalendarEvent?
    func create(_ draft: CalendarEventDraft) async throws -> CalendarEvent
    /// Applies `changes` to the occurrence (or the whole series, per `span`). Returns the updated occurrence.
    func update(_ target: CalendarEventTarget, _ changes: CalendarEventChanges, span: CalendarSpan) async throws -> CalendarEvent
    func delete(_ target: CalendarEventTarget, span: CalendarSpan) async throws
}

public struct CalendarInfo: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// The account (source) name, such as “iCloud” or “Work”.
    public var account: String
    public var isWritable: Bool
    /// `#RRGGBB`, for display.
    public var color: String?

    public init(id: String, title: String, account: String, isWritable: Bool, color: String? = nil) {
        self.id = id
        self.title = title
        self.account = account
        self.isWritable = isWritable
        self.color = color
    }
}

public enum CalendarAvailability: String, Sendable, Codable {
    case busy, free, tentative, unavailable, notSupported = "not_supported"
}

public enum CalendarEventStatus: String, Sendable, Codable {
    case none, confirmed, tentative, canceled
}

public enum CalendarParticipation: String, Sendable, Codable {
    case unknown, pending, accepted, declined, tentative, delegated, completed, inProcess = "in_process"
}

public struct CalendarAttendee: Sendable, Equatable, Codable {
    public var name: String?
    public var email: String?
    public var status: CalendarParticipation
    public var isOrganizer: Bool
    public var isCurrentUser: Bool

    public init(name: String?, email: String?, status: CalendarParticipation, isOrganizer: Bool = false, isCurrentUser: Bool = false) {
        self.name = name
        self.email = email
        self.status = status
        self.isOrganizer = isOrganizer
        self.isCurrentUser = isCurrentUser
    }
}

public enum RecurrenceFrequency: String, Sendable, Codable, CaseIterable {
    case daily, weekly, monthly, yearly
}

/// A simple recurrence rule. Complex rules from other apps are reported as `isComplex`
/// and are kept as they are unless the assistant replaces them.
public struct CalendarRecurrence: Sendable, Equatable {
    public var frequency: RecurrenceFrequency
    public var interval: Int
    public var count: Int?
    /// The last day an occurrence may start on (inclusive).
    public var until: DateComponents?
    /// The rule also uses days of the week, months or positions this model doesn't describe.
    public var isComplex: Bool

    public init(frequency: RecurrenceFrequency, interval: Int = 1, count: Int? = nil, until: DateComponents? = nil, isComplex: Bool = false) {
        self.frequency = frequency
        self.interval = interval
        self.count = count
        self.until = until
        self.isComplex = isComplex
    }
}

/// One occurrence of an event (or the only one, for non-recurring events).
public struct CalendarEvent: Sendable, Equatable {
    /// Stable for the whole series.
    public var id: String
    public var calendarID: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    /// The event's own time zone; `nil` for floating events.
    public var timeZone: TimeZone?
    public var location: String?
    public var notes: String?
    public var url: URL?
    public var availability: CalendarAvailability
    public var status: CalendarEventStatus
    public var attendees: [CalendarAttendee]
    public var recurrence: CalendarRecurrence?
    /// For recurring events: when this occurrence was scheduled before any edit.
    /// It identifies the occurrence even after it was moved.
    public var originalStart: Date?
    public var alertMinutesBefore: [Int]

    public init(
        id: String,
        calendarID: String,
        title: String,
        start: Date,
        end: Date,
        isAllDay: Bool = false,
        timeZone: TimeZone? = nil,
        location: String? = nil,
        notes: String? = nil,
        url: URL? = nil,
        availability: CalendarAvailability = .busy,
        status: CalendarEventStatus = .none,
        attendees: [CalendarAttendee] = [],
        recurrence: CalendarRecurrence? = nil,
        originalStart: Date? = nil,
        alertMinutesBefore: [Int] = []
    ) {
        self.id = id
        self.calendarID = calendarID
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.timeZone = timeZone
        self.location = location
        self.notes = notes
        self.url = url
        self.availability = availability
        self.status = status
        self.attendees = attendees
        self.recurrence = recurrence
        self.originalStart = originalStart
        self.alertMinutesBefore = alertMinutesBefore
    }

    public var isRecurring: Bool { recurrence != nil }

    /// The current user's response, if they were invited.
    public var myParticipation: CalendarParticipation? {
        attendees.first(where: \.isCurrentUser)?.status
    }

    /// Whether this event occupies time for free/busy purposes.
    public var blocksTime: Bool {
        status != .canceled && availability != .free && myParticipation != .declined
    }
}

public struct CalendarEventDraft: Sendable, Equatable {
    public var calendarID: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    public var timeZone: TimeZone
    public var location: String?
    public var notes: String?
    public var url: URL?
    public var alertMinutesBefore: [Int]
    public var recurrence: CalendarRecurrence?

    public init(
        calendarID: String, title: String, start: Date, end: Date, isAllDay: Bool, timeZone: TimeZone,
        location: String? = nil, notes: String? = nil, url: URL? = nil, alertMinutesBefore: [Int] = [], recurrence: CalendarRecurrence? = nil
    ) {
        self.calendarID = calendarID
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.timeZone = timeZone
        self.location = location
        self.notes = notes
        self.url = url
        self.alertMinutesBefore = alertMinutesBefore
        self.recurrence = recurrence
    }
}

/// Field changes; `nil` leaves a field as it is.
public struct CalendarEventChanges: Sendable, Equatable {
    public var title: String?
    public var start: Date?
    public var end: Date?
    public var isAllDay: Bool?
    public var timeZone: TimeZone?
    /// `.some(nil)` clears the field.
    public var location: String??
    public var notes: String??
    public var url: URL??
    public var alertMinutesBefore: [Int]?
    public var calendarID: String?

    public init() {}

    public var isEmpty: Bool { self == CalendarEventChanges() }
}

/// Which event or occurrence to change.
public struct CalendarEventTarget: Sendable, Equatable {
    public var eventID: String
    /// `nil` for non-recurring events and whole-series changes.
    public var originalStart: Date?

    public init(eventID: String, originalStart: Date? = nil) {
        self.eventID = eventID
        self.originalStart = originalStart
    }
}

public enum CalendarSpan: String, Sendable, Codable, CaseIterable {
    case thisOccurrence = "this_occurrence"
    case thisAndFuture = "this_and_future"
    case allOccurrences = "all_occurrences"
}
