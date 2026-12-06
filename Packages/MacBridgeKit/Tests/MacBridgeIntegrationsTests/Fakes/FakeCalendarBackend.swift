import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

/// An in-memory calendar store with simple recurrence expansion, so tools can be
/// tested without EventKit or the user's data.
final class FakeCalendarBackend: CalendarBackend {
    struct State {
        var permission = PermissionState.authorized
        var calendars: [CalendarInfo] = []
        /// Single events and series masters.
        var events: [CalendarEvent] = []
        /// Per series: edited (or deleted, `nil`) occurrences keyed by original start.
        var exceptions: [String: [Date: CalendarEvent?]] = [:]
        var updates: [(CalendarEventTarget, CalendarEventChanges, CalendarSpan)] = []
        var deletes: [(CalendarEventTarget, CalendarSpan)] = []
        var creates: [CalendarEventDraft] = []
        var nextID = 1
        var failure: (any Error)?
    }

    let state = Mutex(State())
    let zone: TimeZone

    init(zone: TimeZone = ToolHarness.losAngeles, calendars: [CalendarInfo] = [], events: [CalendarEvent] = []) {
        self.zone = zone
        state.withLock {
            $0.calendars = calendars
            $0.events = events
        }
    }

    var creates: [CalendarEventDraft] { state.withLock(\.creates) }
    var updates: [(CalendarEventTarget, CalendarEventChanges, CalendarSpan)] { state.withLock(\.updates) }
    var deletes: [(CalendarEventTarget, CalendarSpan)] { state.withLock(\.deletes) }
    var allEvents: [CalendarEvent] { state.withLock(\.events) }

    func setPermission(_ permission: PermissionState) { state.withLock { $0.permission = permission } }
    func failNextCall(with error: any Error) { state.withLock { $0.failure = error } }

    private func checkFailure() throws {
        if let failure = state.withLock({ state in defer { state.failure = nil }; return state.failure }) { throw failure }
    }

    // MARK: CalendarBackend

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }

    func calendars() async throws -> [CalendarInfo] {
        try checkFailure()
        return state.withLock(\.calendars)
    }

    func occurrences(in calendarIDs: Set<String>, from start: Date, to end: Date) async throws -> [CalendarEvent] {
        try checkFailure()
        return state.withLock { state in
            state.events.flatMap { expand($0, until: end, exceptions: state.exceptions[$0.id] ?? [:]) }
                .filter { calendarIDs.contains($0.calendarID) && $0.end > start && $0.start < end }
        }
    }

    func event(id: String) async throws -> CalendarEvent? {
        try checkFailure()
        return state.withLock { state in
            guard let event = state.events.first(where: { $0.id == id }) else { return nil }
            guard event.isRecurring else { return event }
            var first = event
            first.originalStart = event.start
            return first
        }
    }

    func occurrence(eventID: String, originalStart: Date) async throws -> CalendarEvent? {
        try checkFailure()
        return state.withLock { state in
            guard let master = state.events.first(where: { $0.id == eventID }) else { return nil }
            return expand(master, until: originalStart.addingTimeInterval(1), exceptions: state.exceptions[eventID] ?? [:])
                .first { $0.originalStart == originalStart }
        }
    }

    func create(_ draft: CalendarEventDraft) async throws -> CalendarEvent {
        try checkFailure()
        return state.withLock { state in
            state.creates.append(draft)
            let event = CalendarEvent(
                id: "new-\(state.nextID)", calendarID: draft.calendarID, title: draft.title, start: draft.start, end: draft.end,
                isAllDay: draft.isAllDay, timeZone: draft.isAllDay ? nil : draft.timeZone, location: draft.location, notes: draft.notes,
                url: draft.url, recurrence: draft.recurrence, alertMinutesBefore: draft.alertMinutesBefore
            )
            state.nextID += 1
            state.events.append(event)
            return event
        }
    }

    func update(_ target: CalendarEventTarget, _ changes: CalendarEventChanges, span: CalendarSpan) async throws -> CalendarEvent {
        try checkFailure()
        return try state.withLock { state in
            state.updates.append((target, changes, span))
            guard let index = state.events.firstIndex(where: { $0.id == target.eventID }) else { throw ToolError.stale("The event") }
            let master = state.events[index]
            guard master.isRecurring, span != .allOccurrences, let originalStart = target.originalStart else {
                state.events[index] = Self.apply(changes, to: master)
                return state.events[index]
            }
            guard let occurrence = expand(master, until: originalStart.addingTimeInterval(1), exceptions: state.exceptions[master.id] ?? [:])
                .first(where: { $0.originalStart == originalStart })
            else { throw ToolError.stale("The occurrence") }
            switch span {
            case .thisOccurrence:
                let edited = Self.apply(changes, to: occurrence)
                state.exceptions[master.id, default: [:]][originalStart] = .some(edited)
                return edited
            default:
                // Split the series: the old one ends before this occurrence, a new one starts here.
                state.events[index].recurrence?.count = nil
                state.events[index].recurrence?.until = Calendar.gregorian(in: zone).dateComponents(
                    [.year, .month, .day], from: originalStart.addingTimeInterval(-86_400))
                var series = Self.apply(changes, to: occurrence)
                series.id = "\(master.id)-split-\(state.nextID)"
                series.originalStart = nil
                state.nextID += 1
                state.events.append(series)
                var first = series
                first.originalStart = series.start
                return first
            }
        }
    }

    func delete(_ target: CalendarEventTarget, span: CalendarSpan) async throws {
        try checkFailure()
        try state.withLock { state in
            state.deletes.append((target, span))
            guard let index = state.events.firstIndex(where: { $0.id == target.eventID }) else { throw ToolError.stale("The event") }
            guard state.events[index].isRecurring, span != .allOccurrences, let originalStart = target.originalStart else {
                state.events.remove(at: index)
                return
            }
            if span == .thisOccurrence {
                state.exceptions[target.eventID, default: [:]][originalStart] = .some(nil)
            } else {
                state.events[index].recurrence?.count = nil
                state.events[index].recurrence?.until = Calendar.gregorian(in: zone).dateComponents(
                    [.year, .month, .day], from: originalStart.addingTimeInterval(-86_400))
            }
        }
    }

    // MARK: Helpers

    private func expand(_ event: CalendarEvent, until end: Date, exceptions: [Date: CalendarEvent?]) -> [CalendarEvent] {
        guard let rule = event.recurrence else { return [event] }
        let calendar = Calendar.gregorian(in: event.timeZone ?? zone)
        let component: Calendar.Component = switch rule.frequency {
        case .daily: .day
        case .weekly: .weekOfYear
        case .monthly: .month
        case .yearly: .year
        }
        let lastStart = rule.until.flatMap { calendar.date(from: $0) }.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) }
        var results: [CalendarEvent] = []
        for n in 0..<1000 {
            if let count = rule.count, n >= count { break }
            guard let start = calendar.date(byAdding: component, value: n * rule.interval, to: event.start) else { break }
            if start >= end { break }
            if let lastStart, start >= lastStart { break }
            if let exception = exceptions[start] {
                if let edited = exception { results.append(edited) }
                continue
            }
            var occurrence = event
            occurrence.start = start
            occurrence.end = start.addingTimeInterval(event.end.timeIntervalSince(event.start))
            occurrence.originalStart = start
            results.append(occurrence)
        }
        return results
    }

    static func apply(_ changes: CalendarEventChanges, to event: CalendarEvent) -> CalendarEvent {
        var event = event
        if let title = changes.title { event.title = title }
        if let start = changes.start { event.start = start }
        if let end = changes.end { event.end = end }
        if let allDay = changes.isAllDay { event.isAllDay = allDay }
        if let zone = changes.timeZone { event.timeZone = zone }
        if let location = changes.location { event.location = location }
        if let notes = changes.notes { event.notes = notes }
        if let url = changes.url { event.url = url }
        if let alerts = changes.alertMinutesBefore { event.alertMinutesBefore = alerts }
        if let calendarID = changes.calendarID { event.calendarID = calendarID }
        return event
    }
}
