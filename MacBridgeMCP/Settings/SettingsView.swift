import MacBridgeCore
import SwiftUI

/// Settings: what to share with assistants, and how to connect them.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("Sharing", systemImage: "square.and.arrow.up.on.square") {
                SharingView(model: model)
            }
            Tab("Connect", systemImage: "link") {
                ConnectView(model: model)
            }
        }
        .frame(minWidth: 720, minHeight: 500)
        .task { await model.refreshPermissions() }
    }
}

/// A sidebar of integrations and the selected one's settings.
struct SharingView: View {
    let model: AppModel
    @State private var selection: Integration? = .calendar

    var body: some View {
        NavigationSplitView {
            List(Integration.allCases, selection: $selection) { integration in
                Label {
                    HStack {
                        Text(integration.displayName)
                        Spacer()
                        if model.grants[integration].enabled {
                            Text("On")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: integration.symbolName)
                }
                .tag(integration)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            if let selection {
                IntegrationSettingsView(model: model, integration: selection)
                    .id(selection)
            } else {
                ContentUnavailableView("Choose an Integration", systemImage: "sidebar.left")
            }
        }
    }
}
