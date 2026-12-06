import MacBridgeCore
import MacBridgeIntegrations
import MacBridgeLive
import SwiftUI

/// Checkboxes for the calendars, lists, folders, mailboxes, albums or conversations to share.
struct ResourcePicker: View {
    let model: AppModel
    let integration: Integration
    let footer: String
    @State private var resources: [ShareableResource]?
    @State private var error: String?

    var body: some View {
        Group {
            if let resources, !resources.isEmpty {
                let groups = groups(resources)
                ForEach(groups, id: \.0) { group, items in
                    Section {
                        ForEach(items) { resource in
                            row(resource, depth: depth(of: resource, in: resources))
                        }
                    } header: {
                        Text(group)
                    } footer: {
                        if group == groups.last?.0 { Text(footer) }
                    }
                }
            } else {
                Section("Shared \(integration.resourceNoun.capitalized)") {
                    if resources != nil {
                        Text("Nothing to share.").foregroundStyle(.secondary)
                    } else if let error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .task(id: model.grants[integration].enabled) { await load() }
    }

    private func row(_ resource: ShareableResource, depth: Int) -> some View {
        Toggle(isOn: Binding(
            get: { model.grants[integration].selected.contains(resource.id) },
            set: { on in model.update(integration) { if on { $0.selected.insert(resource.id) } else { $0.selected.remove(resource.id) } } }
        )) {
            HStack {
                Text(resource.title)
                if resource.isReadOnly {
                    Text("Read only").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let detail = resource.detail { Text(detail) }
        }
        .toggleStyle(.checkbox)
        .padding(.leading, CGFloat(depth) * 16)
    }

    private func load() async {
        guard let service = model.live.service(for: integration) else { return }
        do {
            resources = try await service.resources()
            error = nil
        } catch let toolError as ToolError {
            error = toolError.remedy.map { "\(toolError.message) \($0)" } ?? toolError.message
        } catch {
            self.error = String(localized: "Couldn't load \(integration.resourceNoun): \(error.localizedDescription)")
        }
    }

    private func groups(_ resources: [ShareableResource]) -> [(String, [ShareableResource])] {
        var order: [String] = []
        var byGroup: [String: [ShareableResource]] = [:]
        for resource in resources {
            if byGroup[resource.group] == nil { order.append(resource.group) }
            byGroup[resource.group, default: []].append(resource)
        }
        return order.map { ($0, byGroup[$0] ?? []) }
    }

    private func depth(of resource: ShareableResource, in resources: [ShareableResource]) -> Int {
        let byID = Dictionary(resources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var depth = 0
        var parent = resource.parentID
        while let id = parent, depth < 10 {
            depth += 1
            parent = byID[id]?.parentID
        }
        return depth
    }
}
