public import Foundation
public import MacBridgeCore

/// Read-only iMessage tools. Users share individual conversations.
public struct MessagesService: IntegrationService {
    public let backend: any MessagesBackend
    public var integration: Integration { .messages }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_AllFiles") }

    static let defaultMaxChars = 20_000
    /// Shares every conversation, including ones started later.
    static let allKey = "all"

    static func isShared(_ conversationID: String, _ grant: IntegrationGrant) -> Bool {
        grant.selected.contains(allKey) || grant.selected.contains(conversationID)
    }

    public init(backend: any MessagesBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    /// Full Disk Access can't be requested with a prompt; the user grants it in System Settings.
    public func requestPermission() async -> PermissionState { await backend.permission() }

    public func resources() async throws -> [ShareableResource] {
        let conversations = try await backend.conversations()
        let names = await backend.contactNames(for: Set(conversations.filter { $0.displayName?.nonEmpty == nil }.flatMap(\.participants)))
        return [ShareableResource(id: Self.allKey, title: String(localized: "All Conversations"), group: "")]
            + conversations.map { ShareableResource(id: $0.id, title: $0.title(names: names), group: "", parentID: Self.allKey) }
    }

    public var tools: [ToolDefinition] { [listConversations, search, get] }

    func ready(_ context: ToolContext) async throws -> IntegrationGrant {
        let grant = try context.require(.messages, .read)
        try await backend.permission().require(for: .messages)
        return grant
    }

    func sharedConversation(_ id: String, _ grant: IntegrationGrant) async throws -> Conversation {
        guard Self.isShared(id, grant) else { throw ToolError.notShared("The conversation", in: .messages) }
        let conversations = try await backendCall("Reading conversations") { try await backend.conversations() }
        guard let conversation = conversations.first(where: { $0.id == id }) else { throw ToolError.stale("The conversation") }
        return conversation
    }

    static func reference(conversation: String, guid: String) -> String {
        OpaqueReference.encode("imessage", ["c": .string(conversation), "m": .string(guid)])
    }

    // MARK: Tools

    struct ListInput: ToolInput {
        var limit: Int?
        var cursor: String?
        enum CodingKeys: String, CodingKey, CaseIterable { case limit, cursor }
        static let schema = Schema.object(nil, ["limit": .limit, "cursor": .cursor])
    }

    var listConversations: ToolDefinition {
        ToolDefinition(
            "messages_list_conversations",
            title: "List conversations",
            description: "Lists shared iMessage conversations, newest activity first, with names, participant handles and last message dates.",
            integration: .messages,
            access: .read,
            input: ListInput.self
        ) { input, context in
            let grant = try await ready(context)
            let shared = try await backendCall("Reading conversations") { try await backend.conversations() }
                .filter { Self.isShared($0.id, grant) }
            let page = try Paging.page(shared, cursor: input.cursor, limit: input.limit, context: context)
            let names = await backend.contactNames(for: Set(page.items.flatMap(\.participants)))
            struct Item: Encodable { var id: String; var name: String; var participants: [String]; var lastMessage: String? }
            struct Output: Encodable { var conversations: [Item]; var total: Int; var nextCursor: String? }
            let zone = context.environment.timeZone
            let items = page.items.map {
                Item(id: $0.id, name: $0.title(names: names), participants: $0.participants, lastMessage: $0.lastMessageDate.map { DateOutput.instant($0, in: zone) })
            }
            return try .encoding(Output(conversations: items, total: page.total, nextCursor: page.nextCursor), summary: plural(page.total, "shared conversation"))
        }
    }

    struct SearchInput: ToolInput {
        var conversationId: String
        var query: String?
        var fromMe: Bool?
        var after: DateInput?
        var before: DateInput?
        var timeZone: String?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case conversationId = "conversation_id"
            case query
            case fromMe = "from_me"
            case after, before
            case timeZone = "time_zone"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "conversation_id": .string("A shared conversation id from messages_list_conversations."),
            "query": .string("Only messages whose text contains this.", maxLength: 200),
            "from_me": .boolean("true for messages the user sent, false for messages they received."),
            "after": .string("Sent at or after this date or date-time."),
            "before": .string("Sent before this date or date-time. A date includes that whole day."),
            "time_zone": .timeZone,
            "limit": .limit,
            "cursor": .cursor,
        ], required: ["conversation_id"])
    }

    var search: ToolDefinition {
        ToolDefinition(
            "messages_search",
            title: "Search messages",
            description: "Finds messages in one shared iMessage conversation, newest first. Returns references and metadata without message text. Use messages_get to read one.",
            integration: .messages,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context)
            let zone = try context.timeZone(input.timeZone)
            let conversation = try await sharedConversation(input.conversationId, grant)
            let filter = MessageFilter(
                query: input.query?.nonEmpty, fromMe: input.fromMe,
                after: input.after?.instant(in: zone), before: input.before?.exclusiveEnd(in: zone)
            )
            if let after = filter.after, let before = filter.before, before <= after {
                throw ToolError.invalidArgument("“before” must be after “after”.")
            }
            let messages = try await backendCall("Searching messages") { try await backend.messages(in: conversation.id, filter: filter) }
            let page = try Paging.page(messages, cursor: input.cursor, limit: input.limit, context: context)
            let names = await backend.contactNames(for: Set(page.items.compactMap(\.sender)))
            struct Item: Encodable { var ref: String; var date: String?; var sender: String?; var senderName: String?; var fromMe: Bool; var hasAttachments: Bool? }
            struct Output: Encodable { var messages: [Item]; var total: Int; var nextCursor: String? }
            let items = page.items.map {
                Item(ref: Self.reference(conversation: conversation.id, guid: $0.guid), date: $0.date.map { DateOutput.instant($0, in: zone) },
                     sender: $0.sender, senderName: $0.sender.flatMap { names[$0] }, fromMe: $0.isFromMe, hasAttachments: $0.hasAttachments ? true : nil)
            }
            return try .encoding(Output(messages: items, total: page.total, nextCursor: page.nextCursor), summary: "\(plural(page.total, "message")) found.")
        }
    }

    struct GetInput: ToolInput {
        var ref: String
        var maxChars: Int?
        var timeZone: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case ref
            case maxChars = "max_chars"
            case timeZone = "time_zone"
        }

        static let schema = Schema.object(nil, [
            "ref": .string("The ref from messages_search."),
            "max_chars": .integer("Cut the text after this many characters (default 20000).", min: 1, max: 200_000),
            "time_zone": .timeZone,
        ], required: ["ref"])
    }

    var get: ToolDefinition {
        ToolDefinition(
            "messages_get",
            title: "Get message",
            description: "Returns the metadata and plain text of one iMessage in a shared conversation. The result says when the text isn't available.",
            integration: .messages,
            access: .read,
            input: GetInput.self
        ) { input, context in
            let grant = try await ready(context)
            let zone = try context.timeZone(input.timeZone)
            let fields = try OpaqueReference.decode("imessage", input.ref, argument: "ref")
            guard let conversationID = fields["c"]?.stringValue, let guid = fields["m"]?.stringValue?.nonEmpty else {
                throw ToolError.invalidArgument("“ref” is not a valid reference.")
            }
            let conversation = try await sharedConversation(conversationID, grant)
            guard let message = try await backendCall("Reading the message", { try await backend.message(in: conversation.id, guid: guid) }) else {
                throw ToolError.stale("The message")
            }
            let names = await backend.contactNames(for: Set([message.summary.sender].compactMap { $0 }))
            let body = TruncatedText(message.body, limit: input.maxChars ?? Self.defaultMaxChars)
            struct Output: Encodable {
                var ref: String
                var conversation: String
                var date: String?
                var sender: String?
                var senderName: String?
                var fromMe: Bool
                var hasAttachments: Bool?
                var body: String?
                var bodyAvailable: Bool
                var truncated: Bool?
            }
            return try .encoding(Output(
                ref: input.ref,
                conversation: conversation.title(names: names),
                date: message.summary.date.map { DateOutput.instant($0, in: zone) },
                sender: message.summary.sender,
                senderName: message.summary.sender.flatMap { names[$0] },
                fromMe: message.summary.isFromMe,
                hasAttachments: message.summary.hasAttachments ? true : nil,
                body: body?.text,
                bodyAvailable: message.body != nil,
                truncated: body?.truncated == true ? true : nil
            ))
        }
    }
}
