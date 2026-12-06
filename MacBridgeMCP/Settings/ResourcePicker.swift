import MacBridgeCore
import MacBridgeIntegrations
import MacBridgeLive
import SwiftUI

/// Checkboxes for the calendars, lists, folders, mailboxes, albums or conversations to share.
/// Each account is a section; folders and mailboxes are indented under their parent.
struct ResourcePicker: View {
    @Bindable var model: AppModel
    let integration: Integration
    let title: LocalizedStringKey
    let footer: LocalizedStringKey?
    @State private var groups: [ResourceGroup]?
    @State private var error: String?

    var body: some View {
        Group {
            if let groups, !groups.isEmpty {
                // The title is the top-level heading, like "Access"; account names sit
                // below it as smaller subheadings.
                ForEach(groups) { group in
                    Section {
                        ForEach(group.rows) { row in
                            self.row(row)
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 12) {
                            if group.id == groups.first?.id { Text(title) }
                            if !group.name.isEmpty {
                                Text(group.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } footer: {
                        if group.id == groups.last?.id, let footer { Text(footer) }
                    }
                }
            } else {
                Section(title) {
                    if groups != nil {
                        Text("Nothing to share.").foregroundStyle(.secondary)
                    } else if let error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        // Reload once macOS permission changes, such as right after the user grants it.
        .task(id: model.permissions[integration]) { await load() }
    }

    private func row(_ row: ResourceGroup.Row) -> some View {
        let selected = model.grants[integration].selected
        // Sharing a folder shares everything inside it, so its subfolders show as checked.
        let coveredByParent = row.ancestors.contains { selected.contains($0) }
        return Toggle(isOn: coveredByParent ? .constant(true) : $model.grants[integration].selected[contains: row.resource.id]) {
            Text(row.resource.title)
            if let subtitle = subtitle(row.resource) { Text(subtitle) }
        }
        // The HIG prefers checkboxes for choosing items from a list.
        .toggleStyle(.checkbox)
        .disabled(coveredByParent)
        .padding(.leading, CGFloat(row.ancestors.count) * 20)
    }

    private func subtitle(_ resource: ShareableResource) -> String? {
        let readOnly = resource.isReadOnly ? String(localized: "Read only") : nil
        let parts = [resource.detail, readOnly].compactMap(\.self)
        return parts.isEmpty ? nil : parts.formatted(.list(type: .and, width: .narrow))
    }

    private func load() async {
        guard let service = model.live.service(for: integration) else { return }
        do {
            groups = ResourceGroup.build(try await service.resources())
            error = nil
        } catch let toolError as ToolError {
            error = toolError.remedy.map { "\(toolError.message) \($0)" } ?? toolError.message
        } catch {
            self.error = String(localized: "Couldn't load your \(integration.resourceNoun).")
        }
    }
}

/// Resources under one account, in outline order.
struct ResourceGroup: Identifiable {
    struct Row: Identifiable {
        var resource: ShareableResource
        /// Parent IDs, nearest first.
        var ancestors: [String]
        var id: String { resource.id }
    }

    var name: String
    var rows: [Row]
    var id: String { name }

    static func build(_ resources: [ShareableResource]) -> [ResourceGroup] {
        let ids = Set(resources.map(\.id))
        var children: [String: [ShareableResource]] = [:]
        for resource in resources {
            if let parent = resource.parentID, ids.contains(parent) {
                children[parent, default: []].append(resource)
            }
        }
        var order: [String] = []
        var rowsByGroup: [String: [Row]] = [:]
        func visit(_ resource: ShareableResource, ancestors: [String]) {
            rowsByGroup[resource.group, default: []].append(Row(resource: resource, ancestors: ancestors))
            guard ancestors.count < 10 else { return }
            for child in children[resource.id] ?? [] {
                visit(child, ancestors: [resource.id] + ancestors)
            }
        }
        for resource in resources where resource.parentID.map({ !ids.contains($0) }) ?? true {
            if rowsByGroup[resource.group] == nil { order.append(resource.group) }
            visit(resource, ancestors: [])
        }
        return order.map { ResourceGroup(name: $0, rows: rowsByGroup[$0] ?? []) }
    }
}

extension Set {
    /// Membership as a settable Boolean, so a checkbox can bind to it.
    subscript(contains element: Element) -> Bool {
        get { contains(element) }
        set { if newValue { insert(element) } else { remove(element) } }
    }
}
