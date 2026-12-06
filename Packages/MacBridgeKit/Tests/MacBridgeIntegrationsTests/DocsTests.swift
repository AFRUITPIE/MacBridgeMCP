import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Testing

/// Keeps docs/tools.json and docs/TOOLS.md in step with the code.
/// Regenerate with: UPDATE_DOCS=1 swift test --filter DocsTests
@Suite("Docs")
struct DocsTests {
    static let docs = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../docs").standardized

    var tools: [ToolDefinition] { AllServices().tools.sorted { $0.name < $1.name } }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try! encoder.encode(JSONValue.array(tools.map(\.mcpJSON))), as: UTF8.self) + "\n"
    }

    var markdown: String {
        var lines = ["# MacBridgeMCP tools", "", "Generated from the code by `DocsTests`. Don't edit by hand.", ""]
        let groups = Dictionary(grouping: tools) { $0.integration?.displayName ?? "MacBridge" }
        for group in groups.keys.sorted() {
            lines += ["## \(group)", "", "| Tool | Access | Description |", "| --- | --- | --- |"]
            for tool in groups[group]! {
                let access = switch tool.access {
                case .read: "read"
                case .write: tool.hints.destructive ? "changes (destructive)" : "changes"
                case .delete: "delete"
                }
                lines.append("| `\(tool.name)` | \(access) | \(tool.description.replacingOccurrences(of: "|", with: "\\|")) |")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    @Test func toolDocsAreCurrent() throws {
        let files = ["tools.json": json, "TOOLS.md": markdown]
        for (name, expected) in files {
            let url = Self.docs.appending(path: name)
            if ProcessInfo.processInfo.environment["UPDATE_DOCS"] == "1" {
                try expected.write(to: url, atomically: true, encoding: .utf8)
            } else {
                let current = try? String(contentsOf: url, encoding: .utf8)
                #expect(current == expected, "docs/\(name) is out of date. Run: UPDATE_DOCS=1 swift test --filter DocsTests")
            }
        }
    }
}
