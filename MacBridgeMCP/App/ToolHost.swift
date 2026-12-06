import Foundation
import MacBridgeCore
import MacBridgeIPC

/// Answers helper requests with the tool runner. Runs off the main actor.
nonisolated struct ToolHost: IPCServiceHandler {
    let runner: ToolRunner
    let version: String
    let onShowSettings: @Sendable () async -> Void

    var serverVersion: String { version }

    func listTools(session: IPCSessionInfo) async -> Data {
        JSONValue.array(runner.listTools()).data()
    }

    func callTool(name: String, arguments: Data, session: IPCSessionInfo, progress: @escaping ToolProgressHandler) async -> Data {
        let parsed = try? JSONValue(data: arguments)
        return await runner.call(name, arguments: parsed, progress: progress).data()
    }

    func showSettings() async {
        await onShowSettings()
    }
}
