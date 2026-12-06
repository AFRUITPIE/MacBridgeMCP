public import Foundation
import MacBridgeCore

/// Read-only access to Mail. The live implementation sends Apple Events to Mail.
public protocol MailBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func accounts() async throws -> [MailAccount]
    func mailboxes() async throws -> [MailMailbox]
    /// Messages received in `start..<end` matching sender and subject text. Cheap: IDs and dates only.
    func search(in mailbox: MailMailbox, sender: String?, subject: String?, from start: Date, to end: Date) async throws -> [MailHit]
    /// Headers for the given messages in one mailbox.
    func summaries(ids: [Int], in mailbox: MailMailbox) async throws -> [MailMessageSummary]
    /// The message's current ID in `mailbox`, matched by RFC Message-ID when the
    /// numeric ID changed, or `nil` if it isn't there.
    func locate(id: Int, messageID: String, in mailbox: MailMailbox) async throws -> Int?
    /// The full message. Must leave its read/unread state as it was.
    func message(id: Int, in mailbox: MailMailbox) async throws -> MailMessage?
}

public struct MailAccount: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct MailMailbox: Sendable, Hashable {
    public var accountID: String
    /// Names from the account root, such as ["Archive", "2026"].
    public var path: [String]

    public init(accountID: String, path: [String]) {
        self.accountID = accountID
        self.path = path
    }

    /// Grant key. `/` and `%` inside names are escaped so “2025/2026” never looks like a subfolder.
    var key: String {
        "mailbox:\(accountID)/" + path.map(Self.escape).joined(separator: "/")
    }

    static func key(accountID: String, path: some Collection<String>) -> String {
        "mailbox:\(accountID)/" + path.map(escape).joined(separator: "/")
    }

    static func escape(_ segment: String) -> String {
        segment.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
    }

    static func accountKey(_ id: String) -> String { "account:\(id)" }

    /// The ID tools use: the grant key, base64url-encoded.
    var toolID: String { Data(key.utf8).base64URLEncodedString() }

    var display: String { path.joined(separator: " / ") }

    /// Shared if the account, the mailbox, or a mailbox containing it is selected.
    func isShared(_ selected: Set<String>) -> Bool {
        if selected.contains(Self.accountKey(accountID)) { return true }
        for length in stride(from: path.count, through: 1, by: -1) where selected.contains(Self.key(accountID: accountID, path: path.prefix(length))) {
            return true
        }
        return false
    }
}

public struct MailHit: Sendable, Equatable {
    public var id: Int
    public var date: Date

    public init(id: Int, date: Date) {
        self.id = id
        self.date = date
    }
}

public struct MailMessageSummary: Sendable, Equatable {
    public var id: Int
    /// The RFC 822 Message-ID, which survives moves between mailboxes.
    public var messageID: String
    public var sender: String?
    public var subject: String?
    public var date: Date?
    public var isRead: Bool

    public init(id: Int, messageID: String, sender: String? = nil, subject: String? = nil, date: Date? = nil, isRead: Bool = true) {
        self.id = id
        self.messageID = messageID
        self.sender = sender
        self.subject = subject
        self.date = date
        self.isRead = isRead
    }
}

public struct MailMessage: Sendable, Equatable {
    public var summary: MailMessageSummary
    public var to: [String]
    public var cc: [String]
    public var attachmentNames: [String]
    public var body: String

    public init(summary: MailMessageSummary, to: [String] = [], cc: [String] = [], attachmentNames: [String] = [], body: String) {
        self.summary = summary
        self.to = to
        self.cc = cc
        self.attachmentNames = attachmentNames
        self.body = body
    }
}
