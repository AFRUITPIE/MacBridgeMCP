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
                    Text("Share \(integration.displayName) with assistants")
                    Text(summary)
                }
                if grant.enabled, let permission {
                    PermissionRow(state: permission) { model.openPrivacySettings(for: integration) }
                }
            }

            if grant.enabled {
                accessSection
                if integration.usesResourceSelection {
                    ResourcePicker(model: model, integration: integration, title: sharedTitle, footer: selectionFooter)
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
                Toggle(isOn: $model.grants[integration].writesEnabled) {
                    Text("Allow changes")
                    Text("Assistants can create and edit items in what you share.")
                }
                if integration.supportsDeletions {
                    Toggle(isOn: $model.grants[integration].deletionsEnabled) {
                        Text("Allow deleting")
                        Text(integration == .photos
                             ? "Assistants can delete photos and albums. Deleted photos go to Recently Deleted, and Photos asks you to confirm."
                             : "Assistants can delete items in what you share.")
                    }
                    .disabled(!grant.writesEnabled)
                }
            } else {
                LabeledContent("Assistants can") { Text("Read only") }
            }
            if integration == .photos {
                Toggle(isOn: $model.grants[integration].includesLocation) {
                    Text("Include photo locations")
                    Text("Assistants see where photos were taken, to about 100 meters.")
                }
            }
        }
    }

    private var summary: LocalizedStringKey {
        switch integration {
        case .calendar: "Events in the calendars you choose."
        case .reminders: "Reminders in the lists you choose. Lists assistants create are shared automatically."
        case .contacts: "Contacts in the accounts you choose."
        case .music: "Search Apple Music and your library; with changes allowed, add music and build playlists."
        case .notes: "Notes in the accounts and folders you choose. Locked notes stay private."
        case .mail: "Messages in the mailboxes you choose. Always read-only."
        case .photos: "Photos in the albums you choose, or your whole library."
        case .messages: "iMessage conversations you choose. Always read-only. Needs Full Disk Access."
        }
    }

    private var sharedTitle: LocalizedStringKey {
        switch integration {
        case .calendar: "Shared Calendars"
        case .reminders: "Shared Lists"
        case .contacts: "Shared Accounts"
        case .notes: "Shared Folders"
        case .mail: "Shared Mailboxes"
        case .photos: "Shared Albums"
        case .messages: "Shared Conversations"
        case .music: "Shared Items"
        }
    }

    private var selectionFooter: LocalizedStringKey {
        switch integration {
        case .notes, .mail: "Sharing a folder or account also shares everything inside it, including items added later."
        default: "Assistants can't see anything you don't select."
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
