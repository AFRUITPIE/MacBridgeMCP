import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Testing

@Suite("Reminders")
struct RemindersTests {
    let backend: FakeRemindersBackend
    let harness: ToolHarness

    static let lists = [
        ReminderList(id: "groceries", title: "Groceries", account: "iCloud"),
        ReminderList(id: "work", title: "Work", account: "Exchange"),
        ReminderList(id: "team", title: "Team", account: "iCloud", isWritable: false),
        ReminderList(id: "secret", title: "Secret", account: "iCloud"),
    ]

    static let la = ToolHarness.losAngeles

    static let reminders = [
        Reminder(id: "milk", listID: "groceries", title: "Milk", due: ReminderDue(year: 2026, month: 12, day: 1)),
        Reminder(id: "eggs", listID: "groceries", title: "Eggs", priority: .high, due: ReminderDue(year: 2026, month: 12, day: 2)),
        Reminder(id: "report", listID: "work", title: "Report", due: ReminderDue(year: 2026, month: 12, day: 2, time: TimeOfDay(minutes: 9 * 60), timeZone: la), alertAtDueTime: true),
        Reminder(id: "plan", listID: "work", title: "Plan", notes: "Q1 roadmap", creationDate: Date("2026-11-01T12:00:00Z")),
        Reminder(id: "bread", listID: "groceries", title: "Bread", isCompleted: true, completionDate: Date("2026-11-30T12:00:00Z")),
        Reminder(id: "hidden", listID: "secret", title: "Hidden"),
        Reminder(id: "team-task", listID: "team", title: "Team task", due: ReminderDue(year: 2026, month: 12, day: 10)),
    ]

    static func grants(writes: Bool = true, deletions: Bool = false) -> Grants {
        var grants = Grants()
        grants[.reminders] = IntegrationGrant(enabled: true, writesEnabled: writes, deletionsEnabled: deletions, selected: ["groceries", "work", "team"])
        return grants
    }

    init() {
        backend = FakeRemindersBackend(lists: Self.lists, reminders: Self.reminders)
        harness = ToolHarness(tools: RemindersService(backend: backend).tools, grants: Self.grants())
    }

    func harness(deletions: Bool) -> ToolHarness {
        ToolHarness(tools: RemindersService(backend: backend).tools, grants: Self.grants(deletions: deletions))
    }

    func ids(_ result: JSONValue) -> [String] {
        result["reminders"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
    }

    // MARK: Reading

    @Test func listsSharedListsOnly() async {
        let result = await harness.ok("reminders_list_lists")
        #expect(result["lists"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["work", "groceries", "team"])
        #expect(result["lists"]?[2]?["writable"] == false)
    }

    @Test func searchDefaultsToIncompleteSortedByDue() async {
        let result = await harness.ok("reminders_search")
        // Date-only reminders sort at the start of their day.
        #expect(ids(result) == ["milk", "eggs", "report", "team-task", "plan"])
        #expect(result["reminders"]?[0]?["due"] == "2026-12-01")
        #expect(result["reminders"]?[0]?["overdue"] == true)
        #expect(result["reminders"]?[1]?["overdue"] == nil, "Due today without a time isn't late yet")
        #expect(result["reminders"]?[1]?["priority"] == "high")
        #expect(result["reminders"]?[2]?["due"] == "2026-12-02T09:00:00-08:00")
        #expect(result["reminders"]?[2]?["overdue"] == true, "9:00 has passed at 10:00")
    }

    @Test func searchFilters() async {
        #expect(ids(await harness.ok("reminders_search", ["due": "overdue"])) == ["milk", "report"])
        #expect(ids(await harness.ok("reminders_search", ["due": "undated"])) == ["plan"])
        #expect(ids(await harness.ok("reminders_search", ["status": "completed"])) == ["bread"])
        #expect(ids(await harness.ok("reminders_search", ["status": "all", "list_ids": ["groceries"]])) == ["milk", "eggs", "bread"])
        #expect(ids(await harness.ok("reminders_search", ["query": "roadmap"])) == ["plan"])
        #expect(ids(await harness.ok("reminders_search", ["due_after": "2026-12-02", "due_before": "2026-12-02"])) == ["eggs", "report"])
        #expect(await harness.errorCode("reminders_search", ["list_ids": ["secret"]]) == "not_shared")
        #expect(await harness.errorCode("reminders_search", ["status": "done"]) == "invalid_argument")
        #expect(await harness.errorCode("reminders_search", ["due_after": "2026-12-05", "due_before": "2026-12-01"]) == "invalid_argument")
    }

    @Test func getReturnsDetailsForSharedRemindersOnly() async {
        let plan = await harness.ok("reminders_get", ["id": "plan"])
        #expect(plan["notes"] == "Q1 roadmap")
        #expect(plan["list_title"] == "Work")
        let report = await harness.ok("reminders_get", ["id": "report", "time_zone": "America/New_York"])
        #expect(report["due"] == "2026-12-02T12:00:00-05:00")
        #expect(report["alert_at_due_time"] == true)
        #expect(await harness.errorCode("reminders_get", ["id": "hidden"]) == "not_found")
    }

    // MARK: Creating

    @Test func createsSeveralReminders() async throws {
        let result = await harness.ok("reminders_create", [
            "list_id": "groceries",
            "items": [
                ["title": "Apples"],
                ["title": "Call vet", "due_date": "2026-12-04", "due_time": "09:30", "priority": "medium"],
                ["title": "Pay rent", "due_date": "2026-12-05", "alert_at_due_time": true],
            ],
        ])
        #expect(result["succeeded_count"] == 3)
        #expect(result["failed_count"] == 0)
        let created = backend.reminders.suffix(3)
        let vet = try #require(created.first { $0.title == "Call vet" })
        #expect(vet.due == ReminderDue(year: 2026, month: 12, day: 4, time: TimeOfDay(minutes: 570), timeZone: Self.la))
        #expect(vet.alertAtDueTime, "Alerts default on for timed reminders")
        let rent = try #require(created.first { $0.title == "Pay rent" })
        #expect(rent.due?.time == nil)
        #expect(rent.due?.timeZone == nil, "Date-only due dates float")
        #expect(!rent.alertAtDueTime, "No alert without a time")
    }

    @Test func createValidatesEachItem() async {
        #expect(await harness.errorCode("reminders_create", ["list_id": "groceries", "items": []]) == "invalid_argument")
        let result = await harness.ok("reminders_create", ["list_id": "groceries", "items": [
            ["title": "Good"],
            ["title": "No date", "due_time": "09:00"],
            ["title": "Bad date", "due_date": "2026-12-04T09:00"],
        ]])
        #expect(result["succeeded_count"] == 1)
        #expect(result["failed_count"] == 2)
        #expect(result["results"]?[1]?["error"]?["code"] == "invalid_argument")
        #expect(await harness.errorCode("reminders_create", ["list_id": "groceries", "items": [["title": "X", "due_time": "9am"]]]) == "invalid_argument")
    }

    @Test func createOnlyWritesToSharedWritableLists() async {
        #expect(await harness.errorCode("reminders_create", ["list_id": "team", "items": [["title": "X"]]]) == "read_only")
        #expect(await harness.errorCode("reminders_create", ["list_id": "secret", "items": [["title": "X"]]]) == "not_shared")
        #expect(backend.createCalls == 0)
    }

    @Test func partialBatchesResumeWithTheSameKey() async {
        backend.failCreating(["Two"])
        let args: JSONValue = ["list_id": "groceries", "items": [["title": "One"], ["title": "Two"], ["title": "Three"]], "idempotency_key": "batch-1"]
        let first = await harness.ok("reminders_create", args)
        #expect(first["failed_count"] == 1)
        #expect(backend.createCalls == 3)

        backend.failCreating([])
        let second = await harness.ok("reminders_create", args)
        #expect(second["failed_count"] == 0)
        #expect(second["succeeded_count"] == 3)
        #expect(backend.createCalls == 4, "Only the failed item is retried")
        #expect(backend.reminders.filter { ["One", "Two", "Three"].contains($0.title) }.count == 3)

        let third = await harness.ok("reminders_create", args)
        #expect(third["replayed"] == true)
        #expect(backend.createCalls == 4)
    }

    // MARK: Updating

    @Test func updatesFields() async throws {
        let result = await harness.ok("reminders_update", ["id": "plan", "title": "Plan Q1", "notes": .null, "priority": "low", "due_date": "2026-12-08"])
        #expect(result["title"] == "Plan Q1")
        #expect(result["due"] == "2026-12-08")
        let changes = try #require(backend.updateCalls.last)
        #expect(changes.notes == .some(nil))
        #expect(changes.priority == .low)
    }

    @Test func dueDateAndTimeEditsCompose() async throws {
        // Add a time to a date-only reminder: keeps the date, turns the alert on.
        await harness.ok("reminders_update", ["id": "eggs", "due_time": "18:00"])
        var eggs = try #require(backend.reminders.first { $0.id == "eggs" })
        #expect(eggs.due == ReminderDue(year: 2026, month: 12, day: 2, time: TimeOfDay(minutes: 1080), timeZone: Self.la))
        #expect(eggs.alertAtDueTime)
        // Remove the time, keep the date.
        await harness.ok("reminders_update", ["id": "eggs", "due_time": .null])
        eggs = try #require(backend.reminders.first { $0.id == "eggs" })
        #expect(eggs.due == ReminderDue(year: 2026, month: 12, day: 2))
        // Remove the due date entirely.
        await harness.ok("reminders_update", ["id": "eggs", "due_date": .null])
        #expect(backend.reminders.first { $0.id == "eggs" }?.due == nil)
        // A time alone can't be added to an undated reminder.
        #expect(await harness.errorCode("reminders_update", ["id": "plan", "due_time": "09:00"]) == "invalid_argument")
        #expect(await harness.errorCode("reminders_update", ["id": "milk", "due_date": .null, "due_time": "09:00"]) == "invalid_argument")
    }

    @Test func updateRules() async {
        #expect(await harness.errorCode("reminders_update", ["id": "plan"]) == "invalid_argument")
        #expect(await harness.errorCode("reminders_update", ["id": "team-task", "title": "X"]) == "read_only")
        #expect(await harness.errorCode("reminders_update", ["id": "plan", "list_id": "secret"]) == "not_shared")
        #expect(await harness.errorCode("reminders_update", ["id": "hidden", "title": "X"]) == "not_found")
        await harness.ok("reminders_update", ["id": "plan", "list_id": "groceries"])
        #expect(backend.reminders.first { $0.id == "plan" }?.listID == "groceries")
    }

    @Test func setCompletedIsIdempotent() async {
        let done = await harness.ok("reminders_set_completed", ["id": "milk", "completed": true])
        #expect(done["completed"] == true)
        await harness.ok("reminders_set_completed", ["id": "milk", "completed": true])
        #expect(backend.updateCalls.count == 1, "Already completed: no second write")
        await harness.ok("reminders_set_completed", ["id": "bread", "completed": false])
        #expect(backend.reminders.first { $0.id == "bread" }?.isCompleted == false)
    }

    // MARK: Deleting

    @Test func deletesOneReminderWithAllowChanges() async {
        await harness.ok("reminders_delete", ["id": "milk"])
        #expect(!backend.reminders.contains { $0.id == "milk" })
        #expect(await harness.errorCode("reminders_delete", ["id": "hidden"]) == "not_found")
    }

    @Test func deletingAListNeedsTheDeletionSwitchAndTheRightCount() async {
        #expect(await harness.errorCode("reminders_delete_list", ["list_id": "groceries", "expected_reminder_count": 3]) == "read_only")
        let harness = harness(deletions: true)
        let mismatch = await harness.failure("reminders_delete_list", ["list_id": "groceries", "expected_reminder_count": 2])
        #expect(mismatch["code"] == "conflict")
        #expect(mismatch["details"]?["reminder_count"] == 3)
        #expect(backend.lists.contains { $0.id == "groceries" })

        let result = await harness.ok("reminders_delete_list", ["list_id": "groceries", "expected_reminder_count": 3])
        #expect(result["deleted_reminder_count"] == 3)
        #expect(!backend.lists.contains { $0.id == "groceries" })
        #expect(harness.grants.grant(for: .reminders).selected.contains("groceries") == false)
    }

    @Test func createdListsAreSharedAutomatically() async throws {
        let list = await harness.ok("reminders_create_list", ["name": "Packing", "same_account_as_list_id": "work"])
        let id = try #require(list["id"]?.stringValue)
        #expect(list["account"] == "Exchange")
        #expect(harness.grants.grant(for: .reminders).selected.contains(id))
        await harness.ok("reminders_create", ["list_id": .string(id), "items": [["title": "Socks"]]])
        #expect(await harness.errorCode("reminders_create_list", ["name": "X", "same_account_as_list_id": "secret"]) == "not_shared")
    }
}
