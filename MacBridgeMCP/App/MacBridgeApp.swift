import AppKit
import SwiftUI

/// MacBridgeMCP: a Dock and menu bar app. The menu shows status, and Settings is where
/// the user decides what assistants may see. launchd starts it on demand for `macbridge-mcp`.
@main
struct MacBridgeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(model: delegate.model)
        } label: {
            MenuBarLabel(model: delegate.model)
        }

        // A regular window rather than the Settings scene, which gives the sidebar the
        // standard toolbar and keeps its width fixed.
        Window("MacBridgeMCP Settings", id: SettingsView.windowID) {
            SettingsView(model: delegate.model)
        }
        .windowResizability(.contentSize)
        // launchd starts the app for assistants; don't open a window then.
        .defaultLaunchBehavior(.suppressed)
        .commands { SettingsCommand() }
    }
}

/// App menu › Settings… (⌘,) opens the Settings window.
struct SettingsCommand: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: SettingsView.windowID) }
                .keyboardShortcut(",")
        }
    }
}

/// Owns the model so AppKit events, like clicking the Dock icon, can reach it.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    /// Clicking the Dock icon (or opening the app again) shows Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { model.requestSettings() }
        return true
    }
}
