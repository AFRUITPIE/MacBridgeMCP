import MacBridgeCore
import MacBridgeIntegrations
import SwiftUI

/// One integration: on/off, macOS permission, what's shared, and what assistants may change.
struct IntegrationSettingsView: View {
    let model: AppModel
    let integration: Integration

    private var grant: IntegrationGrant { model.grants[integration] }
    private var permission: PermissionState? { model.permissions[integration] }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { grant.enabled }, set: { value in Task { await model.setEnabled(integration, value) } })) {
                    Text("Share \(integration.displayName) with assistants")
                    Text(summary)
                }
                if grant.enabled, let permission {
                    PermissionRow(state: permission) { model.openPrivacySettings(for: integration) }
                }
            }

            if grant.enabled {
                if integration.usesResourceSelection {
                    Section {
                        ResourcePicker(model: model, integration: integration)
                    } header: {
                        Text("Shared \(integration.resourceNoun.capitalized)")
                    } footer: {
                        Text(selectionFooter)
                    }
                }
                accessSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle(integration.displayName)
    }

    @ViewBuilder private var accessSection: some View {
        Section {
            if integration.supportsWrites {
                Toggle(isOn: binding(\.writesEnabled)) {
                    Text("Allow changes")
                    Text("Assistants can create and edit items in what you share.")
                }
                if integration.supportsDeletions {
                    Toggle(isOn: binding(\.deletionsEnabled)) {
                        Text("Allow deleting")
                        Text("Assistants can delete items. Deleted photos go to Recently Deleted, and Photos asks you to confirm.")
                    }
                    .disabled(!grant.writesEnabled)
                }
            } else {
                LabeledContent("Access", value: String(localized: "Read only"))
            }
            if integration == .photos {
                Toggle(isOn: Binding(
                    get: { grant.options.contains(.includeLocation) },
                    set: { on in model.update(.photos) { if on { $0.options.insert(.includeLocation) } else { $0.options.remove(.includeLocation) } } }
                )) {
                    Text("Include photo locations")
                    Text("Assistants see where photos were taken, to about 100 meters.")
                }
            }
        } header: {
            Text("Access")
        }
    }

    private func binding(_ keyPath: WritableKeyPath<IntegrationGrant, Bool>) -> Binding<Bool> {
        Binding(get: { grant[keyPath: keyPath] }, set: { value in model.update(integration) { $0[keyPath: keyPath] = value } })
    }

    private var summary: String {
        switch integration {
        case .calendar: String(localized: "Events in the calendars you choose.")
        case .reminders: String(localized: "Reminders in the lists you choose. Lists assistants create are shared automatically.")
        case .contacts: String(localized: "Contacts in the accounts you choose.")
        case .music: String(localized: "Search Apple Music and your library; with changes allowed, add music and build playlists.")
        case .notes: String(localized: "Notes in the accounts and folders you choose. Locked notes stay private.")
        case .mail: String(localized: "Messages in the mailboxes you choose. Always read-only.")
        case .photos: String(localized: "Photos in the albums you choose, or your whole library.")
        case .messages: String(localized: "iMessage conversations you choose. Always read-only. Needs Full Disk Access.")
        }
    }

    private var selectionFooter: String {
        switch integration {
        case .notes, .mail: String(localized: "Sharing a folder or account also shares everything inside it, including items added later.")
        default: String(localized: "Assistants can't see anything you don't select.")
        }
    }
}

/// The macOS permission state, with a way to fix it.
struct PermissionRow: View {
    let state: PermissionState
    let openSettings: () -> Void

    var body: some View {
        LabeledContent("macOS Permission") {
            HStack {
                Image(systemName: state.isUsable ? "checkmark.circle.fill" : state == .appNotRunning ? "clock" : "exclamationmark.triangle.fill")
                    .foregroundStyle(state.isUsable ? .green : state == .appNotRunning ? .secondary : .orange)
                Text(state.label)
                if !state.isUsable, state != .appNotRunning, state != .unavailable {
                    Button("Open System Settings…", action: openSettings)
                }
            }
        }
    }
}
