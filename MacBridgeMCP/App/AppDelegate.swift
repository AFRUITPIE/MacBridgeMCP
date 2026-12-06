import AppKit
import Observation
import ServiceManagement

/// Shared UI state.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    var sessions: [XPCServer.SessionInfo] = []
    var serviceProblem: String?
    var loginItemNeedsApproval = false
    var shouldShowSettingsOnLaunch = false
    /// Bumped when grants change so views re-read GrantStore.
    var grantsRevision = 0
}

/// Process roles:
/// - **Service**: started by launchd through the LaunchAgent (or directly during local debugging
///   with `--service` / `MACBRIDGE_RUN_SERVICE=1`). Vends the Mach service, shows the menu bar
///   item, and owns all Apple data access.
/// - **Launcher**: opened from Finder or by macbridge-mcp. Registers the LaunchAgent,
///   wakes the service through XPC, hands off to it, and quits. If the hand-off fails
///   it stays open to explain how to fix it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var handoffConnection: NSXPCConnection?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hosted tests open Settings with fixtures and must never touch the user's LaunchAgent or live data.
        if AppUI.isRunningTests { return }

        ToolCatalog.registerAll()

        // Developer aid: print every tool's MCP definition (regardless of grants) and exit.
        if CommandLine.arguments.contains("--dump-tools") {
            FileHandle.standardOutput.write(ToolRegistry.shared.allToolsJSON())
            exit(0)
        }

        GrantStore.shared.observe { _ in
            Task { @MainActor in AppModel.shared.grantsRevision += 1 }
        }

        let env = ProcessInfo.processInfo.environment
        let isService = env["XPC_SERVICE_NAME"] == MacBridgeIPC.agentLabel
            || CommandLine.arguments.contains("--service")
            || env["MACBRIDGE_RUN_SERVICE"] == "1"

        if isService {
            startService()
        } else {
            startLauncher(showSettings: !CommandLine.arguments.contains("--background"))
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppUI.requestSettings()
        return true
    }

    // MARK: Service

    private func startService() {
        if CodeSigningIdentity.currentTeamIdentifier() == nil {
            AppModel.shared.serviceProblem = "MacBridgeMCP must be signed with a Development Team. Connections are refused."
        }
        XPCServer.shared.setOnSessionsChanged { sessions in
            Task { @MainActor in AppModel.shared.sessions = sessions }
        }
        XPCServer.shared.start()

        // First run: nothing configured yet, so show Settings.
        if Integration.allCases.allSatisfy({ !GrantStore.shared.grant($0).enabled }),
           !UserDefaults.standard.bool(forKey: "didShowFirstRun") {
            UserDefaults.standard.set(true, forKey: "didShowFirstRun")
            AppModel.shared.shouldShowSettingsOnLaunch = true
        }
    }

    // MARK: Launcher

    private func startLauncher(showSettings: Bool) {
        let agent = SMAppService.agent(plistName: MacBridgeIPC.agentPlistName)
        var registrationError: NSError?
        if agent.status != .enabled {
            do {
                try agent.register()
            } catch {
                registrationError = error as NSError
                Log.error("LaunchAgent registration failed: \(registrationError?.code ?? 0)")
            }
        }
        switch agent.status {
        case .requiresApproval:
            AppModel.shared.loginItemNeedsApproval = true
            AppModel.shared.serviceProblem = "Allow MacBridgeMCP in System Settings › General › Login Items so assistants can start it."
            SMAppService.openSystemSettingsLoginItems()
            return
        case .notFound:
            AppModel.shared.serviceProblem = "The MacBridgeMCP background service could not be registered. Move the app to /Applications and reopen it."
            return
        case .notRegistered where registrationError != nil:
            AppModel.shared.serviceProblem = "Could not register the MacBridgeMCP background service (error \(registrationError?.code ?? 0)). Move the app to /Applications and reopen it."
            AppUI.requestSettings()
            return
        default:
            break
        }
        handOff(showSettings: showSettings, attempt: 0)
    }

    private func handOff(showSettings: Bool, attempt: Int) {
        handoffConnection?.invalidate()
        handoffConnection = nil

        guard let requirement = CodeSigningIdentity.requirement(forIdentifiers: [MacBridgeIPC.appBundleIdentifier]) else {
            AppModel.shared.serviceProblem = "MacBridgeMCP must be signed with a Development Team before it can hand off to the background service."
            AppUI.requestSettings()
            return
        }

        let conn = NSXPCConnection(machServiceName: MacBridgeIPC.machServiceName, options: [])
        conn.setCodeSigningRequirement(requirement)
        conn.remoteObjectInterface = MacBridgeIPC.serviceInterface()
        conn.resume()
        handoffConnection = conn

        let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self, weak conn] _ in
            Task { @MainActor in
                guard let self, self.handoffConnection === conn else { return }
                conn?.invalidate()
                self.handoffConnection = nil
                if attempt < 5 {
                    try? await Task.sleep(for: .seconds(1))
                    self.handOff(showSettings: showSettings, attempt: attempt + 1)
                } else {
                    AppModel.shared.serviceProblem = "The MacBridgeMCP background service did not start. Check System Settings › General › Login Items."
                    AppModel.shared.loginItemNeedsApproval = true
                    AppUI.requestSettings()
                }
            }
        } as? MacBridgeServiceProtocol

        proxy?.activateUserInterface(showSettings: showSettings) { [weak conn] in
            Task { @MainActor in
                conn?.invalidate()
                NSApp.terminate(nil)
            }
        }
    }
}
