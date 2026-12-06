import Foundation

enum ToolCatalog {
    static func registerAll() {
        ToolRegistry.shared.register([StatusTool.spec()])
        Providers.register(CalendarProvider.shared)
        Providers.register(RemindersProvider.shared)
        Providers.register(ContactsProvider.shared)
        Providers.register(MusicProvider.shared)
        Providers.register(NotesProvider.shared)
        Providers.register(MailProvider.shared)
        Providers.register(PhotosProvider.shared)
        Providers.register(MessagesProvider.shared)
    }
}

enum StatusTool {
    static func spec(
        providers: @escaping @Sendable () -> [Integration: any IntegrationProvider] = { Providers.all },
        sessionCount: @escaping @Sendable () -> Int = { XPCServer.shared.activeSessions.count }
    ) -> ToolSpec {
        ToolSpec(
            name: "macbridge_status",
            integration: nil,
            access: .read,
            title: "MacBridge status",
            description: "Reports which Apple integrations the user has shared through MacBridgeMCP, the effective read/write access for each, and permission problems the user can fix. Call this first if a tool you expect is missing or failing.",
            input: Schema.object([:]),
            output: Schema.output([
                "integrations": ["type": "array", "items": Schema.anyObject],
                "connected_sessions": ["type": "integer"],
                "app_version": ["type": "string"],
                "note": ["type": "string"],
            ], required: ["integrations"]),
            handler: { _, ctx in
                try await run(context: ctx, providers: providers(), sessionCount: sessionCount())
            }
        )
    }

    static func run(
        context: ToolContext = ToolContext(),
        providers: [Integration: any IntegrationProvider] = Providers.all,
        sessionCount: Int = XPCServer.shared.activeSessions.count
    ) async throws -> ToolOutput {
        let grants = context.grantStore.snapshot()
        var items: [JSONValue] = []
        for integration in Integration.allCases {
            let grant = grants[integration]
            var object: [String: JSONValue] = [
                "id": .string(integration.rawValue),
                "name": .string(integration.displayName),
                "enabled": .bool(grant.enabled),
                "read": .bool(grant.canRead),
                "write": .bool(grant.canWrite),
                "writes_supported": .bool(integration.supportsWrites),
            ]
            var issues: [Issue] = []
            if let provider = providers[integration], grant.enabled {
                let state = await provider.permission()
                object["macos_permission"] = .string(state.rawValue)
                if !state.isUsable && state != .appNotRunning {
                    let error = provider.permissionError(state)
                    issues.append(Issue(message: error.message, remedy: error.remedy ?? ""))
                }
                issues += await provider.additionalIssues()
            }
            if integration.usesResourceSelection {
                object["shared_resource_count"] = .int(grant.selected.count)
                if grant.enabled && grant.selected.isEmpty {
                    issues.append(Issue(
                        message: "\(integration.displayName) is on but no \(integration.resourceNoun) are selected.",
                        remedy: "Ask the user to choose \(integration.resourceNoun) in MacBridgeMCP Settings › \(integration.displayName)."
                    ))
                }
            }
            if !grant.enabled {
                issues.append(Issue(
                    message: "\(integration.displayName) is not shared.",
                    remedy: "The user can enable it in MacBridgeMCP Settings › \(integration.displayName)."
                ))
            }
            object["issues"] = .array(issues.map(\.json))
            items.append(.object(object))
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return ToolOutput(.object([
            "integrations": .array(items),
            "connected_sessions": .int(sessionCount),
            "app_version": .string(version),
            "note": "Access applies to every assistant connected to MacBridgeMCP on this Mac.",
        ]))
    }
}
