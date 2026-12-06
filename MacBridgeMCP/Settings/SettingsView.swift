import MacBridgeCore
import SwiftUI

/// The standard Settings window: one toolbar tab per integration, then Connect.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            ForEach(Integration.allCases) { integration in
                Tab(integration.displayName, systemImage: integration.symbolName) {
                    IntegrationSettingsView(model: model, integration: integration)
                }
            }
            Tab("Connect", systemImage: "link") {
                ConnectView(model: model)
            }
        }
        .frame(width: 640, height: 560)
        .task { await model.refreshPermissions() }
    }
}
