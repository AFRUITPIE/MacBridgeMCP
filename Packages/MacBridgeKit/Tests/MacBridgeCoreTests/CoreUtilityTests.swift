import Foundation
import MacBridgeCore
import Synchronization
import Testing

@Suite("Grants")
struct GrantTests {
    @Test func invariantsAreEnforcedOnWrite() {
        var grants = Grants()
        grants[.mail] = IntegrationGrant(enabled: true, writesEnabled: true, deletionsEnabled: true)
        #expect(grants[.mail].canWrite == false)
        #expect(grants[.mail].canDelete == false)

        grants[.calendar] = IntegrationGrant(enabled: true, writesEnabled: true, deletionsEnabled: true)
        #expect(grants[.calendar].deletionsEnabled == false, "Calendar has no deletion switch")

        grants[.notes] = IntegrationGrant(enabled: true, writesEnabled: false, deletionsEnabled: true)
        #expect(grants[.notes].deletionsEnabled == false, "Deleting requires Allow changes")
    }

    @Test func roundTripsThroughPersistence() {
        let persistence = InMemoryGrantPersistence()
        let store = GrantStore(persistence: persistence)
        store.update(.photos) {
            $0.enabled = true
            $0.selected = ["album:1"]
            $0.options = [.includeLocation]
        }
        let reloaded = GrantStore(persistence: persistence)
        #expect(reloaded.grant(for: .photos).selected == ["album:1"])
        #expect(reloaded.grant(for: .photos).options == [.includeLocation])
    }

    @Test func migratesVersionOneSettings() throws {
        let suiteName = "MacBridgeCoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let legacy = #"{"notes":{"enabled":true,"writesEnabled":true,"selected":["folder:x"],"options":["deletions"]},"#
            + #""photos":{"enabled":true,"selected":[],"options":["include_location"]},"bogus":{"enabled":true}}"#
        defaults.set(Data(legacy.utf8), forKey: "grants.v1")

        let grants = try #require(UserDefaultsGrantPersistence(defaults: defaults).load())
        #expect(grants[.notes].canDelete)
        #expect(grants[.notes].selected == ["folder:x"])
        #expect(grants[.photos].options == [.includeLocation])
    }

    /// The shape the previous app actually wrote: the map wrapped in `storage`.
    @Test func migratesWrappedVersionOneSettings() throws {
        let legacy = #"{"storage":{"photos":{"enabled":true,"writesEnabled":true,"selected":["library","album:A"],"#
            + #""options":["include_location","deletions","delete_created_only"]},"#
            + #""notes":{"enabled":true,"writesEnabled":true,"selected":["account:x"],"options":["deletions"]},"#
            + #""mail":{"enabled":true,"writesEnabled":true,"selected":["account:m"]}}}"#
        let suiteName = "MacBridgeCoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data(legacy.utf8), forKey: "grants.v1")
        let grants = try #require(UserDefaultsGrantPersistence(defaults: defaults).load())
        #expect(grants[.photos].selected == ["library", "album:A"])
        #expect(grants[.photos].options == [.includeLocation])
        #expect(grants[.photos].canWrite)
        #expect(!grants[.photos].canDelete, "Deleting only what MacBridge created must not become deleting anything.")
        #expect(grants[.notes].canDelete)
        #expect(grants[.mail].enabled && !grants[.mail].canWrite)
        #expect(defaults.data(forKey: "grants.v2") != nil, "Migrated settings are saved in the current format.")
    }

    @Test func changesStreamEmitsCurrentThenUpdates() async {
        let store = GrantStore()
        var iterator = store.changes().makeAsyncIterator()
        #expect(await iterator.next()?[.calendar].enabled == false)
        store.update(.calendar) { $0.enabled = true }
        #expect(await iterator.next()?[.calendar].enabled == true)
    }

    @Test func noOpUpdatesDoNotPersist() {
        final class CountingPersistence: GrantPersistence {
            let saves = Mutex(0)
            func load() -> Grants? { nil }
            func save(_ grants: Grants) { saves.withLock { $0 += 1 } }
        }
        let persistence = CountingPersistence()
        let store = GrantStore(persistence: persistence)
        store.update(.calendar) { $0.enabled = false }
        #expect(persistence.saves.withLock { $0 } == 0)
    }
}

@Suite("Dates")
struct DateTests {
    let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    @Test func parsesTheThreeForms() throws {
        let date = try DateInput(parsing: "2026-11-27", argument: "d")
        #expect(!date.hasTime)
        let local = try DateInput(parsing: "2026-11-27T09:30", argument: "d")
        #expect(local.hour == 9 && local.minute == 30 && local.offset == nil)
        let offset = try DateInput(parsing: "2026-11-27T09:30:15.250-08:00", argument: "d")
        #expect(offset.offset == -8 * 3600 && offset.second == 15)
        let zulu = try DateInput(parsing: "2026-11-27T17:30Z", argument: "d")
        #expect(zulu.instant(in: losAngeles) == local.instant(in: losAngeles).addingTimeInterval(0))
    }

    @Test(arguments: ["2026-02-30", "2026-13-01", "2026-11-27T25:00", "27/11/2026", "2026-11-27+01:00", "2026-11-27T09:00+19:00"])
    func rejectsInvalidDates(_ raw: String) {
        #expect(throws: ToolError.self) { try DateInput(parsing: raw, argument: "d") }
    }

    @Test func acceptsLeapDayOnlyInLeapYears() {
        #expect(throws: Never.self) { try DateInput(parsing: "2028-02-29", argument: "d") }
        #expect(throws: ToolError.self) { try DateInput(parsing: "2027-02-29", argument: "d") }
    }

    @Test func dateOnlyEndIncludesTheWholeDay() throws {
        let end = try DateInput(parsing: "2026-11-27", argument: "end").exclusiveEnd(in: losAngeles)
        #expect(DateOutput.instant(end, in: losAngeles) == "2026-11-28T00:00:00-08:00")
    }

    @Test func dstGapMovesForward() throws {
        // 02:30 doesn't exist on 2026-03-08 in Los Angeles.
        let instant = try DateInput(parsing: "2026-03-08T02:30", argument: "d").instant(in: losAngeles)
        #expect(DateOutput.instant(instant, in: losAngeles) == "2026-03-08T03:30:00-07:00")
    }

    @Test func dayAcrossDSTEndIsTwentyFiveHours() throws {
        let start = try DateInput(parsing: "2026-11-01", argument: "s").instant(in: losAngeles)
        let end = try DateInput(parsing: "2026-11-01", argument: "e").exclusiveEnd(in: losAngeles)
        #expect(end.timeIntervalSince(start) == 25 * 3600)
    }

    @Test func timeOfDay() throws {
        #expect(try TimeOfDay(parsing: "9:05", argument: "t").minutes == 545)
        #expect(try TimeOfDay(parsing: "24:00", argument: "t").minutes == 1440)
        #expect(throws: ToolError.self) { try TimeOfDay(parsing: "24:01", argument: "t") }
        #expect(throws: ToolError.self) { try TimeOfDay(parsing: "0900", argument: "t") }
    }
}

@Suite("Paging")
struct PagingTests {
    func context(_ arguments: [String: JSONValue]) -> ToolContext {
        ToolContext(toolName: "t", arguments: arguments, grants: Grants())
    }

    @Test func walksPagesWithCursors() throws {
        let items = Array(0..<45)
        let first = try Paging.page(items, cursor: nil, limit: 20, context: context(["q": "x"]))
        #expect(first.items == Array(0..<20))
        let cursor = try #require(first.nextCursor)
        let second = try Paging.page(items, cursor: cursor, limit: 20, context: context(["q": "x", "cursor": .string(cursor)]))
        #expect(second.items == Array(20..<40))
        let third = try Paging.page(items, cursor: second.nextCursor, limit: 20, context: context(["q": "x"]))
        #expect(third.items == Array(40..<45))
        #expect(third.nextCursor == nil)
        #expect(third.total == 45)
    }

    @Test func rejectsCursorFromAnotherQuery() throws {
        let first = try Paging.page(Array(0..<30), cursor: nil, limit: 10, context: context(["q": "x"]))
        #expect(throws: ToolError.self) {
            try Paging.page(Array(0..<30), cursor: first.nextCursor, limit: 10, context: self.context(["q": "y"]))
        }
        #expect(throws: ToolError.self) {
            try Paging.page(Array(0..<30), cursor: "garbage", limit: 10, context: self.context([:]))
        }
    }

    @Test func opaqueReferencesRoundTrip() throws {
        let reference = OpaqueReference.encode("occ", ["e": "abc", "o": 12.5])
        #expect(try OpaqueReference.decode("occ", reference, argument: "id") == ["e": "abc", "o": 12.5])
        #expect(throws: ToolError.self) { try OpaqueReference.decode("msg", reference, argument: "id") }
    }
}

@Suite("Idempotency")
struct IdempotencyTests {
    actor Counter {
        var value = 0
        func increment() -> Int { value += 1; return value }
    }

    @Test func replaysCompletedResults() async throws {
        let store = IdempotencyStore()
        let counter = Counter()
        let body: @Sendable (IdempotencyJournal) async throws -> ToolResult = { _ in
            try ToolResult(["n": await counter.increment()])
        }
        let first = try await store.run(tool: "t", key: "k", arguments: ["a": 1], body)
        let second = try await store.run(tool: "t", key: "k", arguments: ["a": 1], body)
        #expect(first.structured["n"] == 1)
        #expect(second.structured["n"] == 1)
        #expect(second.structured["replayed"] == true)
        #expect(await counter.value == 1)
    }

    @Test func rejectsKeyReuseWithDifferentArguments() async throws {
        let store = IdempotencyStore()
        _ = try await store.run(tool: "t", key: "k", arguments: ["a": 1]) { _ in ToolResult(structured: [:]) }
        await #expect(throws: ToolError.self) {
            try await store.run(tool: "t", key: "k", arguments: ["a": 2]) { _ in ToolResult(structured: [:]) }
        }
    }

    @Test func partialBatchesResumeAndFailuresWithoutProgressAreForgotten() async throws {
        let store = IdempotencyStore()
        // Attempt 1: item a succeeds, b fails.
        let first = try await store.run(tool: "t", key: "k", arguments: [:]) { journal in
            await journal.record("a", "done-a")
            return ToolResult(structured: ["failed_count": 1])
        }
        #expect(first.structured["failed_count"] == 1)
        // Attempt 2 sees a as completed.
        let second = try await store.run(tool: "t", key: "k", arguments: [:]) { journal in
            #expect(journal.outcome(of: "a") == "done-a")
            #expect(journal.outcome(of: "b") == nil)
            return ToolResult(structured: ["failed_count": 0])
        }
        #expect(second.structured["replayed"] == nil)

        // A failure with no progress can be retried with the same key and new arguments.
        await #expect(throws: ToolError.self) {
            try await store.run(tool: "t", key: "fresh", arguments: ["x": 1]) { _ in throw ToolError.invalidArgument("bad") }
        }
        let retried = try await store.run(tool: "t", key: "fresh", arguments: ["x": 2]) { _ in ToolResult(structured: ["ok": true]) }
        #expect(retried.structured["ok"] == true)
    }

    @Test func expiresAfterLifetime() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 0))
        let store = IdempotencyStore(lifetime: 60, now: { clock.withLock { $0 } })
        let counter = Counter()
        let body: @Sendable (IdempotencyJournal) async throws -> ToolResult = { _ in
            try ToolResult(["n": await counter.increment()])
        }
        _ = try await store.run(tool: "t", key: "k", arguments: [:], body)
        clock.withLock { $0 = $0.addingTimeInterval(61) }
        let later = try await store.run(tool: "t", key: "k", arguments: [:], body)
        #expect(later.structured["n"] == 2)
    }

    @Test func filePersistenceIsPrivateAndReloads() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "mbk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "idempotency.json")
        let store = IdempotencyStore(persistence: FileIdempotencyPersistence(fileURL: url))
        _ = try await store.run(tool: "t", key: "k", arguments: [:]) { _ in ToolResult(structured: ["v": 1]) }

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)

        let reloaded = IdempotencyStore(persistence: FileIdempotencyPersistence(fileURL: url))
        let replay = try await reloaded.run(tool: "t", key: "k", arguments: [:]) { _ in ToolResult(structured: ["v": 2]) }
        #expect(replay.structured["v"] == 1)
    }
}

@Suite("JSONValue")
struct JSONValueTests {
    @Test func preservesIntegersAndDoubles() throws {
        let value = try JSONValue(data: Data(#"{"i":1,"d":1.5,"b":true,"n":null,"a":["x"]}"#.utf8))
        #expect(value == ["i": 1, "d": 1.5, "b": true, "n": .null, "a": ["x"]])
        #expect(value.jsonString == #"{"a":["x"],"b":true,"d":1.5,"i":1,"n":null}"#)
    }

    @Test func compactDropsNulls() {
        #expect(JSONValue.compact(["a": 1, "b": .null]) == ["a": 1])
    }
}
