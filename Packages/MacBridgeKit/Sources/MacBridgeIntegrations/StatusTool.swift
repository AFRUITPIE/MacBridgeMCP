public import MacBridgeCore

/// `macbridge_status`: what the user shared and what's blocking each integration.
public struct StatusTool: Sendable {
    public let services: [any IntegrationService]
    public let appVersion: String

    public init(services: [any IntegrationService], appVersion: String) {
        self.services = services
        self.appVersion = appVersion
    }

    struct Entry: Encodable {
        var id: String
        var name: String
        var enabled: Bool
        var permission: PermissionState?
        var canWrite: Bool
        var canDelete: Bool
        var sharedCount: Int?
        var staleSelections: Int?
        var issues: [IssueJSON]
    }

    struct IssueJSON: Encodable {
        var message: String
        var remedy: String
    }

    struct Output: Encodable {
        var integrations: [Entry]
        var appVersion: String
    }

    public var definition: ToolDefinition {
        ToolDefinition(
            "macbridge_status",
            title: "MacBridge status",
            description: "Reports which Apple integrations the user shared through MacBridgeMCP, whether each allows changes and deleting, and problems the user can fix. Call this if a tool you expect is missing or failing.",
            integration: nil,
            access: .read,
            input: NoInput.self
        ) { _, context in
            var entries: [Entry] = []
            for service in services {
                entries.append(await entry(for: service, grant: context.grants[service.integration]))
            }
            entries.sort { order($0.id) < order($1.id) }
            let enabled = entries.filter(\.enabled).count
            return try .encoding(Output(integrations: entries, appVersion: appVersion), summary: "\(plural(enabled, "integration")) turned on.")
        }
    }

    private func order(_ id: String) -> Int {
        Integration.allCases.firstIndex { $0.rawValue == id } ?? .max
    }

    private func entry(for service: any IntegrationService, grant: IntegrationGrant) async -> Entry {
        let integration = service.integration
        let name = integration.displayName
        var entry = Entry(
            id: integration.rawValue, name: name, enabled: grant.enabled, permission: nil,
            canWrite: grant.canWrite, canDelete: grant.canDelete, sharedCount: nil, staleSelections: nil, issues: []
        )
        guard grant.enabled else {
            entry.issues.append(IssueJSON(message: "\(name) is turned off.", remedy: "Ask the user to turn on \(name) in MacBridgeMCP Settings."))
            return entry
        }

        let permission = await service.permission()
        entry.permission = permission
        if permission != .appNotRunning, !permission.isUsable {
            let error = permission.error(for: integration)
            entry.issues.append(IssueJSON(message: error.message, remedy: error.remedy ?? "Ask the user to check MacBridgeMCP Settings."))
            return entry
        }

        if integration.usesResourceSelection {
            entry.sharedCount = grant.selected.count
            if grant.selected.isEmpty {
                entry.issues.append(IssueJSON(
                    message: "\(name) is on, but no \(integration.resourceNoun) are shared.",
                    remedy: "Ask the user to choose \(integration.resourceNoun) in MacBridgeMCP Settings › \(name)."
                ))
            } else if permission.isUsable, let resources = try? await service.resources() {
                // Only checked when it won't launch an app; Mail and Notes report appNotRunning.
                let stale = grant.selected.subtracting(resources.map(\.id)).count
                if stale > 0 {
                    entry.staleSelections = stale
                    entry.issues.append(IssueJSON(
                        message: stale == 1 ? "1 shared item no longer exists." : "\(stale) shared items no longer exist.",
                        remedy: "Ask the user to review \(name) in MacBridgeMCP Settings."
                    ))
                }
            }
        }
        entry.issues += await service.additionalIssues().map { IssueJSON(message: $0.message, remedy: $0.remedy) }
        return entry
    }
}
