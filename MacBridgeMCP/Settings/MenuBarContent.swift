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
            .onChange(of: model.settingsRequests) { openSettings() }
    }
}

/// The menu bar window: what's connected and what's shared.
struct MenuBarContent: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = model.serviceProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                if model.sessions.isEmpty {
                    Text("No assistants connected")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.sessions) { session in
                        Label(session.client.name, systemImage: "bubble.left.and.text.bubble.right")
                    }
                }
            } header: {
                Text("Connected").font(.headline)
            }

            Divider()

            Section {
                let enabled = Integration.allCases.filter { model.grants[$0].enabled }
                if enabled.isEmpty {
                    Text("Nothing shared yet").foregroundStyle(.secondary)
                } else {
                    ForEach(enabled) { integration in
                        Label(integration.displayName, systemImage: integration.symbolName)
                    }
                }
            } header: {
                Text("Shared").font(.headline)
            }

            Divider()

            HStack {
                SettingsLink { Text("Settings…") }
                    .keyboardShortcut(",")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding()
        .frame(width: 280)
    }
}
