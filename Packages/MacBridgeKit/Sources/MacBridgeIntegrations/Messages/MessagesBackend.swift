public import Foundation

/// Read-only access to the local Messages store (`~/Library/Messages/chat.db`),
/// which needs Full Disk Access. Only iMessage conversations are exposed.
public protocol MessagesBackend: Sendable {
    func permission() async -> PermissionState
    /// Every iMessage conversation, newest activity first.
    func conversations() async throws -> [Conversation]
    /// Messages in one conversation, newest first. `query` matches message text.
    func messages(in conversationID: String, filter: MessageFilter) async throws -> [MessageSummary]
    func message(in conversationID: String, guid: String) async throws -> MessageDetail?
    /// Contact names for handles, when Contacts access allows it. Used only for display.
    func contactNames(for handles: Set<String>) async -> [String: String]
}

public struct Conversation: Sendable, Equatable, Identifiable {
    public var id: String
    /// The name the user gave a group chat.
    public var displayName: String?
    public var participants: [String]
    public var lastMessageDate: Date?

    public init(id: String, displayName: String? = nil, participants: [String], lastMessageDate: Date? = nil) {
        self.id = id
        self.displayName = displayName
        self.participants = participants
        self.lastMessageDate = lastMessageDate
    }

    /// The saved name, or participants (by contact name when known): “Ana, Bob & Cleo”.
    func title(names: [String: String]) -> String {
        if let displayName = displayName?.nonEmpty { return displayName }
        let labels = participants.map { names[$0] ?? $0 }
        guard labels.count > 1, let last = labels.last else { return labels.first ?? String(localized: "Conversation") }
        return labels.dropLast().joined(separator: ", ") + " & " + last
    }
}

public struct MessageFilter: Sendable, Equatable {
    public var query: String?
    public var fromMe: Bool?
    public var after: Date?
    public var before: Date?

    public init(query: String? = nil, fromMe: Bool? = nil, after: Date? = nil, before: Date? = nil) {
        self.query = query
        self.fromMe = fromMe
        self.after = after
        self.before = before
    }
}

public struct MessageSummary: Sendable, Equatable {
    public var guid: String
    public var date: Date?
    /// The sender's handle; `nil` for the user's own messages.
    public var sender: String?
    public var isFromMe: Bool
    public var hasAttachments: Bool

    public init(guid: String, date: Date?, sender: String?, isFromMe: Bool, hasAttachments: Bool = false) {
        self.guid = guid
        self.date = date
        self.sender = sender
        self.isFromMe = isFromMe
        self.hasAttachments = hasAttachments
    }
}

public struct MessageDetail: Sendable, Equatable {
    public var summary: MessageSummary
    /// `nil` when the text couldn't be decoded (some rich messages).
    public var body: String?

    public init(summary: MessageSummary, body: String?) {
        self.summary = summary
        self.body = body
    }
}
