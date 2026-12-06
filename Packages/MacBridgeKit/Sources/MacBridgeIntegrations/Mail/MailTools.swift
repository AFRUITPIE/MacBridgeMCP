import Foundation
import MacBridgeCore

extension MailService {
    var listMailboxes: ToolDefinition {
        ToolDefinition(
            "mail_list_mailboxes",
            title: "List mailboxes",
            description: "Lists the Mail mailboxes the user shared, with account names and full paths.",
            integration: .mail,
            access: .read,
            input: NoInput.self
        ) { _, context in
            let grant = try await ready(context)
            let (mailboxes, accounts) = try await shared(grant)
            let output = mailboxes
                .map { MailboxJSON(id: $0.toolID, name: $0.path.last ?? "", path: $0.display, account: accounts[$0.accountID] ?? "") }
                .sorted { ($0.account, $0.path) < ($1.account, $1.path) }
            struct Output: Encodable { var mailboxes: [MailboxJSON] }
            return try .encoding(Output(mailboxes: output), summary: plural(output.count, "shared mailbox", "shared mailboxes"))
        }
    }

    struct SearchInput: ToolInput {
        var mailboxIds: [String]?
        var sender: String?
        var subject: String?
        var receivedAfter: DateInput?
        var receivedBefore: DateInput?
        var timeZone: String?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case mailboxIds = "mailbox_ids"
            case sender, subject
            case receivedAfter = "received_after"
            case receivedBefore = "received_before"
            case timeZone = "time_zone"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "mailbox_ids": .array(of: .string(), "Only these shared mailboxes (ids from mail_list_mailboxes). Defaults to all shared mailboxes.", maxItems: 20),
            "sender": .string("Text in the sender's name or address.", maxLength: 200),
            "subject": .string("Text in the subject.", maxLength: 200),
            "received_after": .string("Received at or after this date or date-time."),
            "received_before": .string("Received before this date or date-time. A date includes that whole day."),
            "time_zone": .timeZone,
            "limit": .limit,
            "cursor": .cursor,
        ])
    }

    var searchMessages: ToolDefinition {
        ToolDefinition(
            "mail_search_messages",
            title: "Search mail",
            description: "Searches shared mailboxes by sender, subject and date range. Returns compact results (reference, account, mailbox, sender, subject, date), newest first, without bodies. Use mail_get_message to read one.",
            integration: .mail,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context)
            let zone = try context.timeZone(input.timeZone)
            let (all, accounts) = try await shared(grant)
            guard !all.isEmpty else { throw Self.noneShared() }
            var mailboxes = all
            if let ids = input.mailboxIds, !ids.isEmpty {
                let byID = Dictionary(all.map { ($0.toolID, $0) }, uniquingKeysWith: { first, _ in first })
                mailboxes = try ids.map { id throws(ToolError) in
                    guard let mailbox = byID[id] else { throw ToolError.notShared("The mailbox “\(id)”", in: .mail) }
                    return mailbox
                }
            }
            let start = input.receivedAfter?.instant(in: zone) ?? .distantPast
            let end = input.receivedBefore?.exclusiveEnd(in: zone) ?? .distantFuture
            guard end > start else { throw ToolError.invalidArgument("“received_before” must be after “received_after”.") }
            let sender = input.sender?.nonEmpty
            let subject = input.subject?.nonEmpty

            var hits: [(mailbox: MailMailbox, hit: MailHit)] = []
            for mailbox in mailboxes {
                try Task.checkCancellation()
                let found = try await backendCall("Searching Mail") {
                    try await backend.search(in: mailbox, sender: sender, subject: subject, from: start, to: end)
                }
                hits += found.map { (mailbox, $0) }
            }
            hits.sort { ($0.hit.date, $1.hit.id) > ($1.hit.date, $0.hit.id) }
            let page = try Paging.page(hits, cursor: input.cursor, limit: input.limit, context: context)

            // Fetch headers only for this page, one call per mailbox.
            var summaries: [MailMailbox: [Int: MailMessageSummary]] = [:]
            for mailbox in Set(page.items.map(\.mailbox)) {
                let ids = page.items.filter { $0.mailbox == mailbox }.map(\.hit.id)
                let rows = try await backendCall("Reading messages") { try await backend.summaries(ids: ids, in: mailbox) }
                summaries[mailbox] = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            let messages = page.items.compactMap { item in
                summaries[item.mailbox]?[item.hit.id].map {
                    MailMessageJSON($0, mailbox: item.mailbox, account: accounts[item.mailbox.accountID] ?? "", zone: zone)
                }
            }
            struct Output: Encodable { var messages: [MailMessageJSON]; var total: Int; var nextCursor: String? }
            return try .encoding(Output(messages: messages, total: page.total, nextCursor: page.nextCursor), summary: "\(plural(page.total, "message")) found.")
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
            "ref": .string("The ref from mail_search_messages."),
            "max_chars": .integer("Cut the body after this many characters (default 20000).", min: 200, max: 200_000),
            "time_zone": .timeZone,
        ], required: ["ref"])
    }

    var getMessage: ToolDefinition {
        ToolDefinition(
            "mail_get_message",
            title: "Get message",
            description: "Returns one message's headers and plain-text body. Checks that the message is still in a shared mailbox. Doesn't change its read/unread state.",
            integration: .mail,
            access: .read,
            input: GetInput.self
        ) { input, context in
            let grant = try await ready(context)
            let zone = try context.timeZone(input.timeZone)
            let fields = try OpaqueReference.decode("msg", input.ref, argument: "ref")
            guard let accountID = fields["a"]?.stringValue,
                let path = fields["p"]?.arrayValue?.compactMap(\.stringValue),
                let id = fields["i"]?.intValue
            else { throw ToolError.invalidArgument("“ref” is not a valid reference.") }
            let messageID = fields["h"]?.stringValue ?? ""
            let original = MailMailbox(accountID: accountID, path: path)

            let (all, accounts) = try await shared(grant)
            // The original mailbox first, then other shared mailboxes in the account, in case it moved.
            let candidates = (all.contains(original) ? [original] : []) + all.filter { $0.accountID == accountID && $0 != original }
            var located: (MailMailbox, Int)?
            for mailbox in candidates.prefix(Self.locateLimit) {
                if let current = try await backendCall("Finding the message", { try await backend.locate(id: id, messageID: messageID, in: mailbox) }) {
                    located = (mailbox, current)
                    break
                }
            }
            guard let (mailbox, currentID) = located else {
                if !all.contains(original) { throw ToolError.notShared("The message's mailbox", in: .mail) }
                throw ToolError(.staleReference, "The message is no longer in a shared mailbox.",
                                remedy: "It may have been deleted or moved to a mailbox that isn't shared. Search again.")
            }
            guard let message = try await backendCall("Reading the message", { try await backend.message(id: currentID, in: mailbox) }) else {
                throw ToolError.stale("The message")
            }
            var output = MailMessageJSON(message.summary, mailbox: mailbox, account: accounts[mailbox.accountID] ?? "", zone: zone)
            output.unread = !message.summary.isRead
            output.to = message.to
            output.cc = message.cc
            output.attachments = message.attachmentNames
            let body = TruncatedText(message.body, limit: input.maxChars ?? Self.defaultMaxChars)
            output.body = body?.text ?? ""
            output.truncated = body?.truncated ?? false
            struct Output: Encodable { var message: MailMessageJSON }
            return try .encoding(Output(message: output))
        }
    }
}
