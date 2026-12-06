import AppKit
import MacBridgeIPC
import ServiceManagement

/// The launchd agent that starts MacBridgeMCP when `macbridge-mcp` connects.
@MainActor
enum LaunchAgent {
    static func service(_ names: IPCServiceNames) -> SMAppService { .agent(plistName: names.agentPlistName) }

    /// Registers the agent so launchd can start the app on demand.
    static func registerIfNeeded(names: IPCServiceNames, model: AppModel) {
        let agent = service(names)
        if agent.status != .enabled {
            do {
                try agent.register()
            } catch {
                model.reportServiceProblem(String(localized: "MacBridgeMCP couldn't register its background service. Move it to the Applications folder and open it again."))
                return
            }
        }
        switch agent.status {
        case .enabled:
            model.reportServiceProblem(nil)
        case .requiresApproval:
            model.reportServiceProblem(String(localized: "Allow MacBridgeMCP in System Settings › General › Login Items & Extensions so assistants can reach it."))
        default:
            model.reportServiceProblem(String(localized: "MacBridgeMCP's background service isn't available. Move it to the Applications folder and open it again."))
        }
    }

    /// For a copy opened from Finder: registers the agent, asks the launchd-started
    /// copy to show Settings, then quits. If that fails, this copy stays to show the problem.
    static func handOff(names: IPCServiceNames, model: AppModel) async {
        registerIfNeeded(names: names, model: model)
        for _ in 0..<10 {
            if let client = try? IPCClient(names: names, onEvent: { _ in }, onDisconnect: {}),
               (try? await client.send(.showSettings)) != nil {
                client.close()
                NSApp.terminate(nil)
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        model.requestSettings()
    }
}
