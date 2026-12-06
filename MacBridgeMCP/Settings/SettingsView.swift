import MacBridgeCore
import SwiftUI

/// Settings: a fixed sidebar with one pane per integration, then Connect.
struct SettingsView: View {
    let model: AppModel
    /// The HIG asks Settings to reopen on the pane the user last viewed.
    @AppStorage("settingsPane") private var pane = Integration.calendar.rawValue

    var body: some View {
        // A fixed sidebar: a sidebar-style list beside the pane, with no split view to
        // resize or collapse.
        HStack(spacing: 0) {
            List(selection: Binding($pane)) {
                Section("Sharing") {
                    ForEach(Integration.allCases) { integration in
                        Label(integration.displayName, systemImage: integration.symbolName)
                            .tag(integration.rawValue)
                    }
                }
                Section("Assistants") {
                    Label("Connect", systemImage: "link")
                        .tag("connect")
                }
            }
            .listStyle(.sidebar)
            .frame(width: 200)

            Divider()
                .ignoresSafeArea()

            Group {
                if let integration = Integration(rawValue: pane) {
                    IntegrationSettingsView(model: model, integration: integration)
                        .id(integration)
                        .navigationTitle(integration.displayName)
                } else {
                    ConnectView(model: model)
                        .navigationTitle("Connect")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(width: 760)
        .frame(minHeight: 520)
        // The sidebar shows which pane is open, so the title bar needs no title or
        // background (Apple's Destination Video sample does the same).
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .task { await model.refreshPermissions() }
    }
}

#Preview {
    var grants = Grants()
    grants[.calendar] = IntegrationGrant(enabled: true, writesEnabled: true)
    return SettingsView(model: AppModel(previewGrants: grants))
}
