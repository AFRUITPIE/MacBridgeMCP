import MacBridgeCore
import MacBridgeIntegrations
import MacBridgeLive
import SwiftUI

/// Checkboxes for the calendars, lists, folders, mailboxes, albums or conversations to share.
/// Each account is a section; folders and mailboxes nest in an outline.
struct ResourcePicker: View {
    @Bindable var model: AppModel
    let integration: Integration
    let title: LocalizedStringKey
    let footer: LocalizedStringKey
    @State private var groups: [ResourceGroup]?
    @State private var error: String?

    var body: some View {
        Group {
            if let groups, !groups.isEmpty {
                ForEach(groups) { group in
                    Section {
                        OutlineGroup(group.nodes, children: \.children) { node in
                            row(node.resource)
                        }
                    } header: {
                        Text(group.name)
                    } footer: {
                        if group.id == groups.last?.id { Text(footer) }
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

    private func row(_ resource: ShareableResource) -> some View {
        Toggle(isOn: $model.grants[integration].selected[contains: resource.id]) {
            Text(resource.title)
            if let subtitle = subtitle(resource) { Text(subtitle) }
        }
        // The HIG prefers checkboxes for choosing items from a list.
        .toggleStyle(.checkbox)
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
            self.error = String(localized: "Couldn't load \(integration.resourceNoun): \(error.localizedDescription)")
        }
    }
}

/// Resources under one account, as a tree.
struct ResourceGroup: Identifiable {
    struct Node: Identifiable {
        var resource: ShareableResource
        var children: [Node]?
        var id: String { resource.id }
    }

    var name: String
    var nodes: [Node]
    var id: String { name }

    static func build(_ resources: [ShareableResource]) -> [ResourceGroup] {
        let ids = Set(resources.map(\.id))
        var childrenByParent: [String: [ShareableResource]] = [:]
        for resource in resources {
            if let parent = resource.parentID, ids.contains(parent) {
                childrenByParent[parent, default: []].append(resource)
            }
        }
        func node(_ resource: ShareableResource, depth: Int) -> Node {
            let children = depth < 10 ? childrenByParent[resource.id]?.map { node($0, depth: depth + 1) } : nil
            return Node(resource: resource, children: children)
        }
        var order: [String] = []
        var roots: [String: [Node]] = [:]
        for resource in resources where resource.parentID.map({ !ids.contains($0) }) ?? true {
            if roots[resource.group] == nil { order.append(resource.group) }
            roots[resource.group, default: []].append(node(resource, depth: 0))
        }
        return order.map { ResourceGroup(name: $0, nodes: roots[$0] ?? []) }
    }
}

extension Set {
    /// Membership as a settable Boolean, so a checkbox can bind to it.
    subscript(contains element: Element) -> Bool {
        get { contains(element) }
        set { if newValue { insert(element) } else { remove(element) } }
    }
}
