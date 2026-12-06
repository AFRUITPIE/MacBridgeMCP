public import Foundation
public import MacBridgeCore

/// Read-only Mail tools over a ``MailBackend``.
public struct MailService: IntegrationService {
    public let backend: any MailBackend
    public var integration: Integration { .mail }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Automation") }

    static let defaultMaxChars = 20_000
    /// How many shared mailboxes to look through for a message that moved.
    static let locateLimit = 40

    public init(backend: any MailBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }

    public func resources() async throws -> [ShareableResource] {
        let accounts = try await backend.accounts()
        let mailboxes = try await backend.mailboxes()
        var resources: [ShareableResource] = []
        for account in accounts {
            resources.append(ShareableResource(id: MailMailbox.accountKey(account.id), title: String(localized: "All mailboxes in \(account.name)"), group: account.name))
            for mailbox in mailboxes where mailbox.accountID == account.id {
                let parent = mailbox.path.count > 1 ? MailMailbox.key(accountID: account.id, path: mailbox.path.dropLast()) : MailMailbox.accountKey(account.id)
                resources.append(ShareableResource(id: mailbox.key, title: mailbox.path.last ?? "", group: account.name, detail: mailbox.display, parentID: parent))
            }
        }
        return resources
    }

    public var tools: [ToolDefinition] { [listMailboxes, searchMessages, getMessage] }

    func ready(_ context: ToolContext) async throws -> IntegrationGrant {
        let grant = try context.require(.mail, .read)
        try await backend.permission().require(for: .mail)
        return grant
    }

    /// Shared mailboxes with their account names.
    func shared(_ grant: IntegrationGrant) async throws -> (mailboxes: [MailMailbox], accounts: [String: String]) {
        let (accounts, mailboxes) = try await backendCall("Reading Mail mailboxes") {
            (try await backend.accounts(), try await backend.mailboxes())
        }
        let names = Dictionary(accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return (mailboxes.filter { $0.isShared(grant.selected) }, names)
    }

    static func reference(_ mailbox: MailMailbox, id: Int, messageID: String) -> String {
        OpaqueReference.encode("msg", ["a": .string(mailbox.accountID), "p": .array(mailbox.path.map(JSONValue.string)), "i": .int(id), "h": .string(messageID)])
    }

    static func noneShared() -> ToolError {
        ToolError(.notShared, "No Mail mailboxes are shared.", remedy: "Ask the user to choose mailboxes in MacBridgeMCP Settings › Mail.")
    }
}

struct MailboxJSON: Encodable {
    var id: String
    var name: String
    var path: String
    var account: String
}

struct MailMessageJSON: Encodable {
    var ref: String
    var account: String
    var mailbox: String
    var sender: String?
    var subject: String?
    var date: String?
    var unread: Bool?
    var to: [String]?
    var cc: [String]?
    var attachments: [String]?
    var body: String?
    var truncated: Bool?

    init(_ summary: MailMessageSummary, mailbox: MailMailbox, account: String, zone: TimeZone) {
        ref = MailService.reference(mailbox, id: summary.id, messageID: summary.messageID)
        self.account = account
        self.mailbox = mailbox.display
        sender = summary.sender
        subject = summary.subject
        date = summary.date.map { DateOutput.instant($0, in: zone) }
        unread = summary.isRead ? nil : true
    }
}
