// macbridge-mcp: the MCP server assistants launch over stdio. It forwards every
// request to MacBridgeMCP.app over XPC and touches no Apple data itself, so
// permissions and sharing always belong to the signed app. stdout carries only
// MCP messages; diagnostics go to stderr and the unified log.

import AppKit
import Foundation
import MacBridgeHelperKit
import MacBridgeIPC
import MCPStdio

let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
let executablePath = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).resolvingSymlinksInPath().path

switch HelperCommandLine.parse(Array(CommandLine.arguments.dropFirst()), executablePath: executablePath, version: version) {
case .print(let text):
    print(text)
    exit(0)
case .usageError(let text):
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
case .runServer:
    break
}

/// The app's identifiers, derived from this helper's (`<app id>.cli`).
let names = IPCServiceNames.fromBundleIdentifier(Bundle.main.bundleIdentifier)

/// The app bundle containing this helper: …/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp.
let appURL = URL(filePath: executablePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

let bridge = HelperBridge(configuration: .init(
    connect: { onEvent, onDisconnect in try IPCClient(names: names, onEvent: onEvent, onDisconnect: onDisconnect) },
    launchApp: {
        // Normally launchd starts the app on demand. Opening it covers the first run,
        // before the app has registered its background service.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
    }
))

let server = MCPServer(info: HelperCommandLine.serverInfo(version: version), provider: bridge, transport: StdioTransport())
await bridge.setToolsChangedHandler { Task { await server.notifyToolsChanged() } }
await server.run()
exit(0)
