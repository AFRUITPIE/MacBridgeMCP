import AppKit
import Foundation

/// Read-only Apple Mail access through its scripting interface.
///
/// Grant keys: `account:<id>` (every mailbox in the account) and
/// `mailbox:<id>/<encoded-path>` (that mailbox and the mailboxes inside it).
final class MailProvider: IntegrationProvider {
    static let shared = MailProvider()
    let integration = Integration.mail
    let privacySettingsURL = Providers.privacyURL("Privacy_Automation")
    private let host: any AppleScriptRunning

    init(
        host: any AppleScriptRunning = AppleScriptHost(
            targetBundleID: "com.apple.mail",
            appName: "Mail",
            source: MailScript.source
        )
    ) {
        self.host = host
    }

    func permission() async -> PermissionState {
        await host.automationStatus(prompt: false).permissionState
    }

    func requestPermission() async -> PermissionState {
        await host.automationStatus(prompt: true).permissionState
    }

    struct Mailbox: Hashable, Sendable {
        let accountID: String
        let accountName: String
        let path: [String]

        /// Encodes `/` and `%` inside each mailbox segment so names like `"2025/2026"` never collide with subfolders.
        static func encodeSegment(_ segment: String) -> String {
            segment
                .replacingOccurrences(of: "%", with: "%25")
                .replacingOccurrences(of: "/", with: "%2F")
        }

        static func key(accountID: String, path: [String]) -> String {
            "mailbox:\(accountID)/" + path.map(encodeSegment).joined(separator: "/")
        }

        var key: String { Self.key(accountID: accountID, path: path) }
        var display: String { path.joined(separator: " / ") }
    }

    private func tree() async throws -> (accounts: [(String, String)], mailboxes: [Mailbox]) {
        let descriptor = try await host.call("list_tree")
        var accounts: [(String, String)] = []
        var boxes: [Mailbox] = []
        var seen = Set<String>()
        for accountDesc in descriptor.items {
            let parts = accountDesc.items
            guard parts.count == 3, let id = parts[0].text else { continue }
            let name = parts[1].text ?? "Mail"
            accounts.append((id, name))
            for pathDesc in parts[2].items {
                let path = pathDesc.items.compactMap(\.text)
                let mailbox = Mailbox(accountID: id, accountName: name, path: path)
                if !path.isEmpty, seen.insert(mailbox.key).inserted {
                    boxes.append(mailbox)
                }
            }
        }
        return (accounts, boxes)
    }

    func resources() async throws -> [ResourceItem] {
        try await requirePermission()
        let currentTree = try await tree()
        var out: [ResourceItem] = []
        for (id, name) in currentTree.accounts {
            out.append(ResourceItem(id: "account:\(id)", title: "All mailboxes in \(name)", group: name))
            for mailbox in currentTree.mailboxes where mailbox.accountID == id {
                let parent = mailbox.path.count > 1
                    ? Mailbox.key(accountID: id, path: Array(mailbox.path.dropLast()))
                    : nil
                out.append(ResourceItem(
                    id: mailbox.key,
                    title: mailbox.path.last ?? "",
                    group: name,
                    depth: mailbox.path.count,
                    parentID: parent
                ))
            }
        }
        return out
    }

    func isShared(_ mailbox: Mailbox, _ grant: IntegrationGrant) -> Bool {
        if grant.selected.contains("account:\(mailbox.accountID)") { return true }
        for length in stride(from: mailbox.path.count, through: 1, by: -1) {
            let prefix = Array(mailbox.path.prefix(length))
            if grant.selected.contains(Mailbox.key(accountID: mailbox.accountID, path: prefix)) {
                return true
            }
        }
        return false
    }

    private func sharedMailboxes(_ grant: IntegrationGrant) async throws -> [Mailbox] {
        let all = try await tree().mailboxes.filter { isShared($0, grant) }
        guard !all.isEmpty else {
            throw ToolError(
                .notShared,
                "No Mail mailboxes are shared.",
                remedy: "Ask the user to choose mailboxes in MacBridgeMCP Settings › Mail."
            )
        }
        return all
    }

    private func mailboxJSON(_ mailbox: Mailbox) -> JSONValue {
        [
            "id": .string(Data(mailbox.key.utf8).base64URLEncodedString()),
            "name": .string(mailbox.path.last ?? ""),
            "path": .string(mailbox.display),
            "account": .string(mailbox.accountName),
        ]
    }

    private func resolveMailbox(fromID id: String, in list: [Mailbox]) throws -> Mailbox {
        guard let key = Data(base64URL: id).flatMap({ String(data: $0, encoding: .utf8) }),
              let mailbox = list.first(where: { $0.key == key }) else {
            throw ToolError(
                .notShared,
                "That mailbox is not shared or no longer exists.",
                remedy: "Use a mailbox id from mail_list_mailboxes."
            )
        }
        return mailbox
    }

    private func messageRef(_ mailbox: Mailbox, id: Int, rfc: String) -> String {
        OpaqueRef.encode("msg", [
            "a": .string(mailbox.accountID),
            "p": .strings(mailbox.path),
            "i": .int(id),
            "h": .string(rfc),
        ])
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let item = Schema.anyObject
        return [
            ToolSpec(
                name: "mail_list_mailboxes",
                integration: .mail,
                access: .read,
                title: "List mailboxes",
                description: "Lists the Mail mailboxes the user shared, with account names and full paths.",
                input: Schema.object([:]),
                output: Schema.listOutput("mailboxes", item: item, paged: false),
                handler: { [self] args, ctx in try await listMailboxes(args, ctx) }
            ),
            ToolSpec(
                name: "mail_search_messages",
                integration: .mail,
                access: .read,
                title: "Search mail",
                description: "Searches shared mailboxes by sender, subject, and date range. Returns compact results (reference, account, mailbox, sender, subject, date), newest first, without bodies. Use mail_get_message to read one.",
                input: Schema.object([
                    "mailbox_ids": Schema.stringArray("Shared mailbox ids to search (default: Inbox mailboxes among those shared)", maxItems: 20),
                    "sender": Schema.string("Text contained in the sender name or address"),
                    "subject": Schema.string("Text contained in the subject"),
                    "received_after": Schema.string("Date or date-time (inclusive)"),
                    "received_before": Schema.string("Date or date-time; a date includes that whole day"),
                    "time_zone": Schema.timeZone,
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ]),
                output: Schema.listOutput("messages", item: item),
                handler: { [self] args, ctx in try await searchMessages(args, ctx) }
            ),
            ToolSpec(
                name: "mail_get_message",
                integration: .mail,
                access: .read,
                title: "Read mail message",
                description: "Returns one message's headers and plain-text body. Checks that the message is currently in a shared mailbox. Does not change its read/unread state.",
                input: Schema.object([
                    "ref": Schema.string("Message reference from mail_search_messages"),
                    "max_chars": Schema.integer("Truncate the body (default 20000)", min: 200, max: 200000),
                    "time_zone": Schema.timeZone,
                ], required: ["ref"]),
                output: Schema.output(["message": item], required: ["message"]),
                handler: { [self] args, ctx in try await getMessage(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func listMailboxes(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.mail, .read)
        try await requirePermission()
        return ToolOutput(["mailboxes": .array(try await sharedMailboxes(grant).map(mailboxJSON))])
    }

    private func searchMessages(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.mail, .read)
        try await requirePermission()
        let shared = try await sharedMailboxes(grant)
        let boxes: [Mailbox]
        if let ids = try args.stringArray("mailbox_ids"), !ids.isEmpty {
            boxes = try ids.map { try resolveMailbox(fromID: $0, in: shared) }
        } else {
            let inboxes = shared.filter { $0.path.count == 1 && $0.path[0].uppercased() == "INBOX" }
            guard !inboxes.isEmpty else {
                throw ToolError(
                    .ambiguous,
                    "No shared Inbox found; choose mailboxes to search.",
                    remedy: "Pass mailbox_ids from mail_list_mailboxes."
                )
            }
            boxes = inboxes
        }

        let tz = try DateCodec.timeZone(args.string("time_zone"))
        let start = try args.string("received_after").map { try DateCodec.instant($0, field: "received_after", tz: tz) }
            ?? Date(timeIntervalSince1970: 0)
        let end = try args.string("received_before").map { try DateCodec.exclusiveRangeEnd($0, field: "received_before", tz: tz) }
            ?? Date(timeIntervalSince1970: 4_102_444_800)
        let sender = try args.string("sender") ?? ""
        let subject = try args.string("subject") ?? ""

        var hits: [(Mailbox, Int, Date)] = []
        for mailbox in boxes {
            let result = try await host.call(
                "search",
                [.str(mailbox.accountID), .strList(mailbox.path), .str(sender), .str(subject), .date(start), .date(end)]
            ).items
            guard result.count == 2 else { continue }
            let ids = result[0].items.compactMap(\.number)
            let dates = result[1].items.map { $0.dateValueOrNil ?? .distantPast }
            for (index, id) in ids.enumerated() {
                hits.append((mailbox, id, index < dates.count ? dates[index] : .distantPast))
            }
        }
        hits.sort { $0.2 > $1.2 }
        let page = try Paging.page(hits, args: args, limit: args.limit())

        var datedMessages: [(Date, JSONValue)] = []
        for mailbox in Set(page.items.map(\.0)) {
            let ids = page.items.filter { $0.0 == mailbox }.map(\.1)
            let rows = try await host.call("details", [.str(mailbox.accountID), .strList(mailbox.path), .intList(ids)]).items
            for row in rows {
                let parts = row.items
                guard parts.count == 6, let id = parts[0].number else { continue }
                let date = parts[4].dateValueOrNil
                let json: JSONValue = .compact([
                    "ref": .string(messageRef(mailbox, id: id, rfc: parts[1].text ?? "")),
                    "account": .string(mailbox.accountName),
                    "mailbox": .string(mailbox.display),
                    "sender": .from(parts[2].text),
                    "subject": .from(parts[3].text),
                    "date": .from(date.map { DateCodec.iso($0, tz: tz) }),
                    "unread": parts[5].flag ? .null : true,
                ])
                datedMessages.append((date ?? .distantPast, json))
            }
        }
        // Sort by actual Date instant so DST offset transitions never reorder messages.
        datedMessages.sort { $0.0 > $1.0 }
        return ToolOutput(.compact([
            "messages": .array(datedMessages.map(\.1)),
            "total": .int(hits.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func getMessage(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.mail, .read)
        try await requirePermission()
        let fields = try OpaqueRef.decode("msg", try args.requiredString("ref"), field: "ref")
        guard let accountID = fields["a"]?.stringValue,
              let path = fields["p"]?.arrayValue?.compactMap(\.stringValue),
              let messageID = fields["i"]?.intValue else {
            throw ToolError.invalid("“ref” is malformed.")
        }
        let rfc = fields["h"]?.stringValue ?? ""
        let shared = try await sharedMailboxes(grant)
        let original = shared.first { $0.accountID == accountID && $0.path == path }
        let candidates = (original.map { [$0] } ?? []) + shared.filter { $0.accountID == accountID && $0.path != path }

        var located: (Mailbox, Int)?
        for mailbox in candidates.prefix(40) {
            let found = (try? await host.call(
                "locate",
                [.str(mailbox.accountID), .strList(mailbox.path), .int(messageID), .str(rfc)]
            ))?.number ?? 0
            if found != 0 {
                located = (mailbox, found)
                break
            }
        }
        guard let (mailbox, currentID) = located else {
            if original == nil {
                throw ToolError.notShared("The message's mailbox", integration: .mail)
            }
            throw ToolError(
                .staleReference,
                "The message is no longer in a shared mailbox.",
                remedy: "It may have been deleted or moved to a mailbox that isn't shared. Search again."
            )
        }
        guard isShared(mailbox, ctx.grantStore.grant(.mail)) else {
            throw ToolError.notShared("The message's mailbox", integration: .mail)
        }
        let parts = try await host.call("read_message", [.str(mailbox.accountID), .strList(mailbox.path), .int(currentID)]).items
        guard parts.count == 9 else {
            throw ToolError(.automationFailed, "Mail returned unexpected data.")
        }
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        let body = parts[8].text ?? ""
        let maxChars = try args.int("max_chars", min: 200, max: 200000) ?? 20000
        return ToolOutput([
            "message": .compact([
                "ref": .string(messageRef(mailbox, id: currentID, rfc: parts[0].text ?? rfc)),
                "account": .string(mailbox.accountName),
                "mailbox": .string(mailbox.display),
                "sender": .from(parts[1].text),
                "subject": .from(parts[2].text),
                "date": .from(parts[3].dateValueOrNil.map { DateCodec.iso($0, tz: tz) }),
                "unread": parts[4].flag ? false : true,
                "to": .strings(parts[5].items.compactMap(\.text)),
                "cc": .strings(parts[6].items.compactMap(\.text)),
                "attachments": .strings(parts[7].items.compactMap(\.text)),
                "body": .string(String(body.prefix(maxChars))),
                "truncated": .bool(body.count > maxChars),
            ]),
        ])
    }
}
