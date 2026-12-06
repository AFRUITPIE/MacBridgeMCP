import SwiftUI

/// A menu bar app: the menu shows status, and Settings is where the user decides
/// what assistants may see. launchd starts it on demand for `macbridge-mcp`.
@main
struct MacBridgeApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}
