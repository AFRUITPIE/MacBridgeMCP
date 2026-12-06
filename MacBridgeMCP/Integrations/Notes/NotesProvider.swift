import AppKit
import Foundation
import os

/// Apple Notes through its scripting interface, from the signed app.
///
/// Grants use keys `account:<id>` (all folders in the account) and `folder:<id>`
/// (that folder and its subfolders). Each note is resolved to its current folder
/// and account before every read or change.
final class NotesProvider: IntegrationProvider {
    static let shared = NotesProvider()
    let integration = Integration.notes
    let privacySettingsURL = Providers.privacyURL("Privacy_Automation")
    private let host: any AppleScriptRunning

    init(
        host: any AppleScriptRunning = AppleScriptHost(
            targetBundleID: "com.apple.Notes",
            appName: "Notes",
            source: NotesScript.source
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

    // MARK: Folder tree

    struct Folder: Sendable, Equatable {
        let id: String
        let name: String
        let parentID: String?
        let accountID: String
        let accountName: String
    }

    struct Tree: Sendable {
        var accounts: [(id: String, name: String)] = []
        var folders: [String: Folder] = [:]
        var order: [String] = []

        func path(_ id: String) -> String {
            var parts: [String] = []
            var current = folders[id]
            var guardCount = 0
            while let folder = current, guardCount < 50 {
                parts.insert(folder.name, at: 0)
                current = folder.parentID.flatMap { folders[$0] }
                guardCount += 1
            }
            return parts.joined(separator: " / ")
        }

        func depth(_ id: String) -> Int {
            var depth = 0
            var current = folders[id]?.parentID
            while let parent = current, depth < 50 {
                depth += 1
                current = folders[parent]?.parentID
            }
            return depth
        }

        /// True if `id` is `ancestorID` or a nested descendant of `ancestorID` via `parentID` links.
        func isDescendant(_ id: String, of ancestorID: String) -> Bool {
            var current: String? = id
            var steps = 0
            while let cursor = current, steps < 50 {
                if cursor == ancestorID { return true }
                current = folders[cursor]?.parentID
                steps += 1
            }
            return false
        }

        /// A folder is shared if its account, itself, or any ancestor is selected.
        func isShared(_ id: String, _ selected: Set<String>) -> Bool {
            guard let folder = folders[id] else { return false }
            if selected.contains("account:\(folder.accountID)") { return true }
            var current: String? = id
            var steps = 0
            while let cursor = current, steps < 50 {
                if selected.contains("folder:\(cursor)") { return true }
                current = folders[cursor]?.parentID
                steps += 1
            }
            return false
        }
    }

    /// Names Notes uses for its Recently Deleted folder (scripting reports the localized name).
    static let recentlyDeletedNames: Set<String> = [
        "Recently Deleted", "Zuletzt gelöscht", "Supprimés récemment", "Eliminados recientemente",
        "Eliminati di recente", "Recentemente apagados", "Onlangs verwijderd", "最近削除した項目",
        "最近删除", "最近刪除", "최근 삭제된 항목", "Ostatnio usunięte", "Недавно удаленные",
        "Nyligen raderade", "Son Silinenler",
    ]

    private let cachedTree = OSAllocatedUnfairLock<(Tree, Date)?>(initialState: nil)

    private func tree(fresh: Bool = false) async throws -> Tree {
        if !fresh, let (cached, timestamp) = cachedTree.withLock({ $0 }),
           Date().timeIntervalSince(timestamp) < 20 {
            return cached
        }
        let descriptor = try await host.call("list_tree")
        var tree = Tree()
        for accountDesc in descriptor.items {
            let parts = accountDesc.items
            guard parts.count == 3, let accountID = parts[0].text else { continue }
            let accountName = parts[1].text ?? "Notes"
            tree.accounts.append((accountID, accountName))
            for folderDesc in parts[2].items {
                let folderParts = folderDesc.items
                guard folderParts.count == 3, let folderID = folderParts[0].text else { continue }
                let parent = folderParts[2].text.flatMap { $0.isEmpty ? nil : $0 }
                let folderName = folderParts[1].text ?? ""
                if parent == nil, Self.recentlyDeletedNames.contains(folderName) { continue }
                if let existing = tree.folders[folderID], existing.parentID != nil, parent == nil { continue }
                if tree.folders[folderID] == nil { tree.order.append(folderID) }
                tree.folders[folderID] = Folder(
                    id: folderID,
                    name: folderName,
                    parentID: parent,
                    accountID: accountID,
                    accountName: accountName
                )
            }
        }
        let snapshot = tree
        cachedTree.withLock { $0 = (snapshot, Date()) }
        return snapshot
    }

    private func invalidateTree() {
        cachedTree.withLock { $0 = nil }
    }

    func resources() async throws -> [ResourceItem] {
        try await requirePermission()
        let tree = try await tree(fresh: true)
        var items: [ResourceItem] = []
        for account in tree.accounts {
            items.append(ResourceItem(id: "account:\(account.id)", title: "All folders in \(account.name)", group: account.name))
            for folderID in tree.order {
                guard let folder = tree.folders[folderID], folder.accountID == account.id else { continue }
                items.append(ResourceItem(
                    id: "folder:\(folderID)",
                    title: folder.name,
                    group: account.name,
                    depth: tree.depth(folderID) + 1,
                    parentID: folder.parentID.map { "folder:\($0)" }
                ))
            }
        }
        return items
    }

    // MARK: Grant checks

    private func sharedFolderIDs(_ tree: Tree, _ grant: IntegrationGrant) -> [String] {
        tree.order.filter { tree.isShared($0, grant.selected) }
    }

    private func folderJSON(_ tree: Tree, _ id: String) -> JSONValue {
        let folder = tree.folders[id]
        return [
            "id": .string(id),
            "name": .string(folder?.name ?? ""),
            "path": .string(tree.path(id)),
            "account": .string(folder?.accountName ?? ""),
        ]
    }

    private func requireFolder(_ id: String, _ tree: Tree, _ grant: IntegrationGrant, what: String = "Folder") throws {
        guard tree.folders[id] != nil else { throw ToolError.stale("\(what) \(id)") }
        guard tree.isShared(id, grant.selected) else { throw ToolError.notShared("That folder", integration: .notes) }
    }

    struct NoteInfo: Sendable {
        let id: String
        let name: String
        let folderID: String
        let folderName: String
        let accountID: String
        let accountName: String
        let modified: Date?
        let created: Date?
        let locked: Bool
    }

    /// Looks up the note's *current* location and checks it against current grants.
    private func resolveNote(_ noteID: String, _ grant: IntegrationGrant) async throws -> (NoteInfo, Tree) {
        guard noteID.hasPrefix("x-coredata://"), noteID.count < 300 else {
            throw ToolError(
                .invalidArgument,
                "“note_id” is not a Notes reference.",
                remedy: "Use a note_id returned by notes_search."
            )
        }
        let descriptor: NSAppleEventDescriptor
        do {
            descriptor = try await host.call("note_info", [.str(noteID)])
        } catch let error as ToolError where error.code == .notFound || error.code == .staleReference {
            throw ToolError.stale("The note")
        }
        let parts = descriptor.items
        guard parts.count == 9 else {
            throw ToolError(.automationFailed, "Notes returned unexpected data.")
        }
        let info = NoteInfo(
            id: parts[0].text ?? noteID,
            name: parts[1].text ?? "",
            folderID: parts[2].text ?? "",
            folderName: parts[3].text ?? "",
            accountID: parts[4].text ?? "",
            accountName: parts[5].text ?? "",
            modified: parts[6].dateValueOrNil,
            created: parts[7].dateValueOrNil,
            locked: parts[8].flag
        )
        var currentTree = try await tree()
        if currentTree.folders[info.folderID] == nil {
            currentTree = try await tree(fresh: true)
        }
        guard currentTree.isShared(info.folderID, grant.selected) else {
            throw ToolError.notShared("This note's folder", integration: .notes)
        }
        return (info, currentTree)
    }

    private func noteJSON(_ info: NoteInfo, _ tree: Tree) -> JSONValue {
        .compact([
            "note_id": .string(info.id),
            "title": .string(info.name),
            "folder": folderJSON(tree, info.folderID),
            "modified": .from(info.modified.map { DateCodec.iso($0, tz: .current) }),
            "created": .from(info.created.map { DateCodec.iso($0, tz: .current) }),
            "locked": info.locked ? true : .null,
        ])
    }

    // MARK: HTML

    static func html(fromText text: String, title: String?) -> String {
        var out = titleHTML(title)
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            out += line.isEmpty ? "<div><br></div>" : "<div>\(NotesMarkdown.escape(line))</div>"
        }
        return out
    }

    private static func titleHTML(_ title: String?) -> String {
        guard let title, !title.isEmpty else { return "" }
        return "<div><h1>\(NotesMarkdown.escape(title))</h1></div>"
    }

    private static func html(_ text: String, title: String? = nil, args: Args) throws -> String {
        if try args.oneOf("format", ["text", "markdown"]) == "markdown" {
            return titleHTML(title) + (try NotesMarkdown.render(text))
        }
        return html(fromText: text, title: title)
    }

    private static let safeTags: Set<String> = [
        "div", "br", "b", "strong", "i", "em", "u", "strike", "s", "span", "font",
        "h1", "h2", "h3", "p", "a", "tt", "code", "pre", "html", "head", "body", "meta", "sup", "sub",
    ]

    private nonisolated(unsafe) static let htmlTagPattern = /<\/?\s*([a-zA-Z0-9]+)/

    /// Returns why a note's HTML can't be safely rewritten, or nil if it can.
    static func unsafeReason(_ html: String, attachments: Int) -> String? {
        if attachments > 0 {
            return "it has \(attachments) attachment\(attachments == 1 ? "" : "s") (images, files, drawings, or links)"
        }
        let lower = html.lowercased()
        if lower.contains("<table") { return "it contains a table" }
        if lower.contains("<ul") || lower.contains("<ol") || lower.contains("<li") {
            return "it contains a list or checklist"
        }
        for match in lower.matches(of: htmlTagPattern) {
            let tag = String(match.output.1)
            if !safeTags.contains(tag) {
                return "it contains formatting (<\(tag)>) that Notes' scripting interface cannot preserve"
            }
        }
        return nil
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let item = Schema.anyObject
        return [
            ToolSpec(
                name: "notes_list_folders",
                integration: .notes,
                access: .read,
                title: "List Notes folders",
                description: "Lists shared Notes folders with their account and full path, so identically named folders can be told apart.",
                input: Schema.object([:]),
                output: Schema.listOutput("folders", item: item, paged: false),
                handler: { [self] args, ctx in try await listFolders(args, ctx) }
            ),
            ToolSpec(
                name: "notes_create_folder",
                integration: .notes,
                access: .write,
                title: "Create Notes folder",
                description: "Creates a folder inside a shared folder, or at the top level of an account whose folders are all shared.",
                input: Schema.object([
                    "name": Schema.string("Folder name"),
                    "parent_folder_id": Schema.string("Shared folder to create it in"),
                    "account_name": Schema.string("Or: account to create a top-level folder in (whole account must be shared)"),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["name"]),
                output: Schema.output(["folder": item], required: ["folder"]),
                handler: { [self] args, ctx in try await createFolder(args, ctx) }
            ),
            ToolSpec(
                name: "notes_search",
                integration: .notes,
                access: .read,
                title: "Search notes",
                description: "Finds notes in shared folders by title (and optionally body text). Results include folder and modification date so notes with the same title can be told apart, plus a short preview. Sorted newest first.",
                input: Schema.object([
                    "query": Schema.string("Text to find. Omit to list recent notes."),
                    "search_body": Schema.boolean("Also search note text (slower; default false)"),
                    "folder_id": Schema.string("Limit to one shared folder (includes its subfolders)"),
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ]),
                output: Schema.listOutput("notes", item: item),
                handler: { [self] args, ctx in try await searchNotes(args, ctx) }
            ),
            ToolSpec(
                name: "notes_get",
                integration: .notes,
                access: .read,
                title: "Get note",
                description: "Returns a note's full content as plain text (or Notes HTML). Locked notes return a “locked” error.",
                input: Schema.object([
                    "note_id": Schema.string("note_id from notes_search"),
                    "format": Schema.string("Default text", enum: ["text", "html"]),
                    "max_chars": Schema.integer("Truncate content (default 20000)", min: 100, max: 200000),
                ], required: ["note_id"]),
                output: Schema.output([
                    "note": item,
                    "content": ["type": "string"],
                    "truncated": ["type": "boolean"],
                ], required: ["note", "content"]),
                handler: { [self] args, ctx in try await getNote(args, ctx) }
            ),
            ToolSpec(
                name: "notes_create",
                integration: .notes,
                access: .write,
                title: "Create note",
                description: "Creates a note in a shared folder from plain text or Markdown. The title becomes the note's first line.",
                input: Schema.object([
                    "folder_id": Schema.string("Shared folder ID"),
                    "title": Schema.string("Note title"),
                    "text": Schema.string("Note body in the selected format"),
                    "format": Schema.string("Body format (default text)", enum: ["text", "markdown"]),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["folder_id", "title"]),
                output: Schema.output(["note": item], required: ["note"]),
                handler: { [self] args, ctx in try await createNote(args, ctx) }
            ),
            ToolSpec(
                name: "notes_append",
                integration: .notes,
                access: .write,
                title: "Append to note",
                description: "Appends plain text or Markdown. To protect formatting, it refuses when the existing note has attachments, tables, lists, checklists, or other formatting the scripting interface cannot preserve. Use idempotency_key so a retry doesn't append twice.",
                input: Schema.object([
                    "note_id": Schema.string("note_id from notes_search"),
                    "text": Schema.string("Content to append"),
                    "format": Schema.string("Body format (default text)", enum: ["text", "markdown"]),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["note_id", "text"]),
                output: Schema.output(["note": item, "appended": ["type": "boolean"]], required: ["note"]),
                handler: { [self] args, ctx in try await appendToNote(args, ctx) }
            ),
            ToolSpec(
                name: "notes_delete",
                integration: .notes,
                access: .delete,
                title: "Delete note",
                description: "Deletes a note in a shared folder. Notes moves it to Recently Deleted, where the user can recover it for 30 days.",
                input: Schema.object(["note_id": Schema.string("note_id")], required: ["note_id"]),
                output: Schema.output(["deleted": ["type": "boolean"], "recoverable": ["type": "boolean"]]),
                handler: { [self] args, ctx in try await deleteNote(args, ctx) }
            ),
            ToolSpec(
                name: "notes_delete_folder",
                integration: .notes,
                access: .delete,
                title: "Delete Notes folder",
                description: "Deletes a shared folder with its subfolders and notes (Notes keeps the notes in Recently Deleted for 30 days). Pass expected_note_count to confirm how many notes will be removed; the call is refused if the count differs.",
                input: Schema.object([
                    "folder_id": Schema.string("Shared folder ID"),
                    "expected_note_count": Schema.integer("Notes you expect in the folder, including subfolders", min: 0),
                ], required: ["folder_id", "expected_note_count"]),
                output: Schema.output(["deleted": ["type": "boolean"], "notes_deleted": ["type": "integer"]]),
                handler: { [self] args, ctx in try await deleteFolder(args, ctx) }
            ),
            ToolSpec(
                name: "notes_move",
                integration: .notes,
                access: .write,
                title: "Move note",
                description: "Moves a note to another folder. Both the current and destination folders must be shared. Moving between accounts gives the note a new note_id.",
                input: Schema.object([
                    "note_id": Schema.string("note_id"),
                    "folder_id": Schema.string("Destination shared folder"),
                ], required: ["note_id", "folder_id"]),
                output: Schema.output([
                    "note": item,
                    "moved": ["type": "boolean"],
                    "note_id_changed": ["type": "boolean"],
                ]),
                idempotent: true,
                handler: { [self] args, ctx in try await moveNote(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func listFolders(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .read)
        try await requirePermission()
        let currentTree = try await tree(fresh: true)
        return ToolOutput(["folders": .array(sharedFolderIDs(currentTree, grant).map { folderJSON(currentTree, $0) })])
    }

    private func createFolder(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .write)
        try await requirePermission()
        let name = try args.requiredString("name")
        guard name.count <= 128 else { throw ToolError.invalid("“name” is too long.") }
        let currentTree = try await tree(fresh: true)

        let kind: String
        let parent: String
        if let parentID = try args.string("parent_folder_id") {
            try requireFolder(parentID, currentTree, grant, what: "Parent folder")
            kind = "folder"
            parent = parentID
        } else if let accountName = try args.string("account_name") {
            let matches = currentTree.accounts.filter { $0.name == accountName }
            guard matches.count == 1 else {
                throw matches.isEmpty
                    ? ToolError(.notFound, "No Notes account named “\(accountName)”.")
                    : ToolError(.ambiguous, "More than one account is named “\(accountName)”.", remedy: "Pass parent_folder_id instead.")
            }
            guard grant.selected.contains("account:\(matches[0].id)") else {
                throw ToolError.notShared("A top-level folder in “\(accountName)”", integration: .notes)
            }
            kind = "account"
            parent = matches[0].id
        } else {
            throw ToolError.invalid("Pass “parent_folder_id” or “account_name”.")
        }

        return try await Idempotent.run(tool: "notes_create_folder", args: args, context: ctx) { _ in
            let folderID = try await host.call("create_folder", [.str(kind), .str(parent), .str(name)]).text ?? ""
            invalidateTree()
            let refreshedTree = try await tree(fresh: true)
            let liveGrant = ctx.grantStore.grant(.notes)
            if !refreshedTree.isShared(folderID, liveGrant.selected) {
                ctx.grantStore.update(.notes) { $0.selected.insert("folder:\(folderID)") }
            }
            return ToolOutput(["folder": folderJSON(refreshedTree, folderID)])
        }
    }

    private func searchNotes(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .read)
        try await requirePermission()
        let currentTree = try await tree()
        var folderIDs = sharedFolderIDs(currentTree, grant)
        if let folderID = try args.string("folder_id") {
            try requireFolder(folderID, currentTree, grant)
            // Walk parentID lineage instead of string-prefixing folder names so identically named
            // folders across different accounts never bleed into each other.
            folderIDs = folderIDs.filter { currentTree.isDescendant($0, of: folderID) }
        }
        guard !folderIDs.isEmpty else {
            throw ToolError(
                .notShared,
                "No Notes folders are shared.",
                remedy: "Ask the user to choose folders in MacBridgeMCP Settings › Notes."
            )
        }
        let descriptor = try await host.call(
            "search_notes",
            [.strList(folderIDs), .str(try args.string("query") ?? ""), .bool(try args.bool("search_body") ?? false)]
        )
        var rows: [(id: String, name: String, folder: String, mod: Date?, locked: Bool)] = descriptor.items.compactMap { row in
            let parts = row.items
            guard parts.count == 5, let id = parts[0].text else { return nil }
            return (id, parts[1].text ?? "", parts[2].text ?? "", parts[3].dateValueOrNil, parts[4].flag)
        }
        rows.sort { ($0.mod ?? .distantPast) > ($1.mod ?? .distantPast) }
        let page = try Paging.page(rows, args: args, limit: args.limit())
        let previews: [String] = page.items.isEmpty
            ? []
            : try await host.call("snippets", [.strList(page.items.map(\.id))]).items.map { $0.text ?? "" }
        let notes: [JSONValue] = page.items.enumerated().map { index, row in
            .compact([
                "note_id": .string(row.id),
                "title": .string(row.name),
                "folder": folderJSON(currentTree, row.folder),
                "modified": .from(row.mod.map { DateCodec.iso($0, tz: .current) }),
                "locked": row.locked ? true : .null,
                "preview": index < previews.count && !previews[index].isEmpty ? .string(previews[index]) : .null,
            ])
        }
        return ToolOutput(.compact([
            "notes": .array(notes),
            "total": .int(rows.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func getNote(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .read)
        try await requirePermission()
        let (info, currentTree) = try await resolveNote(try args.requiredString("note_id"), grant)
        if info.locked {
            throw ToolError(
                .locked,
                "This note is locked with a password.",
                remedy: "The user must unlock it in Notes; MacBridgeMCP cannot read locked notes."
            )
        }
        let parts = try await host.call("get_note", [.str(info.id)]).items
        let asHTML = try args.oneOf("format", ["text", "html"]) == "html"
        let content = (asHTML ? parts.first?.text : parts.dropFirst().first?.text) ?? ""
        let maxChars = try args.int("max_chars", min: 100, max: 200000) ?? 20000
        var note = noteJSON(info, currentTree).objectValue ?? [:]
        let attachments = parts.count > 2 ? parts[2].items.compactMap(\.text) : []
        if !attachments.isEmpty { note["attachments"] = .strings(attachments) }
        return ToolOutput([
            "note": .object(note),
            "content": .string(String(content.prefix(maxChars))),
            "truncated": .bool(content.count > maxChars),
        ])
    }

    private func createNote(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .write)
        try await requirePermission()
        let folderID = try args.requiredString("folder_id")
        try requireFolder(folderID, try await tree(), grant)
        let htmlContent = try Self.html(args.string("text") ?? "", title: args.requiredString("title"), args: args)
        return try await Idempotent.run(tool: "notes_create", args: args, context: ctx) { _ in
            let noteID = try await host.call("create_note", [.str(folderID), .str(htmlContent)]).text ?? ""
            let (info, currentTree) = try await resolveNote(noteID, grant)
            return ToolOutput(["note": noteJSON(info, currentTree)], summary: "Created note.")
        }
    }

    private func appendToNote(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .write)
        try await requirePermission()
        let addition = try Self.html(args.requiredString("text"), args: args)
        let (info, currentTree) = try await resolveNote(try args.requiredString("note_id"), grant)
        if info.locked {
            throw ToolError(.locked, "This note is locked with a password.", remedy: "The user must unlock it in Notes first.")
        }
        return try await Idempotent.run(tool: "notes_append", args: args, context: ctx) { _ in
            let parts = try await host.call("body_for_append", [.str(info.id)]).items
            guard parts.count == 4, let body = parts[0].text, let modified = parts[3].dateValueOrNil else {
                throw ToolError(.automationFailed, "Notes returned unexpected data.")
            }
            let oldText = parts[1].text ?? ""
            if let reason = Self.unsafeReason(body, attachments: parts[2].number ?? 0) {
                throw ToolError(
                    .unsupported,
                    "The note was left unchanged because \(reason), which could be lost when appending through Notes' scripting interface.",
                    remedy: "Create a new note with notes_create (for example “\(info.name) (continued)”), or ask the user to add the text in Notes."
                )
            }
            let newHTML = body + addition
            let result = try await host.call("set_body", [.str(info.id), .str(newHTML), .date(modified)]).items
            let newText = result.first?.text ?? ""
            let intact = newText.hasPrefix(oldText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            let (fresh, refreshedTree) = (try? await resolveNote(info.id, grant)) ?? (info, currentTree)
            return ToolOutput(.compact([
                "note": noteJSON(fresh, refreshedTree),
                "appended": true,
                "warning": intact ? .null : "Notes reformatted the existing text while appending; ask the user to review the note.",
            ]))
        }
    }

    private func deleteNote(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .delete)
        try await requirePermission()
        let (info, _) = try await resolveNote(try args.requiredString("note_id"), grant)
        _ = try await host.call("delete_note", [.str(info.id)])
        return ToolOutput(["deleted": true, "recoverable": true], summary: "Moved to Recently Deleted in Notes.")
    }

    private func deleteFolder(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .delete)
        try await requirePermission()
        let folderID = try args.requiredString("folder_id")
        let currentTree = try await tree(fresh: true)
        try requireFolder(folderID, currentTree, grant)
        let count = try await host.call("count_folder_notes", [.str(folderID)]).number ?? -1
        let expected = try args.requiredInt("expected_note_count", min: 0)
        guard count == expected else {
            throw ToolError(
                .conflict,
                "“\(currentTree.path(folderID))” contains \(count) note\(count == 1 ? "" : "s"), not \(expected). Nothing was deleted.",
                remedy: "Confirm with the user that all \(count) should be deleted, then retry with expected_note_count = \(count)."
            )
        }
        _ = try await host.call("delete_folder", [.str(folderID)])
        invalidateTree()
        ctx.grantStore.update(.notes) { $0.selected.remove("folder:\(folderID)") }
        return ToolOutput(
            ["deleted": true, "notes_deleted": .int(count)],
            summary: "Deleted; the notes are in Recently Deleted in Notes."
        )
    }

    private func moveNote(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.notes, .write)
        try await requirePermission()
        let (info, currentTree) = try await resolveNote(try args.requiredString("note_id"), grant)
        let destination = try args.requiredString("folder_id")
        try requireFolder(destination, currentTree, grant, what: "Destination folder")
        if info.locked {
            throw ToolError(.locked, "Locked notes cannot be moved through MacBridgeMCP.")
        }
        if info.folderID == destination {
            return ToolOutput(["note": noteJSON(info, currentTree), "moved": false])
        }
        let newID = try await host.call("move_note", [.str(info.id), .str(destination)]).text ?? ""
        if newID.isEmpty {
            return ToolOutput(
                ["moved": true, "note_id_changed": true],
                summary: "Moved. The note has a new id; find it with notes_search in the destination folder."
            )
        }
        let (fresh, refreshedTree) = try await resolveNote(newID, grant)
        return ToolOutput([
            "note": noteJSON(fresh, refreshedTree),
            "moved": true,
            "note_id_changed": .bool(newID != info.id),
        ])
    }
}
