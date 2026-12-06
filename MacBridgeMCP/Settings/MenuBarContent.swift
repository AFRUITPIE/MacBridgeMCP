import MacBridgeCore
import MacBridgeIPC
import SwiftUI

/// The status item's icon. Also opens Settings when something asks for it, since it's
/// the one view that's always alive.
struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: model.serviceProblem == nil ? "point.3.connected.trianglepath.dotted" : "exclamationmark.triangle")
            .accessibilityLabel("MacBridgeMCP")
            .accessibilityValue(model.serviceProblem ?? "")
            // Also runs when the label first appears, so a request that arrived during
            // launch (a hand-off from a second copy) isn't lost.
            .task(id: model.settingsRequests) {
                if model.settingsRequests > 0 { openWindow(id: SettingsView.windowID) }
            }
    }
}

/// The status item's menu: what's connected, Settings and Quit.
struct MenuBarContent: View {
    let model: AppModel

    var body: some View {
        if let problem = model.serviceProblem {
            Text(problem)
            Divider()
        }

        Section("Connected") {
            if model.sessions.isEmpty {
                Text("No Assistants Connected")
            } else {
                ForEach(model.sessions) { session in
                    Text(session.client.name)
                }
            }
        }

        Divider()
        // SettingsLink doesn't activate an agent app, so Settings could open behind other windows.
        Button("Settings…") { model.requestSettings() }
            .keyboardShortcut(",")
        Divider()
        Button("Quit MacBridgeMCP") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
