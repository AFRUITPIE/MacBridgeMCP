import MacBridgeCore
import SwiftUI

/// Settings: a sidebar with one pane per integration, then Connect.
struct SettingsView: View {
    let model: AppModel
    /// The HIG asks Settings to reopen on the pane the user last viewed.
    @AppStorage("settingsPane") private var pane = Integration.calendar.rawValue

    var body: some View {
        TabView(selection: $pane) {
            TabSection("Sharing") {
                ForEach(Integration.allCases) { integration in
                    Tab(integration.displayName, systemImage: integration.symbolName, value: integration.rawValue) {
                        IntegrationSettingsView(model: model, integration: integration)
                            .navigationTitle(integration.displayName)
                    }
                }
            }
            TabSection("Assistants") {
                Tab("Connect", systemImage: "link", value: "connect") {
                    ConnectView(model: model)
                        .navigationTitle("Connect")
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .frame(minWidth: 760, maxWidth: 760, minHeight: 520)
        .task { await model.refreshPermissions() }
    }
}
