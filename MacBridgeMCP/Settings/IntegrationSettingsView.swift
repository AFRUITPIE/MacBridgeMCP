import MacBridgeCore
import MacBridgeIntegrations
import SwiftUI

/// One integration: on/off, macOS permission, what's shared, and what assistants may change.
struct IntegrationSettingsView: View {
    @Bindable var model: AppModel
    let integration: Integration

    private var grant: IntegrationGrant { model.grants[integration] }
    private var permission: PermissionState? { model.permissions[integration] }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.grants[integration].enabled) {
                    Text("Share \(integration.displayName)")
                    if let note { Text(note) }
                }
                if grant.enabled, let permission {
                    PermissionRow(state: permission) { model.openPrivacySettings(for: integration) }
                }
            }

            if grant.enabled {
                if integration.supportsWrites || integration == .photos {
                    accessSection
                }
                if integration.usesResourceSelection {
                    ResourcePicker(model: model, integration: integration, title: resourcesTitle, footer: selectionFooter)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: grant.enabled) { _, enabled in
            if enabled { Task { await model.requestPermission(integration) } }
        }
    }

    @ViewBuilder private var accessSection: some View {
        Section("Access") {
            if integration.supportsWrites {
                Toggle("Allow changes", isOn: $model.grants[integration].writesEnabled)
                if integration.supportsDeletions {
                    Toggle(isOn: $model.grants[integration].deletionsEnabled) {
                        Text("Allow deleting")
                        if integration == .photos {
                            Text("Deleted photos go to Recently Deleted, and Photos asks you to confirm.")
                        }
                    }
                    .disabled(!grant.writesEnabled)
                }
            }
            if integration == .photos {
                Toggle("Include photo locations", isOn: $model.grants[integration].includesLocation)
            }
        }
    }

    /// Only what the controls below don't already say.
    private var note: LocalizedStringKey? {
        switch integration {
        case .reminders: "Lists an assistant creates are shared too."
        case .music: "Your library and Apple Music search."
        case .notes: "Locked notes stay private."
        case .mail: "Read only."
        case .messages: "Read only. Needs Full Disk Access."
        case .calendar, .contacts, .photos: nil
        }
    }

    private var resourcesTitle: LocalizedStringKey {
        switch integration {
        case .calendar: "Calendars"
        case .reminders: "Lists"
        case .contacts: "Accounts"
        case .notes: "Folders"
        case .mail: "Mailboxes"
        case .photos: "Photos"
        case .messages: "Conversations"
        case .music: "Items"
        }
    }

    private var selectionFooter: LocalizedStringKey? {
        switch integration {
        case .notes: "Folders added later inside a shared folder are shared too."
        case .mail: "Mailboxes added later inside a shared mailbox are shared too."
        case .messages: "With All Conversations on, new conversations are shared too."
        default: nil
        }
    }
}

/// The macOS permission state, with a way to fix it.
struct PermissionRow: View {
    let state: PermissionState
    let openSettings: () -> Void

    private var needsFix: Bool { !state.isUsable && state != .appNotRunning && state != .unavailable }

    var body: some View {
        LabeledContent("macOS Permission") {
            Label(state.label, systemImage: state.isUsable ? "checkmark.circle.fill" : state == .appNotRunning ? "clock" : "exclamationmark.triangle.fill")
                .foregroundStyle(state.isUsable ? .green : state == .appNotRunning ? .secondary : .orange)
        }
        if needsFix {
            Button("Open System Settings", action: openSettings)
        }
    }
}
