import Foundation
import os
import Testing
@testable import MacBridgeMCP

// MARK: - In-Memory Fake Backends (Never touches real EventKit / iCloud!)

private final class FakeCalendarBackend: CalendarBackend {
    struct State: Sendable {
        var permission: PermissionState = .authorized
        var calendars: [CalendarInfo] = []
        var events: [CalendarEvent] = []
        var deletedCalls: [(eventID: String, occurrenceDate: Date?, span: CalendarMutationSpan)] = []
        var updatedCalls: [(eventID: String, occurrenceDate: Date?, span: CalendarMutationSpan)] = []
    }

    let state: OSAllocatedUnfairLock<State>

    init(_ initial: State = State()) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func calendars() async throws -> [CalendarInfo] { state.withLock(\.calendars) }
    func calendarExists(id: String) async -> Bool { state.withLock { $0.calendars.contains { $0.id == id } } }

    func events(from start: Date, to end: Date, calendarIDs: [String]) async throws -> [CalendarEvent] {
        let idSet = Set(calendarIDs)
        return state.withLock { state in
            state.events.filter { event in
                idSet.contains(event.calendarID) && event.endDate > start && event.startDate < end
            }
        }
    }

    func event(id: String) async throws -> CalendarEvent? {
        state.withLock { $0.events.first { $0.eventID == id } }
    }

    func occurrence(eventID: String, occurrenceDate: Date) async throws -> CalendarEvent? {
        state.withLock { state in
            state.events.first {
                $0.eventID == eventID && abs($0.occurrenceDate.timeIntervalSince(occurrenceDate)) < 1
            }
        }
    }

    func createEvent(_ draft: CalendarEventDraft) async throws -> CalendarEvent {
        try state.withLock { state in
            guard let cal = state.calendars.first(where: { $0.id == draft.calendarID }) else {
                throw ToolError.stale("Calendar \(draft.calendarID)")
            }
            let local = TimeZone.current
            let event = CalendarEvent(
                eventID: "evt-\(state.events.count + 1)",
                occurrenceDate: draft.startDate,
                title: draft.title,
                isAllDay: draft.isAllDay,
                startDate: draft.startDate,
                endDate: draft.endDate,
                allDayStartDate: draft.isAllDay ? DateCodec.dateOnly(draft.startDate, tz: local) : nil,
                allDayEndDate: draft.isAllDay ? DateCodec.dateOnly(draft.endDate, tz: local) : nil,
                timeZoneIdentifier: draft.timeZone?.identifier,
                calendarID: cal.id,
                calendarTitle: cal.title,
                calendarAccount: cal.account,
                calendarWritable: cal.allowsContentModifications,
                isRecurring: draft.recurrence != nil,
                isDetached: false,
                location: draft.location,
                notes: draft.notes,
                url: draft.url?.absoluteString,
                availability: "busy",
                status: "confirmed",
                recurrence: draft.recurrence,
                alertsMinutesBefore: draft.alertsMinutesBefore ?? [],
                organizerName: nil,
                attendees: [],
                lastModified: nil
            )
            state.events.append(event)
            return event
        }
    }

    func updateEvent(
        eventID: String,
        occurrenceDate: Date?,
        span: CalendarMutationSpan,
        patch: CalendarEventPatch
    ) async throws -> CalendarEvent {
        try state.withLock { state in
            state.updatedCalls.append((eventID, occurrenceDate, span))
            guard let index = state.events.firstIndex(where: { $0.eventID == eventID }) else {
                throw ToolError.stale("The event")
            }
            let old = state.events[index]
            let targetCal = patch.targetCalendarID.flatMap { id in state.calendars.first { $0.id == id } }
            let updated = CalendarEvent(
                eventID: old.eventID,
                occurrenceDate: old.occurrenceDate,
                title: patch.title ?? old.title,
                isAllDay: patch.isAllDay ?? old.isAllDay,
                startDate: patch.startDate ?? old.startDate,
                endDate: patch.endDate ?? old.endDate,
                allDayStartDate: old.allDayStartDate,
                allDayEndDate: old.allDayEndDate,
                timeZoneIdentifier: patch.updateTimeZone ? patch.timeZone?.identifier : old.timeZoneIdentifier,
                calendarID: targetCal?.id ?? old.calendarID,
                calendarTitle: targetCal?.title ?? old.calendarTitle,
                calendarAccount: targetCal?.account ?? old.calendarAccount,
                calendarWritable: targetCal?.allowsContentModifications ?? old.calendarWritable,
                isRecurring: old.isRecurring,
                isDetached: old.isDetached,
                location: patch.updateLocation ? patch.location : old.location,
                notes: patch.updateNotes ? patch.notes : old.notes,
                url: patch.updateURL ? patch.url?.absoluteString : old.url,
                availability: old.availability,
                status: old.status,
                recurrence: old.recurrence,
                alertsMinutesBefore: patch.updateAlerts ? (patch.alertsMinutesBefore ?? []) : old.alertsMinutesBefore,
                organizerName: old.organizerName,
                attendees: old.attendees,
                lastModified: old.lastModified
            )
            state.events[index] = updated
            return updated
        }
    }

    func deleteEvent(eventID: String, occurrenceDate: Date?, span: CalendarMutationSpan) async throws {
        state.withLock { state in
            state.deletedCalls.append((eventID, occurrenceDate, span))
            state.events.removeAll { $0.eventID == eventID }
        }
    }
}

private final class FakeRemindersBackend: RemindersBackend {
    struct State: Sendable {
        var permission: PermissionState = .authorized
        var lists: [ReminderListInfo] = []
        var items: [ReminderItem] = []
        var failTitles: Set<String> = []
    }

    let state: OSAllocatedUnfairLock<State>

    init(_ initial: State = State()) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func lists() async throws -> [ReminderListInfo] { state.withLock(\.lists) }
    func listExists(id: String) async -> Bool { state.withLock { $0.lists.contains { $0.id == id } } }

    func createList(name: String, sameAccountAsListID: String?) async throws -> ReminderListInfo {
        state.withLock { state in
            let account = sameAccountAsListID.flatMap { id in state.lists.first { $0.id == id }?.account } ?? "iCloud"
            let list = ReminderListInfo(
                id: "list-\(state.lists.count + 1)",
                title: name,
                account: account,
                allowsContentModifications: true
            )
            state.lists.append(list)
            return list
        }
    }

    func deleteList(id: String) async throws {
        state.withLock { state in
            state.lists.removeAll { $0.id == id }
            state.items.removeAll { $0.listID == id }
        }
    }

    func reminders(in listIDs: [String], status: ReminderStatusFilter) async throws -> [ReminderItem] {
        let idSet = Set(listIDs)
        return state.withLock { state in
            state.items.filter { item in
                guard idSet.contains(item.listID) else { return false }
                switch status {
                case .incomplete: return !item.isCompleted
                case .completed: return item.isCompleted
                case .all: return true
                }
            }
        }
    }

    func reminder(id: String) async throws -> ReminderItem? {
        state.withLock { $0.items.first { $0.id == id } }
    }

    func createReminder(in listID: String, mutation: ReminderMutation) async throws -> ReminderItem {
        try state.withLock { state in
            if let title = mutation.title, state.failTitles.contains(title) {
                throw ToolError(.internal, "Injected failure for \(title)")
            }
            guard let list = state.lists.first(where: { $0.id == listID }) else {
                throw ToolError.stale("Reminder list \(listID)")
            }
            let item = ReminderItem(
                id: "rem-\(state.items.count + 1)",
                title: mutation.title ?? "",
                isCompleted: false,
                listID: list.id,
                listTitle: list.title,
                listAccount: list.account,
                listWritable: list.allowsContentModifications,
                dueDateComponents: mutation.dueDateComponents,
                priority: mutation.priority ?? 0,
                isRecurring: false,
                notes: mutation.notes,
                url: mutation.url?.absoluteString,
                completionDate: nil,
                creationDate: nil,
                hasAlarm: mutation.alertAtDueTime
            )
            state.items.append(item)
            return item
        }
    }

    func updateReminder(id: String, mutation: ReminderMutation) async throws -> ReminderItem {
        try state.withLock { state in
            guard let index = state.items.firstIndex(where: { $0.id == id }) else {
                throw ToolError.stale("The reminder")
            }
            let old = state.items[index]
            let targetList = mutation.targetListID.flatMap { id in state.lists.first { $0.id == id } }
            let updated = ReminderItem(
                id: old.id,
                title: mutation.title ?? old.title,
                isCompleted: old.isCompleted,
                listID: targetList?.id ?? old.listID,
                listTitle: targetList?.title ?? old.listTitle,
                listAccount: targetList?.account ?? old.listAccount,
                listWritable: targetList?.allowsContentModifications ?? old.listWritable,
                dueDateComponents: mutation.updateDueDate ? mutation.dueDateComponents : old.dueDateComponents,
                priority: mutation.priority ?? old.priority,
                isRecurring: old.isRecurring,
                notes: mutation.updateNotes ? mutation.notes : old.notes,
                url: mutation.updateURL ? mutation.url?.absoluteString : old.url,
                completionDate: old.completionDate,
                creationDate: old.creationDate,
                hasAlarm: mutation.updateDueDate ? mutation.alertAtDueTime : old.hasAlarm
            )
            state.items[index] = updated
            return updated
        }
    }

    func setCompleted(id: String, completed: Bool) async throws -> ReminderItem {
        try state.withLock { state in
            guard let index = state.items.firstIndex(where: { $0.id == id }) else {
                throw ToolError.stale("The reminder")
            }
            let old = state.items[index]
            let updated = ReminderItem(
                id: old.id,
                title: old.title,
                isCompleted: completed,
                listID: old.listID,
                listTitle: old.listTitle,
                listAccount: old.listAccount,
                listWritable: old.listWritable,
                dueDateComponents: old.dueDateComponents,
                priority: old.priority,
                isRecurring: old.isRecurring,
                notes: old.notes,
                url: old.url,
                completionDate: completed ? Date() : nil,
                creationDate: old.creationDate,
                hasAlarm: old.hasAlarm
            )
            state.items[index] = updated
            return updated
        }
    }

    func deleteReminder(id: String) async throws {
        state.withLock { $0.items.removeAll { $0.id == id } }
    }
}

// MARK: - Calendar Tests

@Suite("Calendar Integration (Mocked)")
struct CalendarIntegrationTests {
    private func makeFixture() -> (CalendarProvider, FakeCalendarBackend, ToolContext) {
        let calWork = CalendarInfo(id: "cal-work", title: "Work", account: "iCloud", allowsContentModifications: true)
        let calSecret = CalendarInfo(id: "cal-secret", title: "Secret", account: "iCloud", allowsContentModifications: true)
        let calReadOnly = CalendarInfo(id: "cal-holidays", title: "Holidays", account: "Subscribed", allowsContentModifications: false)

        let utc = TimeZone.gmt
        let baseStart = try! DateCodec.instant("2026-11-10T10:00:00Z", field: "s", tz: utc)
        let baseEnd = try! DateCodec.instant("2026-11-10T11:00:00Z", field: "e", tz: utc)
        let declinedStart = try! DateCodec.instant("2026-11-10T13:00:00Z", field: "s", tz: utc)
        let declinedEnd = try! DateCodec.instant("2026-11-10T14:00:00Z", field: "e", tz: utc)

        let events = [
            CalendarEvent(
                eventID: "evt-busy",
                occurrenceDate: baseStart,
                title: "Confidential Board Meeting",
                isAllDay: false,
                startDate: baseStart,
                endDate: baseEnd,
                allDayStartDate: nil,
                allDayEndDate: nil,
                timeZoneIdentifier: "UTC",
                calendarID: "cal-work",
                calendarTitle: "Work",
                calendarAccount: "iCloud",
                calendarWritable: true,
                isRecurring: true,
                isDetached: false,
                location: "Room A",
                notes: "Agenda",
                url: nil,
                availability: "busy",
                status: "confirmed",
                recurrence: CalendarRecurrence(frequency: "weekly", interval: 1, count: 5, until: nil),
                alertsMinutesBefore: [15],
                organizerName: "Boss",
                attendees: [],
                lastModified: nil
            ),
            CalendarEvent(
                eventID: "evt-declined",
                occurrenceDate: declinedStart,
                title: "Optional Sync",
                isAllDay: false,
                startDate: declinedStart,
                endDate: declinedEnd,
                allDayStartDate: nil,
                allDayEndDate: nil,
                timeZoneIdentifier: "UTC",
                calendarID: "cal-work",
                calendarTitle: "Work",
                calendarAccount: "iCloud",
                calendarWritable: true,
                isRecurring: false,
                isDetached: false,
                location: nil,
                notes: nil,
                url: nil,
                availability: "busy",
                status: "confirmed",
                recurrence: nil,
                alertsMinutesBefore: [],
                organizerName: nil,
                attendees: [CalendarAttendee(name: "Me", email: "me@test", status: "declined", isCurrentUser: true)],
                lastModified: nil
            ),
            CalendarEvent(
                eventID: "evt-secret",
                occurrenceDate: baseStart,
                title: "Unshared Event",
                isAllDay: false,
                startDate: baseStart,
                endDate: baseEnd,
                allDayStartDate: nil,
                allDayEndDate: nil,
                timeZoneIdentifier: "UTC",
                calendarID: "cal-secret",
                calendarTitle: "Secret",
                calendarAccount: "iCloud",
                calendarWritable: true,
                isRecurring: false,
                isDetached: false,
                location: nil,
                notes: nil,
                url: nil,
                availability: "busy",
                status: "confirmed",
                recurrence: nil,
                alertsMinutesBefore: [],
                organizerName: nil,
                attendees: [],
                lastModified: nil
            ),
        ]

        let backend = FakeCalendarBackend(.init(calendars: [calWork, calSecret, calReadOnly], events: events))
        let provider = CalendarProvider(backend: backend)
        var grants = Grants()
        grants[.calendar].enabled = true
        grants[.calendar].writesEnabled = true
        grants[.calendar].selected = ["cal-work", "cal-holidays"]
        let ctx = TestHarness.makeContext(grants: grants)
        return (provider, backend, ctx)
    }

    @Test("calendar_list_calendars, search, get, and unshared isolation")
    func listSearchGetAndIsolation() async throws {
        let (provider, _, ctx) = makeFixture()

        let list = try await TestHarness.call(provider: provider, tool: "calendar_list_calendars", context: ctx)
        #expect(list.isError == false)
        let calendars = try #require(list.structured?["calendars"]?.arrayValue)
        #expect(calendars.count == 2)
        #expect(calendars.allSatisfy { $0["id"]?.stringValue != "cal-secret" })

        let search = try await TestHarness.call(
            provider: provider,
            tool: "calendar_search_events",
            args: ["start": "2026-11-10", "end": "2026-11-10", "time_zone": "UTC"],
            context: ctx
        )
        #expect(search.isError == false)
        let events = try #require(search.structured?["events"]?.arrayValue)
        #expect(events.count == 2)

        // Unshared calendar ID must be rejected as not_shared.
        let deniedSearch = try await TestHarness.call(
            provider: provider,
            tool: "calendar_search_events",
            args: ["start": "2026-11-10", "end": "2026-11-10", "calendar_ids": ["cal-secret"]],
            context: ctx
        )
        #expect(deniedSearch.errorCode == "not_shared")

        // Fetching an event from an unshared calendar directly must be denied.
        let deniedGet = try await TestHarness.call(
            provider: provider,
            tool: "calendar_get_event",
            args: ["event_id": "evt-secret"],
            context: ctx
        )
        #expect(deniedGet.errorCode == "not_shared")
    }

    @Test("calendar_find_free_time ignores declined events and never exposes event titles")
    func findFreeTime() async throws {
        let (provider, _, ctx) = makeFixture()
        let result = try await TestHarness.call(
            provider: provider,
            tool: "calendar_find_free_time",
            args: [
                "start": "2026-11-10T09:00:00Z",
                "end": "2026-11-10T17:00:00Z",
                "duration_minutes": 60,
                "time_zone": "UTC",
            ],
            context: ctx
        )
        #expect(result.isError == false)
        #expect(!result.text.contains("Confidential Board Meeting"))
        let slots = try #require(result.structured?["slots"]?.arrayValue)
        // Busy 10:00-11:00; declined 13:00-14:00 ignored -> two free slots: 09:00-10:00 (60m) and 11:00-17:00 (360m).
        #expect(slots.count == 2)
        #expect(slots[0]["duration_minutes"]?.intValue == 60)
        #expect(slots[1]["duration_minutes"]?.intValue == 360)
    }

    @Test("calendar_create_event validates required all-day fields, preserves multi-day end_date, and rejects bad alerts")
    func createValidationAndAllDay() async throws {
        let (provider, _, ctx) = makeFixture()

        // Regression test: omitting start on all_day: true used to crash on IUO EKEvent.startDate.
        let missingStart = try await TestHarness.call(
            provider: provider,
            tool: "calendar_create_event",
            args: ["title": "Vacation", "all_day": true],
            context: ctx
        )
        #expect(missingStart.isError == true)
        #expect(missingStart.errorCode == "invalid_argument")

        // Regression test: non-array alerts_minutes_before must throw invalid_argument, not wipe alerts.
        let badAlerts = try await TestHarness.call(
            provider: provider,
            tool: "calendar_create_event",
            args: [
                "title": "Demo",
                "start": "2026-11-12T10:00:00Z",
                "end": "2026-11-12T11:00:00Z",
                "alerts_minutes_before": "not-an-array",
            ],
            context: ctx
        )
        #expect(badAlerts.errorCode == "invalid_argument")

        // Multi-day all-day event preserves exact inclusive end_date and replays idempotently.
        let createArgs: [String: JSONValue] = [
            "title": "Conference",
            "start": "2026-11-20",
            "end": "2026-11-22",
            "all_day": true,
            "idempotency_key": "conf-1",
        ]
        let created = try await TestHarness.call(provider: provider, tool: "calendar_create_event", args: createArgs, context: ctx)
        #expect(created.isError == false)
        #expect(created.structured?["event"]?["start_date"]?.stringValue == "2026-11-20")
        #expect(created.structured?["event"]?["end_date"]?.stringValue == "2026-11-22")

        let replay = try await TestHarness.call(provider: provider, tool: "calendar_create_event", args: createArgs, context: ctx)
        #expect(replay.structured?["replayed"]?.boolValue == true)
    }

    @Test("calendar_update_event and delete enforce recurring scopes and rebase all_occurrences")
    func recurringScopeAndRebase() async throws {
        let (provider, backend, ctx) = makeFixture()

        // Missing scope on recurring event must fail with ambiguous.
        let noScope = try await TestHarness.call(
            provider: provider,
            tool: "calendar_update_event",
            args: ["event_id": "evt-busy", "title": "Renamed"],
            context: ctx
        )
        #expect(noScope.errorCode == "ambiguous")

        // Passing occurrence_id with scope = all_occurrences rebases to master (occurrenceDate == nil, span == .futureEvents).
        let search = try await TestHarness.call(
            provider: provider,
            tool: "calendar_search_events",
            args: ["start": "2026-11-10", "end": "2026-11-10", "time_zone": "UTC"],
            context: ctx
        )
        let occID = try #require(
            search.structured?["events"]?.arrayValue?
                .first { $0["event_id"]?.stringValue == "evt-busy" }?["occurrence_id"]?.stringValue
        )
        let updated = try await TestHarness.call(
            provider: provider,
            tool: "calendar_update_event",
            args: ["occurrence_id": .string(occID), "scope": "all_occurrences", "title": "Updated Series"],
            context: ctx
        )
        #expect(updated.isError == false)
        let lastUpdate = try #require(backend.state.withLock(\.updatedCalls).last)
        #expect(lastUpdate.span == .futureEvents)
        #expect(lastUpdate.occurrenceDate == nil)

        // Delete with scope works.
        let deleted = try await TestHarness.call(
            provider: provider,
            tool: "calendar_delete_event",
            args: ["event_id": "evt-busy", "scope": "all_occurrences"],
            context: ctx
        )
        #expect(deleted.isError == false)
        #expect(deleted.structured?["deleted"]?.boolValue == true)
    }
}

// MARK: - Reminders Tests

@Suite("Reminders Integration (Mocked)")
struct RemindersIntegrationTests {
    private func makeFixture() -> (RemindersProvider, FakeRemindersBackend, ToolContext) {
        let listMain = ReminderListInfo(id: "list-main", title: "Personal", account: "iCloud", allowsContentModifications: true)
        let listHidden = ReminderListInfo(id: "list-hidden", title: "Private", account: "iCloud", allowsContentModifications: true)

        let items = [
            ReminderItem(
                id: "rem-1",
                title: "Pay rent",
                isCompleted: false,
                listID: "list-main",
                listTitle: "Personal",
                listAccount: "iCloud",
                listWritable: true,
                dueDateComponents: DateComponents(year: 2026, month: 11, day: 1),
                priority: 1,
                isRecurring: false,
                notes: "Check portal",
                url: nil,
                completionDate: nil,
                creationDate: nil,
                hasAlarm: false
            ),
            ReminderItem(
                id: "rem-2",
                title: "Secret task",
                isCompleted: false,
                listID: "list-hidden",
                listTitle: "Private",
                listAccount: "iCloud",
                listWritable: true,
                dueDateComponents: nil,
                priority: 0,
                isRecurring: false,
                notes: nil,
                url: nil,
                completionDate: nil,
                creationDate: nil,
                hasAlarm: false
            ),
        ]

        let backend = FakeRemindersBackend(.init(lists: [listMain, listHidden], items: items))
        let provider = RemindersProvider(backend: backend)
        var grants = Grants()
        grants[.reminders].enabled = true
        grants[.reminders].writesEnabled = true
        grants[.reminders].options = [GrantOption.deletions]
        grants[.reminders].selected = ["list-main"]
        let now = try! DateCodec.instant("2026-11-15T12:00:00Z", field: "now", tz: .gmt)
        let ctx = TestHarness.makeContext(grants: grants, now: { now })
        return (provider, backend, ctx)
    }

    @Test("reminders_search handles leading whitespace in due_after, overdue detection, and list isolation")
    func searchAndValidation() async throws {
        let (provider, _, ctx) = makeFixture()

        let search = try await TestHarness.call(
            provider: provider,
            tool: "reminders_search",
            args: ["due_after": " 2026-11-01", "due": "overdue"],
            context: ctx
        )
        #expect(search.isError == false)
        let reminders = try #require(search.structured?["reminders"]?.arrayValue)
        #expect(reminders.count == 1)
        #expect(reminders[0]["id"]?.stringValue == "rem-1")
        #expect(reminders[0]["overdue"]?.boolValue == true)

        // Unshared reminder must be denied.
        let denied = try await TestHarness.call(provider: provider, tool: "reminders_get", args: ["id": "rem-2"], context: ctx)
        #expect(denied.errorCode == "not_shared")

        // Invalid URL in reminders_update must return invalid_argument rather than clearing URL.
        let badURL = try await TestHarness.call(
            provider: provider,
            tool: "reminders_update",
            args: ["id": "rem-1", "url": "not a url"],
            context: ctx
        )
        #expect(badURL.errorCode == "invalid_argument")
    }

    @Test("reminders_create resumes partial failures via idempotency_key, set_completed is idempotent, and delete_list verifies count")
    func batchCreateCompleteAndDeleteList() async throws {
        let (provider, backend, ctx) = makeFixture()
        backend.state.withLock { $0.failTitles = ["Flaky"] }

        let batchArgs: [String: JSONValue] = [
            "list_id": "list-main",
            "idempotency_key": "batch-1",
            "items": [
                ["title": "Milk"],
                ["title": "Flaky"],
            ],
        ]
        let first = try await TestHarness.call(provider: provider, tool: "reminders_create", args: batchArgs, context: ctx)
        #expect(first.structured?["created_count"]?.intValue == 1)
        #expect(first.structured?["failed_count"]?.intValue == 1)

        // Clear injected failure and retry with the same key; Milk must NOT be duplicated.
        backend.state.withLock { $0.failTitles.removeAll() }
        let retry = try await TestHarness.call(provider: provider, tool: "reminders_create", args: batchArgs, context: ctx)
        #expect(retry.isError == false, "Unexpected error: \(retry.text)")
        #expect(retry.structured != nil, "Nil structured! text=\(retry.text) content=\(retry.content)")
        #expect(retry.structured?["created_count"]?.intValue == 2, "structured=\(String(describing: retry.structured))")
        #expect(retry.structured?["failed_count"]?.intValue == 0)
        let milkCount = backend.state.withLock { $0.items.filter { $0.title == "Milk" }.count }
        #expect(milkCount == 1)

        // set_completed is idempotent.
        let complete1 = try await TestHarness.call(
            provider: provider,
            tool: "reminders_set_completed",
            args: ["id": "rem-1", "completed": true],
            context: ctx
        )
        #expect(complete1.structured?["changed"]?.boolValue == true)
        let complete2 = try await TestHarness.call(
            provider: provider,
            tool: "reminders_set_completed",
            args: ["id": "rem-1", "completed": true],
            context: ctx
        )
        #expect(complete2.structured?["changed"]?.boolValue == false)

        // Creating a list auto-shares it in ctx.grantStore.
        let newList = try await TestHarness.call(
            provider: provider,
            tool: "reminders_create_list",
            args: ["name": "Groceries"],
            context: ctx
        )
        let newListID = try #require(newList.structured?["list"]?["id"]?.stringValue)
        #expect(ctx.grantStore.grant(.reminders).selected.contains(newListID))

        // Delete list refuses wrong count and succeeds on exact count, unsharing it.
        let wrongCount = try await TestHarness.call(
            provider: provider,
            tool: "reminders_delete_list",
            args: ["list_id": "list-main", "expected_reminder_count": 99],
            context: ctx
        )
        #expect(wrongCount.errorCode == "conflict")

        let okDelete = try await TestHarness.call(
            provider: provider,
            tool: "reminders_delete_list",
            args: ["list_id": "list-main", "expected_reminder_count": 3],
            context: ctx
        )
        #expect(okDelete.structured?["deleted"]?.boolValue == true)
        #expect(!ctx.grantStore.grant(.reminders).selected.contains("list-main"))
    }
}
