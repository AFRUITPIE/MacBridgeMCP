import Foundation

final class MessagesProvider: IntegrationProvider {
    static let shared = MessagesProvider()
    let integration = Integration.messages
    let privacySettingsURL = Providers.privacyURL("Privacy_AllFiles")
    private let store: MessagesStore
    private let resolveContactNames: @Sendable (Set<String>) async throws -> [String: String]

    init(
        store: MessagesStore = MessagesStore(),
        resolveContactNames: @escaping @Sendable (Set<String>) async throws -> [String: String] = { handles in
            try await ContactsProvider.shared.displayNames(for: handles)
        }
    ) {
        self.store = store
        self.resolveContactNames = resolveContactNames
    }

    func permission() async -> PermissionState { await store.permission() }
    func requestPermission() async -> PermissionState { await permission() }

    func permissionError(_ state: PermissionState) -> ToolError {
        if state == .denied {
            return ToolError(
                .permissionDenied,
                "macOS denied MacBridgeMCP access to the local Messages database.",
                remedy: "Allow MacBridgeMCP in System Settings › Privacy & Security › Full Disk Access. If folder-specific access is available, grant the Messages folder. Then reopen MacBridgeMCP."
            )
        }
        return ToolError(
            .appNotAvailable,
            "The local Messages database is unavailable.",
            remedy: "Open Messages and sign in to iMessage on this Mac, then retry."
        )
    }

    func resources() async throws -> [ResourceItem] {
        do {
            let conversations = try await store.conversations()
            let handles = Set(conversations.lazy.filter { $0.displayName == nil }.flatMap(\.participants))
            let names = (try? await resolveContactNames(handles)) ?? [:]
            try Task.checkCancellation()
            return conversations.map { conversation in
                let title = conversation.title(using: names)
                let handleList = conversation.participants.joined(separator: ", ")
                let date = conversation.lastMessageDate?.formatted(date: .abbreviated, time: .shortened)
                let detail = [date, handleList.isEmpty || handleList == title ? nil : handleList].compactMap { $0 }
                return ResourceItem(
                    id: conversation.guid,
                    title: title,
                    group: "iMessage",
                    detail: detail.isEmpty ? nil : detail.joined(separator: " · "),
                    readOnlySource: true
                )
            }
        } catch let error as MessagesStore.StoreError {
            throw toolError(error)
        }
    }

    var tools: [ToolSpec] {
        [
            ToolSpec(
                name: "messages_list_conversations",
                integration: .messages,
                access: .read,
                title: "List iMessage conversations",
                description: "Lists shared iMessage conversations, newest activity first, with names, participant handles, and last message dates when available.",
                input: Schema.object(["limit": Schema.limit, "cursor": Schema.cursor]),
                output: Schema.listOutput("conversations", item: Schema.anyObject),
                handler: { [self] args, ctx in try await listConversations(args, ctx) }
            ),
            ToolSpec(
                name: "messages_search",
                integration: .messages,
                access: .read,
                title: "Search iMessage",
                description: "Finds messages in one shared iMessage conversation, newest first. Returns references and metadata without message bodies. Use messages_get to read one.",
                input: Schema.object([
                    "conversation_id": Schema.string("Shared conversation id from messages_list_conversations."),
                    "query": Schema.string("Optional text contained in the message body."),
                    "after": Schema.string("Start date or date-time, inclusive."),
                    "before": Schema.string("End date or date-time, exclusive for a timestamp. A date includes the whole day."),
                    "from_me": Schema.boolean("True for sent messages, false for received messages. Omit for both."),
                    "time_zone": Schema.timeZone,
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ], required: ["conversation_id"]),
                output: Schema.listOutput("messages", item: Schema.anyObject),
                handler: { [self] args, ctx in try await searchMessages(args, ctx) }
            ),
            ToolSpec(
                name: "messages_get",
                integration: .messages,
                access: .read,
                title: "Read iMessage",
                description: "Returns metadata and the plain-text body of one iMessage in a shared conversation. The result indicates when body text is unavailable.",
                input: Schema.object([
                    "ref": Schema.string("Message reference from messages_search."),
                    "max_chars": Schema.integer("Maximum body characters (default 20000).", min: 1, max: 200000),
                    "time_zone": Schema.timeZone,
                ], required: ["ref"]),
                output: Schema.output(["message": Schema.anyObject], required: ["message"]),
                handler: { [self] args, ctx in try await getMessage(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func listConversations(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.messages, .read)
        guard !grant.selected.isEmpty else {
            throw ToolError.notShared("Any iMessage conversation", integration: .messages)
        }
        let limit = try args.limit()
        do {
            let items = try await store.conversations(shared: grant.selected)
            let current = try ctx.require(.messages, .read)
            let page = try Paging.page(items.filter { current.selected.contains($0.guid) }, args: args, limit: limit)
            return ToolOutput(.compact([
                "conversations": .array(page.items.map {
                    .compact([
                        "id": .string($0.guid),
                        "name": .string($0.name),
                        "participants": .strings($0.participants),
                        "last_message_at": .from($0.lastMessageDate.map { DateCodec.iso($0, tz: .current) }),
                    ])
                }),
                "next_cursor": .from(page.next),
            ]))
        } catch let error as MessagesStore.StoreError {
            throw toolError(error)
        }
    }

    private func searchMessages(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let conversation = try args.requiredString("conversation_id")
        try requireConversation(conversation, ctx)
        let zone = try DateCodec.timeZone(args.string("time_zone"))
        let after = try args.string("after").map { try DateCodec.instant($0, field: "after", tz: zone) }
        let before = try args.string("before").map { try DateCodec.exclusiveRangeEnd($0, field: "before", tz: zone) }
        if let after, let before, before <= after {
            throw ToolError.invalid("“before” must end after the start of “after”.")
        }
        let query = try args.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = try Paging.offset(args)
        let limit = try args.limit()
        do {
            let items = try await store.search(
                conversation: conversation,
                after: after,
                before: before,
                fromMe: try args.bool("from_me"),
                query: query.flatMap { $0.isEmpty ? nil : $0 },
                offset: offset,
                limit: limit + 1
            )
            try requireConversation(conversation, ctx)
            return ToolOutput(.compact([
                "messages": .array(items.prefix(limit).map { metadata($0, conversation: conversation, zone: zone) }),
                "next_cursor": items.count > limit ? .string(Paging.cursor(offset: offset + limit, args: args)) : .null,
            ]))
        } catch let error as MessagesStore.StoreError {
            throw toolError(error)
        }
    }

    private func getMessage(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let fields = try OpaqueRef.decode("imessage", try args.requiredString("ref"), field: "ref")
        guard let conversation = fields["conversation"]?.stringValue,
              let guid = fields["message"]?.stringValue,
              !conversation.isEmpty,
              !guid.isEmpty else {
            throw ToolError.invalid("“ref” is malformed.")
        }
        try requireConversation(conversation, ctx)
        let zone = try DateCodec.timeZone(args.string("time_zone"))
        let maxChars = try args.int("max_chars", min: 1, max: 200000) ?? 20000
        do {
            let item = try await store.message(conversation: conversation, guid: guid)
            try requireConversation(conversation, ctx)
            guard let item else { throw ToolError.stale("The iMessage") }
            var result = metadata(item, conversation: conversation, zone: zone).objectValue ?? [:]
            result["body_available"] = .bool(item.body != nil)
            if let body = item.body {
                let leading = body.prefix(maxChars)
                result["body"] = .string(String(leading))
                result["truncated"] = .bool(leading.endIndex != body.endIndex)
            }
            return ToolOutput(["message": .object(result)])
        } catch let error as MessagesStore.StoreError {
            throw toolError(error)
        }
    }

    private func requireConversation(_ id: String, _ ctx: ToolContext) throws {
        let grant = try ctx.require(.messages, .read)
        guard grant.selected.contains(id) else {
            throw ToolError.notShared("That iMessage conversation", integration: .messages)
        }
    }

    private func metadata(_ item: MessagesStore.Message, conversation: String, zone: TimeZone) -> JSONValue {
        .compact([
            "ref": .string(OpaqueRef.encode("imessage", ["conversation": .string(conversation), "message": .string(item.guid)])),
            "conversation_id": .string(conversation),
            "date": .from(item.date.map { DateCodec.iso($0, tz: zone) }),
            "sender": .from(item.sender),
            "from_me": .bool(item.fromMe),
        ])
    }

    private func toolError(_ error: MessagesStore.StoreError) -> ToolError {
        switch error {
        case .denied: permissionError(.denied)
        case .missing: permissionError(.unavailable)
        case .busy, .unreadable:
            ToolError(
                .appNotAvailable,
                "The local Messages database could not be read.",
                remedy: "Check access in MacBridgeMCP Settings › Messages and retry."
            )
        case .incompatible:
            ToolError(
                .unsupported,
                "This Messages database format is unsupported.",
                remedy: "Check for an updated version of MacBridgeMCP."
            )
        }
    }
}
