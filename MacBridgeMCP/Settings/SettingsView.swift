import MacBridgeCore
import SwiftUI

/// Settings: a sidebar with one pane per integration, then Connect.
struct SettingsView: View {
    static let windowID = "settings"

    let model: AppModel
    /// The HIG asks Settings to reopen on the pane the user last viewed.
    @AppStorage("settingsPane") private var pane = Integration.calendar.rawValue

    var body: some View {
        // Every column always shows and there's no toggle, so the sidebar can't collapse.
        NavigationSplitView(columnVisibility: .constant(.all)) {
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
            .navigationSplitViewColumnWidth(min: 200, ideal: 200, max: 200)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            if let integration = Integration(rawValue: pane) {
                IntegrationSettingsView(model: model, integration: integration)
                    .id(integration)
                    .navigationTitle(integration.displayName)
            } else {
                ConnectView(model: model)
                    .navigationTitle("Connect")
            }
        }
        .frame(width: 760)
        .frame(minHeight: 520)
        .task { await model.refreshPermissions() }
    }
}

#Preview {
    var grants = Grants()
    grants[.calendar] = IntegrationGrant(enabled: true, writesEnabled: true)
    return SettingsView(model: AppModel(previewGrants: grants))
}
