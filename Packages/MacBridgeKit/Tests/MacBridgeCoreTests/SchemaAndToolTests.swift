import Foundation
import MacBridgeCore
import Testing

private struct EchoInput: ToolInput {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case title, count, tags, note
        case when
    }

    static let schema = Schema.object(nil, [
        "title": .string("Title", minLength: 1),
        "count": .integer("Count", min: 1, max: 5),
        "tags": .array(of: .string(), maxItems: 2),
        "note": .string("Nullable note"),
        "when": .string("Date"),
    ], required: ["title"])

    var title: String
    var count: Int?
    var tags: [String]?
    var note: Patch<String>
    var when: DateInput?
}

private struct EchoOutput: Encodable {
    var title: String
    var count: Int?
    var noteState: String
}

private func echoTool() -> ToolDefinition {
    ToolDefinition(
        "echo",
        title: "Echo",
        description: "Echoes input.",
        integration: .notes,
        access: .write,
        input: EchoInput.self
    ) { input, _ in
        let state = switch input.note {
        case .unchanged: "unchanged"
        case .clear: "clear"
        case .set(let value): "set:\(value)"
        }
        return try ToolResult(EchoOutput(title: input.title, count: input.count, noteState: state), summary: "Echoed.")
    }
}

private func runner(_ grants: Grants) -> ToolRunner {
    ToolRunner(
        registry: ToolRegistry([echoTool()]),
        grantStore: GrantStore(grants: grants),
        idempotency: IdempotencyStore()
    )
}

private var writableNotes: Grants {
    var grants = Grants()
    grants[.notes] = IntegrationGrant(enabled: true, writesEnabled: true)
    return grants
}

private func errorCode(_ result: JSONValue) -> String? {
    guard result["isError"] == true, let text = result["content"]?.arrayValue?.first?["text"]?.stringValue,
        let line = text.split(separator: "\n").last,
        let json = try? JSONValue(data: Data(line.utf8))
    else { return nil }
    return json["error"]?["code"]?.stringValue
}

private func errorMessage(_ result: JSONValue) -> String {
    result["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
}

@Suite("Tool runner")
struct ToolRunnerTests {
    @Test func decodesArgumentsAndReturnsStructuredContent() async {
        let result = await runner(writableNotes).call("echo", arguments: ["title": "Hi", "count": 2])
        #expect(result["isError"] == false)
        #expect(result["structuredContent"] == ["title": "Hi", "count": 2, "noteState": "unchanged"])
        let text = result["content"]?.arrayValue?.first?["text"]?.stringValue
        #expect(text?.hasPrefix("Echoed.\n") == true)
    }

    @Test func patchDistinguishesMissingNullAndValue() async {
        let tool = runner(writableNotes)
        let cleared = await tool.call("echo", arguments: ["title": "a", "note": .null])
        #expect(cleared["structuredContent"]?["noteState"] == "clear")
        let set = await tool.call("echo", arguments: ["title": "a", "note": "x"])
        #expect(set["structuredContent"]?["noteState"] == "set:x")
    }

    @Test(arguments: [
        (["count": 1] as JSONValue, "“title” is required."),
        (["title": ""] as JSONValue, "“title” cannot be empty."),
        (["title": "a", "count": 9] as JSONValue, "“count” must be at most 5."),
        (["title": "a", "count": "two"] as JSONValue, "“count” must be an integer."),
        (["title": "a", "tags": ["x", "y", "z"]] as JSONValue, "“tags” can have at most 2 items."),
        (["title": "a", "tags": [1]] as JSONValue, "“tags[0]” must be a string."),
        (["title": "a", "colour": "red"] as JSONValue, "Unknown argument “colour”."),
        (["title": "a", "when": "2026-02-30"] as JSONValue, "“when” is not a valid calendar date."),
        ("not an object" as JSONValue, "Arguments must be a JSON object."),
    ])
    func rejectsInvalidArguments(arguments: JSONValue, message: String) async {
        let result = await runner(writableNotes).call("echo", arguments: arguments)
        #expect(errorCode(result) == "invalid_argument")
        #expect(errorMessage(result).contains(message), "\(errorMessage(result))")
    }

    @Test func refusesWhenIntegrationIsOffOrReadOnly() async {
        let off = await runner(Grants()).call("echo", arguments: ["title": "a"])
        #expect(errorCode(off) == "integration_disabled")

        var readOnly = Grants()
        readOnly[.notes] = IntegrationGrant(enabled: true)
        let denied = await runner(readOnly).call("echo", arguments: ["title": "a"])
        #expect(errorCode(denied) == "read_only")
    }

    @Test func grantChecksHappenBeforeArgumentValidation() async {
        // A disabled integration must not leak argument requirements.
        let result = await runner(Grants()).call("echo", arguments: [:])
        #expect(errorCode(result) == "integration_disabled")
    }

    @Test func unknownToolIsAnError() async {
        let result = await runner(writableNotes).call("nope", arguments: nil)
        #expect(errorCode(result) == "unknown_tool")
    }

    @Test func listsOnlyToolsTheGrantsAllow() {
        #expect(runner(Grants()).listTools().isEmpty)
        var readOnly = Grants()
        readOnly[.notes] = IntegrationGrant(enabled: true)
        #expect(runner(readOnly).listTools().isEmpty)
        let names = runner(writableNotes).listTools().compactMap { $0["name"]?.stringValue }
        #expect(names == ["echo"])
    }

    @Test func advertisesAnnotations() {
        let json = echoTool().mcpJSON
        #expect(json["annotations"]?["readOnlyHint"] == false)
        #expect(json["annotations"]?["destructiveHint"] == false)
        #expect(json["inputSchema"]?["required"] == ["title"])
        #expect(json["inputSchema"]?["properties"]?["count"]?["maximum"] == 5)
    }

    @Test func liveGrantChangesApplyToTheNextCall() async {
        let store = GrantStore(grants: writableNotes)
        let tool = ToolRunner(registry: ToolRegistry([echoTool()]), grantStore: store, idempotency: IdempotencyStore())
        #expect(await tool.call("echo", arguments: ["title": "a"])["isError"] == false)
        store.update(.notes) { $0.writesEnabled = false }
        #expect(errorCode(await tool.call("echo", arguments: ["title": "a"])) == "read_only")
    }
}

@Suite("Schema")
struct SchemaTests {
    @Test func nestedObjectsValidateMembers() {
        let schema = Schema.object(nil, ["r": .object(nil, ["f": .string(oneOf: ["a", "b"])], required: ["f"])])
        #expect(throws: ToolError.invalidArgument("“r.f” is required.")) {
            try schema.validateArguments(["r": [:]])
        }
        #expect(throws: ToolError.self) {
            try schema.validateArguments(["r": ["f": "c"]])
        }
        #expect(throws: Never.self) {
            try schema.validateArguments(["r": ["f": "a"]])
        }
    }

    @Test func explicitNullCountsAsAbsentForRequired() {
        let schema = Schema.object(nil, ["a": .string()], required: ["a"])
        #expect(throws: ToolError.self) { try schema.validateArguments(["a": .null]) }
    }

    @Test func integralDoublesAreAcceptedAsIntegers() {
        let schema = Schema.object(nil, ["n": .integer(min: 1)])
        #expect(throws: Never.self) { try schema.validateArguments(["n": 3.0]) }
        #expect(throws: ToolError.self) { try schema.validateArguments(["n": 3.5]) }
    }
}
