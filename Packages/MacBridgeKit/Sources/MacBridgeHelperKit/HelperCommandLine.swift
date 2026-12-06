import Foundation
import MacBridgeCore
public import MCPStdio

/// Developer and setup commands. MCP clients run the helper with no arguments.
public enum HelperCommandLine {
    public enum Outcome: Equatable, Sendable {
        /// Print to stdout and exit with status 0.
        case print(String)
        /// Print to stderr and exit with status 2.
        case usageError(String)
        /// No command: run the MCP server.
        case runServer
    }

    public static let usage = """
        usage: macbridge-mcp                 Run the MCP server on stdin/stdout (what assistants do)
               macbridge-mcp --print-config [claude|gemini|codex]
               macbridge-mcp --version
        """

    public static func parse(_ arguments: [String], executablePath: String, version: String) -> Outcome {
        guard let first = arguments.first else { return .runServer }
        switch first {
        case "--version":
            return .print("macbridge-mcp \(version)")
        case "--help", "-h":
            return .print(usage)
        case "--print-config":
            let client = arguments.dropFirst().first ?? "claude"
            guard let config = configuration(for: client, executablePath: executablePath) else {
                return .usageError("Unknown client “\(client)”. Use claude, gemini, or codex.\n\n\(usage)")
            }
            return .print(config)
        default:
            return .usageError("Unknown option “\(first)”.\n\n\(usage)")
        }
    }

    static func configuration(for client: String, executablePath: String) -> String? {
        switch client {
        case "claude":
            let json: JSONValue = ["mcpServers": ["macbridge": ["command": .string(executablePath), "args": []]]]
            return pretty(json)
        case "gemini":
            // trust: false keeps Gemini CLI asking before each tool call.
            let json: JSONValue = ["mcpServers": ["macbridge": ["command": .string(executablePath), "args": [], "trust": false]]]
            return pretty(json)
        case "codex":
            return """
                [mcp_servers.macbridge]
                command = "\(executablePath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))"
                # Photo analysis can take minutes on large albums.
                tool_timeout_sec = 3600
                """
        default:
            return nil
        }
    }

    private static func pretty(_ json: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(json)) ?? json.data()
        return String(decoding: data, as: UTF8.self)
    }

    /// What the server tells assistants about itself.
    public static func serverInfo(version: String) -> MCPServerInfo {
        MCPServerInfo(
            name: "macbridge",
            title: "MacBridge",
            version: version,
            instructions: """
                Tools for the Mac user's Calendar, Reminders, Contacts, Apple Music, Notes, Mail, Photos, and Messages, \
                limited to what they chose to share in MacBridgeMCP. Search tools return compact results; fetch full \
                details only for the item you need. If a tool is missing or fails with a permission error, call \
                macbridge_status and relay its remedy to the user. Pass an idempotency_key on create, append, and add \
                calls so retries never duplicate content.
                """
        )
    }
}
