public import MacBridgeCore
public import MacBridgeIntegrations

/// Every integration over its real backend, plus `macbridge_status`.
public struct LiveServices: Sendable {
    public let services: [any IntegrationService]
    public let tools: [ToolDefinition]

    public init(appVersion: String) {
        let contacts = LiveContactsBackend()
        services = [
            CalendarService(backend: LiveCalendarBackend()),
            RemindersService(backend: LiveRemindersBackend()),
            ContactsService(backend: contacts),
            MusicService(backend: LiveMusicBackend()),
            NotesService(backend: LiveNotesBackend()),
            MailService(backend: LiveMailBackend()),
            PhotosService(backend: LivePhotosBackend()),
            MessagesService(backend: LiveMessagesBackend(names: { await contacts.displayNames(for: $0) })),
        ]
        tools = services.flatMap(\.tools) + [StatusTool(services: services, appVersion: appVersion).definition]
    }

    public func service(for integration: Integration) -> (any IntegrationService)? {
        services.first { $0.integration == integration }
    }
}
