import ServiceManagement
import SwiftUI

@main
struct MacBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent()
                .environment(model)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

/// The menu bar icon is always alive, so it also listens for requests to open Settings
/// (from a reopen event or a second copy of the app handing off).
private struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let hasProblem = model.serviceProblem != nil
        Image(systemName: hasProblem ? "exclamationmark.triangle" : "point.3.connected.trianglepath.dotted")
            .accessibilityLabel(hasProblem ? "MacBridgeMCP — Attention Required" : "MacBridgeMCP")
            .onReceive(NotificationCenter.default.publisher(for: AppUI.openSettingsNotification)) { _ in
                NSApp.activate()
                openSettings()
            }
            .onChange(of: model.shouldShowSettingsOnLaunch, initial: true) { _, shouldShow in
                guard shouldShow else { return }
                model.shouldShowSettingsOnLaunch = false
                Task { @MainActor in
                    await Task.yield()
                    AppUI.requestSettings()
                }
            }
    }
}

private struct MenuContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if let problem = model.serviceProblem {
            Text(problem)
            if model.loginItemNeedsApproval {
                Button("Allow in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            Divider()
        }

        let count = model.sessions.count
        if count == 0 {
            Text("No assistants connected")
        } else {
            Section("^[\(count) assistant session](inflect: true) connected") {
                ForEach(model.sessions) { session in
                    Text(session.clientName)
                }
            }
        }

        Divider()
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")
        Button("Quit MacBridgeMCP") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

enum AppUI {
    static let openSettingsNotification = Notification.Name("MacBridgeOpenSettings")

    static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
            || NSClassFromString("XCTestCase") != nil
    }

    static func requestSettings() {
        NotificationCenter.default.post(name: openSettingsNotification, object: nil)
    }

    @MainActor static func settingsDidOpen() {
        guard !isRunningTests else { return }
        NSApp.setActivationPolicy(.regular)
        bringSettingsToFront()
    }

    @MainActor static func settingsDidClose() {
        guard !isRunningTests else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    /// Re-activates the app and raises the Settings window, e.g. after a macOS
    /// permission prompt took focus.
    @MainActor static func bringSettingsToFront() {
        guard !isRunningTests else { return }
        NSApp.activate()
        for window in NSApp.windows where window.isVisible && window.canBecomeKey {
            window.makeKeyAndOrderFront(nil)
        }
    }
}
