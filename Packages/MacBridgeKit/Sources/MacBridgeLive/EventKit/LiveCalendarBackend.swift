public import Foundation
import EventKit
import MacBridgeCore
public import MacBridgeIntegrations

/// Calendar over EventKit.
public struct LiveCalendarBackend: CalendarBackend {
    private let events = EventStore.shared

    public init() {}

    public func permission() async -> PermissionState { EventStore.permission(.event) }
    public func requestPermission() async -> PermissionState { await events.requestPermission(.event) }

    public func calendars() async throws -> [CalendarInfo] {
        try await events.perform { store in
            store.calendars(for: .event).map {
                CalendarInfo(id: $0.calendarIdentifier, title: $0.title, account: EventStore.account($0), isWritable: $0.allowsContentModifications, color: EventStore.color($0))
            }
        }
    }

    public func occurrences(in calendarIDs: Set<String>, from start: Date, to end: Date) async throws -> [CalendarEvent] {
        try await events.perform { store in
            let calendars = store.calendars(for: .event).filter { calendarIDs.contains($0.calendarIdentifier) }
            guard !calendars.isEmpty else { return [] }
            // EventKit limits one predicate to four years; the tools ask for far less.
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
            return store.events(matching: predicate).compactMap(EventMapping.event)
        }
    }

    public func event(id: String) async throws -> CalendarEvent? {
        try await events.perform { store in store.event(withIdentifier: id).flatMap(EventMapping.event) }
    }

    public func occurrence(eventID: String, originalStart: Date) async throws -> CalendarEvent? {
        try await events.perform { store in
            try EventMapping.find(eventID, originalStart: originalStart, in: store).flatMap(EventMapping.event)
        }
    }

    public func create(_ draft: CalendarEventDraft) async throws -> CalendarEvent {
        try await events.write { store in
            guard let calendar = store.calendar(withIdentifier: draft.calendarID) else { throw ToolError.stale("The calendar") }
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = draft.title
            EventMapping.setTimes(event, start: draft.start, end: draft.end, allDay: draft.isAllDay, zone: draft.timeZone)
            event.location = draft.location
            event.notes = draft.notes
            event.url = draft.url
            event.alarms = draft.alertMinutesBefore.map { EKAlarm(relativeOffset: TimeInterval(-$0 * 60)) }
            if let recurrence = draft.recurrence {
                event.recurrenceRules = [EventMapping.rule(recurrence, zone: draft.isAllDay ? .current : draft.timeZone)]
            }
            try store.save(event, span: .thisEvent, commit: true)
            guard let saved = EventMapping.event(event) else { throw ToolError(.internalError, "The event was saved but couldn't be read back.") }
            return saved
        }
    }

    public func update(_ target: CalendarEventTarget, _ changes: CalendarEventChanges, span: CalendarSpan) async throws -> CalendarEvent {
        try await events.write { store in
            let event = try EventMapping.target(target, span: span, in: store)
            if let calendarID = changes.calendarID {
                guard let calendar = store.calendar(withIdentifier: calendarID) else { throw ToolError.stale("The calendar") }
                event.calendar = calendar
            }
            if let title = changes.title { event.title = title }
            if changes.start != nil || changes.end != nil || changes.isAllDay != nil || changes.timeZone != nil {
                let allDay = changes.isAllDay ?? event.isAllDay
                let start = changes.start ?? event.startDate!
                let end = changes.end ?? EventMapping.exclusiveEnd(event)
                EventMapping.setTimes(event, start: start, end: end, allDay: allDay, zone: changes.timeZone ?? event.timeZone ?? .current)
            }
            if let location = changes.location { event.location = location }
            if let notes = changes.notes { event.notes = notes }
            if let url = changes.url { event.url = url }
            if let alerts = changes.alertMinutesBefore { event.alarms = alerts.map { EKAlarm(relativeOffset: TimeInterval(-$0 * 60)) } }
            try store.save(event, span: span == .thisOccurrence ? .thisEvent : .futureEvents, commit: true)
            guard let saved = EventMapping.event(event) else { throw ToolError(.internalError, "The event was saved but couldn't be read back.") }
            return saved
        }
    }

    public func delete(_ target: CalendarEventTarget, span: CalendarSpan) async throws {
        try await events.write { store in
            let event = try EventMapping.target(target, span: span, in: store)
            try store.remove(event, span: span == .thisOccurrence ? .thisEvent : .futureEvents, commit: true)
        }
    }
}

/// Conversions between EventKit and the integration model. Internal for tests.
enum EventMapping {
    /// The occurrence or series a change applies to. Whole-series changes start from the first occurrence.
    static func target(_ target: CalendarEventTarget, span: CalendarSpan, in store: EKEventStore) throws -> EKEvent {
        if span != .allOccurrences, let originalStart = target.originalStart {
            guard let occurrence = try find(target.eventID, originalStart: originalStart, in: store) else { throw ToolError.stale("That occurrence") }
            return occurrence
        }
        guard let event = store.event(withIdentifier: target.eventID) else { throw ToolError.stale("The event") }
        return event
    }

    /// Finds an occurrence by when it was originally scheduled, even if it was moved.
    static func find(_ eventID: String, originalStart: Date, in store: EKEventStore) throws -> EKEvent? {
        guard let series = store.event(withIdentifier: eventID), let calendar = series.calendar else { return nil }
        // Look near the original time first; moved occurrences may be up to a year away.
        for days in [2.0, 370.0] {
            let window = days * 86_400
            let predicate = store.predicateForEvents(withStart: originalStart - window, end: originalStart + window, calendars: [calendar])
            if let match = store.events(matching: predicate).first(where: { $0.eventIdentifier == eventID && $0.occurrenceDate == originalStart }) {
                return match
            }
        }
        return nil
    }

    static func event(_ event: EKEvent) -> CalendarEvent? {
        guard let id = event.eventIdentifier, let calendar = event.calendar, let start = event.startDate else { return nil }
        let recurrence = event.recurrenceRules?.first.map { rule(from: $0, zone: event.timeZone ?? .current) }
        let organizer = event.organizer?.url
        return CalendarEvent(
            id: id,
            calendarID: calendar.calendarIdentifier,
            title: event.title ?? "",
            start: start,
            end: exclusiveEnd(event),
            isAllDay: event.isAllDay,
            timeZone: event.isAllDay ? nil : event.timeZone,
            location: event.location,
            notes: event.notes,
            url: event.url,
            availability: availability(event.availability),
            status: status(event.status),
            attendees: (event.attendees ?? []).map { attendee($0, organizer: organizer) },
            recurrence: recurrence,
            originalStart: recurrence != nil || event.isDetached ? event.occurrenceDate : nil,
            alertMinutesBefore: (event.alarms ?? []).compactMap { $0.absoluteDate == nil ? Int((-$0.relativeOffset / 60).rounded()) : nil }
        )
    }

    /// EventKit ends all-day events at 23:59:59 on the last day; the model uses the next midnight.
    static func exclusiveEnd(_ event: EKEvent) -> Date {
        guard let end = event.endDate else { return event.startDate ?? .distantPast }
        guard event.isAllDay else { return end }
        let calendar = Calendar.gregorian(in: event.timeZone ?? .current)
        let lastDay = calendar.startOfDay(for: end.addingTimeInterval(end == calendar.startOfDay(for: end) ? -1 : 0))
        return calendar.date(byAdding: .day, value: 1, to: lastDay) ?? end
    }

    static func setTimes(_ event: EKEvent, start: Date, end: Date, allDay: Bool, zone: TimeZone) {
        event.isAllDay = allDay
        // All-day events float: they're on the same days in every time zone.
        event.timeZone = allDay ? nil : zone
        event.startDate = start
        event.endDate = allDay ? max(start, end.addingTimeInterval(-1)) : end
    }

    static func rule(_ recurrence: CalendarRecurrence, zone: TimeZone) -> EKRecurrenceRule {
        let frequency: EKRecurrenceFrequency = switch recurrence.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        }
        var end: EKRecurrenceEnd?
        if let count = recurrence.count {
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else if let until = recurrence.until {
            // The last day is inclusive: end the series at the end of that day.
            let calendar = Calendar.gregorian(in: zone)
            if let day = calendar.date(from: DateComponents(year: until.year, month: until.month, day: until.day)),
               let next = calendar.date(byAdding: .day, value: 1, to: day) {
                end = EKRecurrenceEnd(end: next.addingTimeInterval(-1))
            }
        }
        return EKRecurrenceRule(recurrenceWith: frequency, interval: max(1, recurrence.interval), end: end)
    }

    static func rule(from rule: EKRecurrenceRule, zone: TimeZone) -> CalendarRecurrence {
        let frequency: RecurrenceFrequency = switch rule.frequency {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        @unknown default: .daily
        }
        let isComplex = rule.daysOfTheWeek?.isEmpty == false || rule.daysOfTheMonth?.isEmpty == false
            || rule.monthsOfTheYear?.isEmpty == false || rule.weeksOfTheYear?.isEmpty == false
            || rule.daysOfTheYear?.isEmpty == false || rule.setPositions?.isEmpty == false
        let count = rule.recurrenceEnd.flatMap { $0.occurrenceCount > 0 ? $0.occurrenceCount : nil }
        let until = rule.recurrenceEnd?.endDate.map { Calendar.gregorian(in: zone).dateComponents([.year, .month, .day], from: $0) }
        return CalendarRecurrence(frequency: frequency, interval: rule.interval, count: count, until: until, isComplex: isComplex)
    }

    static func availability(_ value: EKEventAvailability) -> CalendarAvailability {
        switch value {
        case .busy: .busy
        case .free: .free
        case .tentative: .tentative
        case .unavailable: .unavailable
        case .notSupported: .notSupported
        @unknown default: .busy
        }
    }

    static func status(_ value: EKEventStatus) -> CalendarEventStatus {
        switch value {
        case .confirmed: .confirmed
        case .tentative: .tentative
        case .canceled: .canceled
        case .none: .none
        @unknown default: .none
        }
    }

    static func participation(_ value: EKParticipantStatus) -> CalendarParticipation {
        switch value {
        case .pending: .pending
        case .accepted: .accepted
        case .declined: .declined
        case .tentative: .tentative
        case .delegated: .delegated
        case .completed: .completed
        case .inProcess: .inProcess
        case .unknown: .unknown
        @unknown default: .unknown
        }
    }

    static func email(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        return url.absoluteString.dropFirst("mailto:".count).removingPercentEncoding
    }

    private static func attendee(_ participant: EKParticipant, organizer: URL?) -> CalendarAttendee {
        CalendarAttendee(
            name: participant.name,
            email: email(participant.url),
            status: participation(participant.participantStatus),
            isOrganizer: participant.url == organizer || participant.participantRole == .chair,
            isCurrentUser: participant.isCurrentUser
        )
    }
}
