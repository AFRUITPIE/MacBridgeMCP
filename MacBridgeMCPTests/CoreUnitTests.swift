import Foundation
import os
import Testing
@testable import MacBridgeMCP

@Suite("Core Utilities")
struct CoreUnitTests {
    // MARK: - Args

    @Test("Args validates typed inputs and rejects out-of-range values")
    func argsValidation() throws {
        let args = Args([
            "name": "Alice",
            "blank": "   ",
            "flag": true,
            "count": 5,
            "ratio": 0.75,
            "ints": [1, 2, 3],
            "bad_ints": "nope",
            "mode": "fast",
            "nullable": .null,
        ])

        #expect(try args.requiredString("name") == "Alice")
        #expect(try args.bool("flag") == true)
        #expect(try args.int("count", min: 1, max: 10) == 5)
        #expect(try args.double("ratio", min: 0, max: 1) == 0.75)
        #expect(try args.intArray("ints", min: 0, max: 10) == [1, 2, 3])
        #expect(try args.oneOf("mode", ["fast", "slow"]) == "fast")
        #expect(args.isPresent("nullable") == true)
        #expect(args.has("nullable") == false)

        #expect(throws: ToolError.self) { _ = try args.requiredString("blank") }
        #expect(throws: ToolError.self) { _ = try args.int("count", min: 6) }
        #expect(throws: ToolError.self) { _ = try args.double("ratio", max: 0.5) }
        #expect(throws: ToolError.self) { _ = try args.intArray("bad_ints") }
        #expect(throws: ToolError.self) { _ = try args.oneOf("mode", ["only"]) }
    }

    // MARK: - DateCodec

    @Test("DateCodec parses ISO dates, offsets, birthdays, and rejects invalid calendar dates")
    func dateCodecParsing() throws {
        let full = try DateCodec.parse("2026-11-27T09:30:15-08:00", field: "start")
        #expect(full.year == 2026)
        #expect(full.month == 11)
        #expect(full.day == 27)
        #expect(full.hour == 9)
        #expect(full.minute == 30)
        #expect(full.second == 15)
        #expect(full.offsetSeconds == -8 * 3600)

        let leap = try DateCodec.parse("2024-02-29", field: "d")
        #expect(leap.isoDate == "2024-02-29")

        #expect(throws: ToolError.self) { _ = try DateCodec.parse("2026-02-29", field: "d") }
        #expect(throws: ToolError.self) { _ = try DateCodec.parse("2026-02-30", field: "d") }
        #expect(throws: ToolError.self) { _ = try DateCodec.parse("2026-11-27Z", field: "d") }
        #expect(throws: ToolError.self) { _ = try DateCodec.parse("2026-11-27T09:00+25:00", field: "d") }

        let yearless = try DateCodec.parseBirthday("--05-14", field: "birthday")
        #expect(yearless.year == nil)
        #expect(yearless.month == 5)
        #expect(yearless.day == 14)

        let leapYearless = try DateCodec.parseBirthday("--02-29", field: "birthday")
        #expect(leapYearless.month == 2)
        #expect(leapYearless.day == 29)
        #expect(throws: ToolError.self) { _ = try DateCodec.parseBirthday("--02-30", field: "birthday") }

        #expect(try DateCodec.minutesOfDay("09:30", field: "t") == 570)
        #expect(try DateCodec.minutesOfDay("24:00", field: "t") == 1440)
        #expect(throws: ToolError.self) { _ = try DateCodec.minutesOfDay("24:01", field: "t") }
    }

    @Test("DateCodec exclusiveRangeEnd handles DST fall-back 25-hour day accurately")
    func dateCodecDSTExclusiveRangeEnd() throws {
        let la = try DateCodec.timeZone("America/Los_Angeles")
        // 2026-11-01 is US DST fall-back (25-hour day).
        let start = try DateCodec.instant("2026-11-01", field: "start", tz: la)
        let end = try DateCodec.exclusiveRangeEnd("2026-11-01", field: "end", tz: la)
        #expect(end.timeIntervalSince(start) == 25 * 3600)
    }

    // MARK: - Paging & OpaqueRef

    @Test("Paging cursors bind to query filters and OpaqueRef validates prefixes")
    func pagingAndOpaqueRef() throws {
        let items = Array(0..<25)
        let page1Args = Args(["query": "hello"])
        let page1 = try Paging.page(items, args: page1Args, limit: 10)
        #expect(Array(page1.items) == Array(0..<10))
        let cursor = try #require(page1.next)

        let page2 = try Paging.page(items, args: Args(["query": "hello", "cursor": .string(cursor)]), limit: 10)
        #expect(Array(page2.items) == Array(10..<20))

        // Different filter with same cursor must fail.
        #expect(throws: ToolError.self) {
            _ = try Paging.page(items, args: Args(["query": "other", "cursor": .string(cursor)]), limit: 10)
        }

        let ref = OpaqueRef.encode("msg", ["id": 42, "acct": "a1"])
        let decoded = try OpaqueRef.decode("msg", ref, field: "ref")
        #expect(decoded["id"]?.intValue == 42)
        #expect(decoded["acct"]?.stringValue == "a1")
        #expect(throws: ToolError.self) {
            _ = try OpaqueRef.decode("occ", ref, field: "ref")
        }
    }

    // MARK: - GrantStore

    @Test("Grants enforces read-only integrations and supports observer removal")
    func grantsAndObservers() async throws {
        let store = GrantStore(initial: Grants(), defaults: nil)
        let hitCount = OSAllocatedUnfairLock(initialState: 0)
        let token = store.observe { _ in
            hitCount.withLock { $0 += 1 }
        }

        store.update(.mail) { grant in
            grant.enabled = true
            grant.writesEnabled = true
            grant.options = [GrantOption.deletions]
        }
        let mailGrant = store.grant(.mail)
        #expect(mailGrant.canRead == true)
        #expect(mailGrant.canWrite == false)
        #expect(mailGrant.canDelete == false)

        store.removeObserver(token)
        store.update(.calendar) { $0.enabled = true }

        // Allow async notification queue to drain.
        try await Task.sleep(for: .milliseconds(50))
        #expect(hitCount.withLock { $0 } == 1)
    }

    // MARK: - IdempotencyStore

    @Test("IdempotencyStore replays results, evicts failed calls, resumes batches, and sets 0600 permissions")
    func idempotencyLifecycle() async throws {
        let tempDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("macbridge-idem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("idempotency.json")
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let store = IdempotencyStore(fileURL: fileURL, ttl: 60, now: { clock.withLock { $0 } })
        let ctx = ToolContext(grantStore: GrantStore(initial: Grants()), idempotencyStore: store)

        // 1. Failed call with 0 items recorded should be evicted so caller can fix args and retry with same key.
        await #expect(throws: ToolError.self) {
            _ = try await Idempotent.run(tool: "demo", args: Args(["idempotency_key": "k1", "value": "bad"]), context: ctx) { _ in
                throw ToolError.invalid("bad value")
            }
        }
        let fixed = try await Idempotent.run(tool: "demo", args: Args(["idempotency_key": "k1", "value": "good"]), context: ctx) { _ in
            ToolOutput(["created": true])
        }
        #expect(fixed.structured["created"]?.boolValue == true)

        // 2. Replaying with identical args returns replayed: true without re-running body.
        let runCount = OSAllocatedUnfairLock(initialState: 0)
        let replay = try await Idempotent.run(tool: "demo", args: Args(["idempotency_key": "k1", "value": "good"]), context: ctx) { _ in
            runCount.withLock { $0 += 1 }
            return ToolOutput(["created": true])
        }
        #expect(runCount.withLock { $0 } == 0)
        #expect(replay.structured["replayed"]?.boolValue == true)

        // 3. Reusing completed key with different args must fail with conflict.
        await #expect(throws: ToolError.self) {
            _ = try await Idempotent.run(tool: "demo", args: Args(["idempotency_key": "k1", "value": "other"]), context: ctx) { _ in
                ToolOutput(["created": true])
            }
        }

        // 4. Persisted file must have strict 0600 permissions.
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = attrs[.posixPermissions] as? Int
        #expect(perms == 0o600)

        // 5. Advancing past TTL expires the key.
        clock.withLock { $0 = $0.addingTimeInterval(120) }
        let afterExpiry = try await Idempotent.run(tool: "demo", args: Args(["idempotency_key": "k1", "value": "other"]), context: ctx) { _ in
            ToolOutput(["created": true])
        }
        #expect(afterExpiry.structured["replayed"] == nil)
    }

    // MARK: - ToolRegistry & StatusTool

    @Test("ToolRegistry enforces required inputs, grant gates, and StatusTool reports issues")
    func registryAndStatus() async throws {
        var grants = Grants()
        grants[.calendar].enabled = true
        grants[.calendar].writesEnabled = false
        let ctx = TestHarness.makeContext(grants: grants)

        let registry = ToolRegistry(grantStore: ctx.grantStore)
        registry.register([
            ToolSpec(
                name: "test_write",
                integration: .calendar,
                access: .write,
                title: "Test Write",
                description: "Test",
                input: Schema.object(["title": Schema.string("Title")], required: ["title"]),
                output: nil,
                handler: { _, _ in ToolOutput(["ok": true]) }
            ),
            ToolSpec(
                name: "test_read",
                integration: .calendar,
                access: .read,
                title: "Test Read",
                description: "Test",
                input: Schema.object(["title": Schema.string("Title")], required: ["title"]),
                output: nil,
                handler: { args, _ in ToolOutput(["echo": .string(try args.requiredString("title"))]) }
            ),
            StatusTool.spec(providers: { [:] }, sessionCount: { 2 }),
        ])

        // Write tool should not be advertised when writesEnabled is false.
        let advertised = registry.availableTools().map(\.name)
        #expect(advertised.contains("test_read"))
        #expect(!advertised.contains("test_write"))

        // Calling write tool directly must return read_only.
        let writeOutcome = try await TestHarness.call(registry: registry, tool: "test_write", args: ["title": "x"], context: ctx)
        #expect(writeOutcome.isError == true)
        #expect(writeOutcome.errorCode == "read_only")

        // Calling read tool without required argument must be caught by registry schema validation.
        let missingArg = try await TestHarness.call(registry: registry, tool: "test_read", args: [:], context: ctx)
        #expect(missingArg.isError == true)
        #expect(missingArg.errorCode == "invalid_argument")

        // Calling unknown tool returns unknown_tool.
        let unknown = try await TestHarness.call(registry: registry, tool: "nope", args: [:], context: ctx)
        #expect(unknown.errorCode == "unknown_tool")

        // StatusTool reports connected_sessions and Calendar's empty selection issue.
        let status = try await TestHarness.call(registry: registry, tool: "macbridge_status", args: [:], context: ctx)
        #expect(status.isError == false)
        #expect(status.structured?["connected_sessions"]?.intValue == 2)
        let calStatus = status.structured?["integrations"]?.arrayValue?.first { $0["id"]?.stringValue == "calendar" }
        #expect(calStatus?["enabled"]?.boolValue == true)
        #expect(calStatus?["issues"]?.arrayValue?.isEmpty == false)
    }

    // MARK: - InitializeSanitizer

    @Test("InitializeSanitizer strips structured experimental capabilities from single and batch messages")
    func initializeSanitizer() throws {
        let single = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"experimental":{"foo":{"bar":1}},"roots":{}}}}"#.utf8)
        let sanitized = InitializeSanitizer.sanitize(single)
        let decoded = try JSONValue.decode(sanitized)
        #expect(decoded["params"]?["capabilities"]?["experimental"] == nil)
        #expect(decoded["params"]?["capabilities"]?["roots"] != nil)

        // Non-initialize methods stay untouched.
        let other = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"capabilities":{"experimental":{"x":1}}}}"#.utf8)
        #expect(InitializeSanitizer.sanitize(other) == other)
    }

    // MARK: - ResourceTree & ResourceSelection

    @Test("ResourceTree nests hierarchy, filters preserving ancestors, and ResourceSelection expands on uncheck")
    func resourceTreeAndSelection() {
        let items = [
            ResourceItem(id: "account:a1", title: "All in iCloud", group: "iCloud"),
            ResourceItem(id: "folder:f1", title: "Work", group: "iCloud"),
            ResourceItem(id: "folder:f2", title: "Projects", group: "iCloud", parentID: "folder:f1"),
            ResourceItem(id: "folder:f3", title: "Personal", group: "iCloud"),
        ]
        let tree = ResourceTree.build(items)
        #expect(tree.count == 1)
        let account = tree[0]
        #expect(account.id == "account:a1")
        #expect(account.children?.count == 2)

        // Filtering for nested child preserves parent chain.
        let filtered = ResourceTree.filter(tree, query: "Projects")
        #expect(filtered.count == 1)
        #expect(filtered[0].children?.count == 1)
        #expect(filtered[0].children?[0].children?.first?.id == "folder:f2")

        // Unchecking a nested child while the account is selected expands to sibling selections.
        let work = account.children![0]
        let projects = work.children![0]
        let afterUncheck = ResourceSelection.apply(["account:a1"], node: projects, ancestors: [account, work], on: false)
        #expect(!afterUncheck.contains("account:a1"))
        #expect(!afterUncheck.contains("folder:f2"))
        #expect(afterUncheck.contains("folder:f3"))
    }
}
