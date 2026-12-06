import AppKit
import MacBridgeCore
import MacBridgeIntegrations
import MacBridgeIPC
import MacBridgeLive
import Observation
import os

/// App state shared by the menu and Settings. Grants live in `GrantStore`, which
/// the tool runner reads on every call; this model mirrors them for SwiftUI.
@MainActor
@Observable
final class AppModel {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    private(set) var grants: Grants
    private(set) var sessions: [IPCSessionInfo] = []
    private(set) var permissions: [Integration: PermissionState] = [:]
    private(set) var serviceProblem: String?
    /// Incremented when something asks for Settings (a second launch, or an assistant).
    private(set) var settingsRequests = 0

    let names = IPCServiceNames.fromBundleIdentifier(Bundle.main.bundleIdentifier)
    let live = LiveServices(appVersion: AppModel.version)
    @ObservationIgnored private let grantStore: GrantStore
    @ObservationIgnored private var server: IPCServer?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    init() {
        grantStore = GrantStore(persistence: UserDefaultsGrantPersistence(defaults: .standard))
        grants = grantStore.grants
        start()
    }

    var helperPath: String {
        Bundle.main.bundleURL.appending(path: "Contents/MacOS/macbridge-mcp").path
    }

    // MARK: Startup

    private func start() {
        let runner = ToolRunner(
            registry: ToolRegistry(live.tools),
            grantStore: grantStore,
            idempotency: IdempotencyStore(persistence: FileIdempotencyPersistence(fileURL: Self.supportDirectory.appending(path: "idempotency.json")))
        )
        let server = IPCServer(
            handler: ToolHost(runner: runner, version: Self.version) { [weak self] in await self?.requestSettings() },
            policy: .sameTeam(names)
        )
        do {
            // Only the copy launchd started can check in for the Mach service.
            try server.start(.machService(names.machService))
            self.server = server
        } catch {
            // Opened from Finder: make sure the agent is registered, then hand off to it.
            Task { await LaunchAgent.handOff(names: names, model: self) }
            return
        }
        LaunchAgent.registerIfNeeded(names: names, model: self)
        observe(server)
        Task { await refreshPermissions() }
    }

    private func observe(_ server: IPCServer) {
        tasks.append(Task { [weak self] in
            for await sessions in server.sessionChanges() { self?.sessions = sessions }
        })
        tasks.append(Task { [weak self, grantStore] in
            for await grants in grantStore.changes() {
                self?.grants = grants
                server.broadcastToolsChanged()
            }
        })
    }

    static var supportDirectory: URL {
        let url = URL.applicationSupportDirectory.appending(path: "MacBridgeMCP", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Settings

    func requestSettings() {
        settingsRequests += 1
        NSApp.activate()
    }

    func reportServiceProblem(_ message: String?) {
        serviceProblem = message
    }

    func update(_ integration: Integration, _ change: (inout IntegrationGrant) -> Void) {
        grantStore.update(integration, change)
        grants = grantStore.grants
    }

    /// Turns an integration on or off, asking macOS for permission the first time.
    func setEnabled(_ integration: Integration, _ enabled: Bool) async {
        update(integration) { $0.enabled = enabled }
        guard enabled, let service = live.service(for: integration) else { return }
        permissions[integration] = await service.requestPermission()
    }

    func refreshPermissions() async {
        for service in live.services {
            permissions[service.integration] = await service.permission()
        }
    }

    func openPrivacySettings(for integration: Integration) {
        guard let url = live.service(for: integration)?.privacySettingsURL else { return }
        NSWorkspace.shared.open(url)
    }
}
