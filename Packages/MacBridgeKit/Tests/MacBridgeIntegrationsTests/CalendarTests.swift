import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Testing

@Suite("Calendar")
struct CalendarTests {
    let backend: FakeCalendarBackend
    let harness: ToolHarness

    static let calendars = [
        CalendarInfo(id: "home", title: "Home", account: "iCloud", isWritable: true, color: "#FF0000"),
        CalendarInfo(id: "work", title: "Work", account: "Exchange", isWritable: true),
        CalendarInfo(id: "holidays", title: "US Holidays", account: "Subscribed", isWritable: false),
        CalendarInfo(id: "private", title: "Private", account: "iCloud", isWritable: true),
    ]

    static let me = CalendarAttendee(name: "Me", email: "me@example.com", status: .declined, isCurrentUser: true)

    static let events = [
        CalendarEvent(id: "standup", calendarID: "work", title: "Standup", start: Date("2026-12-01T17:00:00Z"), end: Date("2026-12-01T17:15:00Z"),
                      timeZone: ToolHarness.losAngeles, recurrence: CalendarRecurrence(frequency: .daily, count: 10)),
        CalendarEvent(id: "lunch", calendarID: "home", title: "Lunch", start: Date("2026-12-02T20:00:00Z"), end: Date("2026-12-02T21:00:00Z"),
                      timeZone: ToolHarness.losAngeles, location: "Café Rose", notes: String(repeating: "n", count: 5000), alertMinutesBefore: [10]),
        CalendarEvent(id: "secret", calendarID: "private", title: "Secret", start: Date("2026-12-02T22:00:00Z"), end: Date("2026-12-02T23:00:00Z")),
        CalendarEvent(id: "holiday", calendarID: "holidays", title: "Holiday", start: Date("2026-12-03T08:00:00Z"), end: Date("2026-12-04T08:00:00Z"), isAllDay: true),
        CalendarEvent(id: "declined", calendarID: "work", title: "Optional sync", start: Date("2026-12-02T23:00:00Z"), end: Date("2026-12-03T00:00:00Z"), attendees: [me]),
        CalendarEvent(id: "focus", calendarID: "home", title: "Focus", start: Date("2026-12-03T00:00:00Z"), end: Date("2026-12-03T00:30:00Z"), availability: .free),
    ]

    static func grants(writes: Bool = true) -> Grants {
        var grants = Grants()
        grants[.calendar] = IntegrationGrant(enabled: true, writesEnabled: writes, selected: ["home", "work", "holidays"])
        return grants
    }

    init() {
        backend = FakeCalendarBackend(calendars: Self.calendars, events: Self.events)
        harness = ToolHarness(tools: CalendarService(backend: backend).tools, grants: Self.grants())
    }

    func occurrenceID(_ event: String, on day: String) async throws -> String {
        let result = await harness.ok("calendar_search_events", ["start": .string(day), "end": .string(day)])
        let match = result["events"]?.arrayValue?.first { $0["event_id"] == .string(event) }
        return try #require(match?["occurrence_id"]?.stringValue)
    }

    // MARK: Reading

    @Test func listsOnlySharedCalendars() async {
        let result = await harness.ok("calendar_list_calendars")
        let calendars = result["calendars"]?.arrayValue ?? []
        // Sorted by account, then title.
        #expect(calendars.compactMap { $0["id"]?.stringValue } == ["work", "home", "holidays"])
        #expect(calendars.compactMap { $0["writable"]?.boolValue } == [true, true, false])
    }

    @Test func calendarsAreReadOnlyWithoutChanges() async {
        let harness = ToolHarness(tools: CalendarService(backend: backend).tools, grants: Self.grants(writes: false))
        let result = await harness.ok("calendar_list_calendars")
        #expect(result["calendars"]?.arrayValue?.allSatisfy { $0["writable"] == false } == true)
    }

    @Test func searchReturnsOccurrencesInSharedCalendarsOnly() async {
        let result = await harness.ok("calendar_search_events", ["start": "2026-12-02", "end": "2026-12-02"])
        let titles = result["events"]?.arrayValue?.compactMap { $0["title"]?.stringValue }
        #expect(titles == ["Standup", "Lunch", "Optional sync", "Focus"])
        #expect(result["total"] == 4)
        let lunch = result["events"]?[1]
        #expect(lunch?["start"] == "2026-12-02T12:00:00-08:00")
        #expect(lunch?["location"] == "Café Rose")
        #expect(lunch?["notes"] == nil, "Search results are compact")
        #expect(result["events"]?[2]?["my_status"] == "declined")
        #expect(result["events"]?[3]?["availability"] == "free")
    }

    @Test func searchFormatsInTheRequestedTimeZone() async {
        let result = await harness.ok("calendar_search_events", ["start": "2026-12-02T12:00", "end": "2026-12-02T13:00", "time_zone": "Europe/London"])
        // 12:00 in London is 04:00 in Los Angeles: nothing then.
        #expect(result["total"] == 0)
        let lunch = await harness.ok("calendar_search_events", ["start": "2026-12-02T20:00", "end": "2026-12-02T21:00", "time_zone": "Europe/London"])
        #expect(lunch["events"]?[0]?["start"] == "2026-12-02T20:00:00Z")
    }

    @Test func searchMatchesQueryIgnoringCaseAndAccents() async {
        let result = await harness.ok("calendar_search_events", ["start": "2026-12-01", "end": "2026-12-10", "query": "cafe"])
        #expect(result["events"]?.arrayValue?.compactMap { $0["event_id"]?.stringValue } == ["lunch"])
    }

    @Test func allDayEventsUseInclusiveDates() async {
        let result = await harness.ok("calendar_search_events", ["start": "2026-12-03", "end": "2026-12-03", "calendar_ids": ["holidays"]])
        #expect(result["events"]?[0]?["start"] == "2026-12-03")
        #expect(result["events"]?[0]?["end"] == "2026-12-03")
        #expect(result["events"]?[0]?["all_day"] == true)
    }

    @Test func unsharedCalendarsAreRejected() async {
        let error = await harness.failure("calendar_search_events", ["start": "2026-12-02", "end": "2026-12-03", "calendar_ids": ["private"]])
        #expect(error["code"] == "not_shared")
    }

    @Test func rangesAreBounded() async {
        #expect(await harness.errorCode("calendar_search_events", ["start": "2026-01-01", "end": "2027-02-01"]) == "invalid_argument")
        #expect(await harness.errorCode("calendar_search_events", ["start": "2026-12-05", "end": "2026-12-01"]) == "invalid_argument")
        #expect(await harness.errorCode("calendar_search_events", ["start": "next tuesday", "end": "2026-12-01"]) == "invalid_argument")
        // A full leap-free year is fine.
        await harness.ok("calendar_search_events", ["start": "2026-01-01", "end": "2026-12-31"])
    }

    @Test func pagingIsBoundToTheQuery() async throws {
        let first = await harness.ok("calendar_search_events", ["start": "2026-12-01", "end": "2026-12-10", "limit": 3])
        #expect(first["events"]?.arrayValue?.count == 3)
        let cursor = try #require(first["next_cursor"]?.stringValue)
        let second = await harness.ok("calendar_search_events", ["start": "2026-12-01", "end": "2026-12-10", "limit": 3, "cursor": .string(cursor)])
        #expect(second["events"]?[0]?["title"] != first["events"]?[0]?["title"])
        #expect(await harness.errorCode("calendar_search_events", ["start": "2026-12-01", "end": "2026-12-09", "cursor": .string(cursor)]) == "invalid_argument")
    }

    @Test func getsOneOccurrenceWithDetails() async throws {
        let id = try await occurrenceID("standup", on: "2026-12-03")
        let event = await harness.ok("calendar_get_event", ["occurrence_id": .string(id)])
        #expect(event["start"] == "2026-12-03T09:00:00-08:00")
        #expect(event["recurrence"] == ["frequency": "daily", "interval": 1, "count": 10])
        #expect(event["calendar_title"] == "Work")
    }

    @Test func longNotesAreTruncated() async {
        let event = await harness.ok("calendar_get_event", ["event_id": "lunch"])
        #expect(event["notes"]?.stringValue?.count == CalendarService.notesLimit)
        #expect(event["notes_truncated"] == true)
        #expect(event["alerts_minutes_before"] == [10])
    }

    @Test func eventsInUnsharedCalendarsAreNotFound() async {
        #expect(await harness.errorCode("calendar_get_event", ["event_id": "secret"]) == "not_found")
        #expect(await harness.errorCode("calendar_get_event", ["event_id": "nope"]) == "not_found")
        #expect(await harness.errorCode("calendar_get_event", [:]) == "invalid_argument")
        #expect(await harness.errorCode("calendar_get_event", ["occurrence_id": "garbage"]) == "invalid_argument")
    }

    @Test func forgedOccurrenceIDsCannotReachUnsharedEvents() async {
        let forged = OpaqueReference.encode("occ", ["e": "secret", "o": .double(Date("2026-12-02T22:00:00Z").timeIntervalSince1970)])
        #expect(await harness.errorCode("calendar_get_event", ["occurrence_id": .string(forged)]) == "not_found")
    }

    // MARK: Free time

    @Test func freeTimeSkipsDeclinedFreeAndUnsharedEvents() async {
        let result = await harness.ok("calendar_find_free_time", [
            "start": "2026-12-02", "end": "2026-12-02", "duration_minutes": 30, "working_hours_end": "18:00",
        ])
        let slots = result["slots"]?.arrayValue ?? []
        #expect(slots.map { "\($0["start"]?.stringValue ?? "")…\($0["end"]?.stringValue ?? "")" } == [
            "2026-12-02T09:15:00-08:00…2026-12-02T12:00:00-08:00",
            "2026-12-02T13:00:00-08:00…2026-12-02T18:00:00-08:00",
        ])
        #expect(result["truncated"] == false)
        #expect(!result.jsonString.contains("Lunch"), "Free time never reveals titles")
    }

    @Test func allDayEventsBlockOnlyWhenAsked() async {
        let base: [String: JSONValue] = ["start": "2026-12-03", "end": "2026-12-03", "duration_minutes": 60]
        let open = await harness.ok("calendar_find_free_time", .object(base))
        #expect(open["slots"]?.arrayValue?.isEmpty == false)
        var blocking = base
        blocking["all_day_events_block"] = true
        let blocked = await harness.ok("calendar_find_free_time", .object(blocking))
        #expect(blocked["slots"] == [])
    }

    @Test func freeTimeRespectsWorkingDaysAndLimit() async {
        // Dec 5–6 2026 is a weekend.
        let weekend = await harness.ok("calendar_find_free_time", ["start": "2026-12-05", "end": "2026-12-06", "duration_minutes": 30])
        #expect(weekend["slots"] == [])
        let limited = await harness.ok("calendar_find_free_time", [
            "start": "2026-12-01", "end": "2026-12-11", "duration_minutes": 30, "limit": 2,
        ])
        #expect(limited["slots"]?.arrayValue?.count == 2)
        #expect(limited["truncated"] == true)
        #expect(await harness.errorCode("calendar_find_free_time", [
            "start": "2026-12-01", "end": "2026-12-02", "duration_minutes": 30, "working_hours_start": "17:00", "working_hours_end": "09:00",
        ]) == "invalid_argument")
    }

    @Test func freeTimeWindowsFollowDaylightSavingTime() throws {
        let zone = ToolHarness.losAngeles
        // US clocks spring forward on 2027-03-14: that day has 23 hours.
        let finder = FreeTimeFinder(
            range: Date("2027-03-14T08:00:00Z")..<Date("2027-03-15T07:00:00Z"),
            calendar: .gregorian(in: zone),
            workingHours: (TimeOfDay(minutes: 0), TimeOfDay(minutes: 24 * 60)),
            workingDays: Set(Weekday.allCases),
            minimumDuration: 3600,
            limit: 10
        )
        let windows = finder.windows()
        #expect(windows.count == 1)
        #expect(try #require(windows.first).upperBound.timeIntervalSince(windows[0].lowerBound) == 23 * 3600)
        // 02:30 doesn't exist that day; it moves forward to 03:30.
        let gap = try #require(finder.time(TimeOfDay(minutes: 150), on: Date("2027-03-14T08:00:00Z")))
        #expect(DateOutput.instant(gap, in: zone) == "2027-03-14T03:30:00-07:00")
    }

    @Test func overlappingBusyTimeMerges() {
        let finder = FreeTimeFinder(
            range: Date("2026-12-02T17:00:00Z")..<Date("2026-12-02T19:00:00Z"),
            calendar: .gregorian(in: ToolHarness.losAngeles),
            workingHours: (TimeOfDay(minutes: 9 * 60), TimeOfDay(minutes: 11 * 60)),
            workingDays: Set(Weekday.allCases),
            minimumDuration: 15 * 60,
            limit: 10
        )
        let busy = [
            Date("2026-12-02T17:10:00Z")..<Date("2026-12-02T17:40:00Z"),
            Date("2026-12-02T17:30:00Z")..<Date("2026-12-02T18:00:00Z"),
            Date("2026-12-02T18:50:00Z")..<Date("2026-12-02T20:00:00Z"),
        ]
        let (slots, _) = finder.slots(busy: busy)
        // 09:00–09:10 is too short; 10:00–10:50 is the only slot.
        #expect(slots == [Date("2026-12-02T18:00:00Z")..<Date("2026-12-02T18:50:00Z")])
    }

    // MARK: Creating

    @Test func createNeedsACalendarWhenSeveralAreWritable() async {
        let error = await harness.failure("calendar_create_event", ["title": "Dentist", "start": "2026-12-04T09:00", "end": "2026-12-04T10:00"])
        #expect(error["code"] == "ambiguous")
        #expect(error["details"]?["calendars"]?.arrayValue?.count == 2)
    }

    @Test func createsATimedEvent() async throws {
        let event = await harness.ok("calendar_create_event", [
            "title": "Dentist", "start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "calendar_id": "home",
            "alerts_minutes_before": [30, 10, 30], "url": "https://example.com/visit", "time_zone": "America/New_York",
        ])
        #expect(event["start"] == "2026-12-04T09:00:00-05:00")
        let draft = try #require(backend.creates.first)
        #expect(draft.start == Date("2026-12-04T14:00:00Z"))
        #expect(draft.alertMinutesBefore == [10, 30])
        #expect(draft.timeZone.identifier == "America/New_York")
        #expect(draft.url?.host == "example.com")
    }

    @Test func createsAnAllDayEventWithAnInclusiveEnd() async throws {
        let event = await harness.ok("calendar_create_event", [
            "title": "Trip", "start": "2026-12-24", "end": "2026-12-25", "all_day": true, "calendar_id": "home",
        ])
        let draft = try #require(backend.creates.first)
        #expect(draft.start == Date("2026-12-24T08:00:00Z"))
        #expect(draft.end == Date("2026-12-26T08:00:00Z"))
        #expect(event["start"] == "2026-12-24")
        #expect(event["end"] == "2026-12-25")
    }

    @Test func createsARecurringEvent() async throws {
        await harness.ok("calendar_create_event", [
            "title": "Gym", "start": "2026-12-07T07:00", "end": "2026-12-07T08:00", "calendar_id": "home",
            "recurrence": ["frequency": "weekly", "interval": 2, "until": "2027-03-01"],
        ])
        let rule = try #require(backend.creates.first?.recurrence)
        #expect(rule.frequency == .weekly)
        #expect(rule.interval == 2)
        #expect(rule.until?.month == 3)
        #expect(await harness.errorCode("calendar_create_event", [
            "title": "Gym", "start": "2026-12-07T07:00", "end": "2026-12-07T08:00", "calendar_id": "home",
            "recurrence": ["frequency": "weekly", "count": 3, "until": "2027-03-01"],
        ]) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", [
            "title": "Gym", "start": "2026-12-07T07:00", "end": "2026-12-07T08:00", "calendar_id": "home",
            "recurrence": ["frequency": "hourly"],
        ]) == "invalid_argument")
    }

    @Test func createRejectsBadInput() async {
        let base: [String: JSONValue] = ["title": "X", "calendar_id": "home"]
        func with(_ extra: [String: JSONValue]) -> JSONValue { .object(base.merging(extra) { $1 }) }
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04T09:00"])) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04", "end": "2026-12-04T10:00"])) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04T10:00", "end": "2026-12-04T09:00"])) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "url": "not a url"])) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "alerts_minutes_before": [50000]])) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "title": "   "])) == "invalid_argument")
        #expect(await harness.errorCode("calendar_create_event", with(["start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "colour": "red"])) == "invalid_argument")
        #expect(backend.creates.isEmpty)
    }

    @Test func createOnlyWritesToSharedWritableCalendars() async {
        let args: [String: JSONValue] = ["title": "X", "start": "2026-12-04T09:00", "end": "2026-12-04T10:00"]
        #expect(await harness.errorCode("calendar_create_event", .object(args.merging(["calendar_id": "holidays"]) { $1 })) == "read_only")
        #expect(await harness.errorCode("calendar_create_event", .object(args.merging(["calendar_id": "private"]) { $1 })) == "not_shared")
        let readOnly = ToolHarness(tools: CalendarService(backend: backend).tools, grants: Self.grants(writes: false))
        #expect(await readOnly.errorCode("calendar_create_event", .object(args.merging(["calendar_id": "home"]) { $1 })) == "read_only")
        #expect(backend.creates.isEmpty)
    }

    @Test func createIsIdempotent() async {
        let args: JSONValue = ["title": "Once", "start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "calendar_id": "home", "idempotency_key": "k1"]
        let first = await harness.ok("calendar_create_event", args)
        let second = await harness.ok("calendar_create_event", args)
        #expect(second["replayed"] == true)
        #expect(second["event_id"] == first["event_id"])
        #expect(backend.creates.count == 1)
        // The same key with different arguments is a conflict, not a silent replay.
        #expect(await harness.errorCode("calendar_create_event", ["title": "Twice", "start": "2026-12-04T09:00", "end": "2026-12-04T10:00", "calendar_id": "home", "idempotency_key": "k1"]) == "conflict")
    }

    // MARK: Updating and deleting

    @Test func recurringChangesNeedAScope() async throws {
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "standup", "title": "Sync"]) == "invalid_argument")
        // One occurrence needs an occurrence_id, not the series ID.
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "standup", "scope": "this_occurrence", "title": "Sync"]) == "invalid_argument")
        #expect(backend.updates.isEmpty)
    }

    @Test func updatesOneOccurrence() async throws {
        let id = try await occurrenceID("standup", on: "2026-12-03")
        let updated = await harness.ok("calendar_update_event", ["occurrence_id": .string(id), "scope": "this_occurrence", "title": "Retro"])
        #expect(updated["title"] == "Retro")
        let (target, changes, span) = try #require(backend.updates.first)
        #expect(target == CalendarEventTarget(eventID: "standup", originalStart: Date("2026-12-03T17:00:00Z")))
        #expect(changes.title == "Retro")
        #expect(span == .thisOccurrence)

        let week = await harness.ok("calendar_search_events", ["start": "2026-12-02", "end": "2026-12-04", "calendar_ids": ["work"], "query": "standup"])
        #expect(week["total"] == 2, "Only the edited occurrence changed")
    }

    @Test func movedOccurrencesKeepTheirIdentity() async throws {
        let id = try await occurrenceID("standup", on: "2026-12-03")
        await harness.ok("calendar_update_event", ["occurrence_id": .string(id), "scope": "this_occurrence", "start": "2026-12-03T11:00"])
        // The same occurrence_id still finds it after the move.
        let event = await harness.ok("calendar_get_event", ["occurrence_id": .string(id)])
        #expect(event["start"] == "2026-12-03T11:00:00-08:00")
        #expect(event["end"] == "2026-12-03T11:15:00-08:00", "Moving keeps the length")
    }

    @Test func wholeSeriesChangesTargetTheSeries() async throws {
        let id = try await occurrenceID("standup", on: "2026-12-05")
        await harness.ok("calendar_update_event", ["occurrence_id": .string(id), "scope": "all_occurrences", "location": "Room 4"])
        let (target, changes, span) = try #require(backend.updates.first)
        #expect(target == CalendarEventTarget(eventID: "standup"))
        #expect(changes.location == .some("Room 4"))
        #expect(span == .allOccurrences)
    }

    @Test func clearsFieldsWithNull() async throws {
        await harness.ok("calendar_update_event", ["event_id": "lunch", "location": .null, "alerts_minutes_before": .null, "notes": ""])
        let (_, changes, _) = try #require(backend.updates.first)
        #expect(changes.location == .some(nil))
        #expect(changes.notes == .some(nil))
        #expect(changes.alertMinutesBefore == [])
        #expect(changes.title == nil)
        #expect(changes.start == nil)
    }

    @Test func updateRules() async throws {
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "lunch"]) == "invalid_argument")
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "lunch", "calendar_id": "holidays"]) == "read_only")
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "lunch", "calendar_id": "private"]) == "not_shared")
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "holiday", "title": "Mine"]) == "read_only")
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "lunch", "end": "2026-12-02T11:00"]) == "invalid_argument")
        let id = try await occurrenceID("standup", on: "2026-12-03")
        #expect(await harness.errorCode("calendar_update_event", ["occurrence_id": .string(id), "scope": "this_occurrence", "calendar_id": "home"]) == "unsupported")
        #expect(backend.updates.isEmpty)
    }

    @Test func convertsBetweenTimedAndAllDay() async throws {
        await harness.ok("calendar_update_event", ["event_id": "lunch", "all_day": true])
        let (_, toAllDay, _) = try #require(backend.updates.last)
        #expect(toAllDay.isAllDay == true)
        #expect(toAllDay.start == Date("2026-12-02T08:00:00Z"))
        #expect(toAllDay.end == Date("2026-12-03T08:00:00Z"))
        // Back to timed needs explicit times.
        #expect(await harness.errorCode("calendar_update_event", ["event_id": "lunch", "all_day": false]) == "invalid_argument")
        await harness.ok("calendar_update_event", ["event_id": "lunch", "all_day": false, "start": "2026-12-02T12:00", "end": "2026-12-02T12:45"])
        #expect(backend.updates.last?.1.isAllDay == false)
    }

    @Test func deletesThisAndFuture() async throws {
        let id = try await occurrenceID("standup", on: "2026-12-05")
        let result = await harness.ok("calendar_delete_event", ["occurrence_id": .string(id), "scope": "this_and_future"])
        #expect(result["deleted"] == true)
        let remaining = await harness.ok("calendar_search_events", ["start": "2026-12-01", "end": "2026-12-15", "query": "standup"])
        #expect(remaining["total"] == 4, "Dec 1–4 remain")
    }

    @Test func deleteRules() async {
        #expect(await harness.errorCode("calendar_delete_event", ["event_id": "standup"]) == "invalid_argument")
        #expect(await harness.errorCode("calendar_delete_event", ["event_id": "holiday"]) == "read_only")
        #expect(await harness.errorCode("calendar_delete_event", ["event_id": "secret"]) == "not_found")
        #expect(backend.deletes.isEmpty)
        await harness.ok("calendar_delete_event", ["event_id": "lunch"])
        #expect(backend.allEvents.contains { $0.id == "lunch" } == false)
    }

    // MARK: Failures

    @Test func permissionProblemsExplainTheFix() async {
        backend.setPermission(.denied)
        #expect(await harness.errorCode("calendar_list_calendars") == "permission_denied")
        backend.setPermission(.notDetermined)
        #expect(await harness.errorCode("calendar_list_calendars") == "permission_not_determined")
        backend.setPermission(.writeOnly)
        let error = await harness.failure("calendar_list_calendars")
        #expect(error["remedy"]?.stringValue?.contains("Full Access") == true)
    }

    @Test func backendErrorsBecomeInternalErrors() async {
        backend.failNextCall(with: CocoaError(.fileReadUnknown))
        #expect(await harness.errorCode("calendar_list_calendars") == "internal_error")
    }

    @Test func toolsAreHiddenWhenCalendarIsOff() async {
        var grants = Grants()
        grants[.calendar] = IntegrationGrant(enabled: false, selected: ["home"])
        let harness = ToolHarness(tools: CalendarService(backend: backend).tools, grants: grants)
        #expect(harness.runner.listTools().isEmpty)
        #expect(await harness.errorCode("calendar_list_calendars") == "integration_disabled")
    }
}
