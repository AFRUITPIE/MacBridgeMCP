import MacBridgeCore
import MacBridgeIPC
import SwiftUI

/// The status item's icon. Also opens Settings when something asks for it, since it's
/// the one view that's always alive.
struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(systemName: model.serviceProblem == nil ? "point.3.connected.trianglepath.dotted" : "exclamationmark.triangle")
            .accessibilityLabel("MacBridgeMCP")
            .accessibilityValue(model.serviceProblem ?? "")
            // Also runs when the label first appears, so a request that arrived during
            // launch (a hand-off from a second copy) isn't lost.
            .task(id: model.settingsRequests) {
                if model.settingsRequests > 0 { openSettings() }
            }
    }
}

/// The status item's menu: what's connected and what's shared.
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

        Section("Shared") {
            let enabled = Integration.allCases.filter { model.grants[$0].enabled }
            if enabled.isEmpty {
                Text("Nothing Shared")
            } else {
                ForEach(enabled) { integration in
                    Label(integration.displayName, systemImage: integration.symbolName)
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
