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

        Settings {
            SettingsView(model: delegate.model)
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
