import Foundation
import MacBridgeCore

extension NotesService {
    // MARK: Folders

    var listFolders: ToolDefinition {
        ToolDefinition(
            "notes_list_folders",
            title: "List note folders",
            description: "Lists shared Notes folders with their account and full path, so folders with the same name can be told apart.",
            integration: .notes,
            access: .read,
            input: NoInput.self
        ) { _, context in
            let grant = try await ready(context, .read)
            let tree = try await tree()
            let folders = tree.sharedFolderIDs(grant.selected).compactMap { tree.folders[$0] }
                .map { FolderJSON($0, tree: tree) }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            struct Output: Encodable { var folders: [FolderJSON] }
            return try .encoding(Output(folders: folders), summary: plural(folders.count, "shared folder"))
        }
    }

    struct CreateFolderInput: ToolInput {
        var name: String
        var parentFolderId: String?
        var accountName: String?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name
            case parentFolderId = "parent_folder_id"
            case accountName = "account_name"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "name": .string("Folder name.", minLength: 1, maxLength: 200),
            "parent_folder_id": .string("Create inside this shared folder."),
            "account_name": .string("Or: create a top-level folder in this account (the whole account must be shared)."),
            "idempotency_key": .idempotencyKey,
        ], required: ["name"])
    }

    var createFolder: ToolDefinition {
        ToolDefinition(
            "notes_create_folder",
            title: "Create note folder",
            description: "Creates a folder inside a shared folder, or at the top level of an account whose folders are all shared. Pass parent_folder_id or account_name.",
            integration: .notes,
            access: .write,
            input: CreateFolderInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            guard let name = input.name.nonEmpty else { throw ToolError.invalidArgument("“name” must not be blank.") }
            let tree = try await tree()
            let accountID: String
            switch (input.parentFolderId, input.accountName?.nonEmpty) {
            case (let parent?, nil):
                try requireSharedFolder(parent, tree, grant)
                accountID = tree.folders[parent]!.accountID
            case (nil, let accountName?):
                let matches = tree.accounts.values.filter { $0.name.compare(accountName, options: [.caseInsensitive]) == .orderedSame }
                guard matches.count == 1 else {
                    throw matches.isEmpty
                        ? ToolError.notFound("The account “\(accountName)”")
                        : ToolError(.ambiguous, "More than one account is named “\(accountName)”.", remedy: "Pass parent_folder_id instead.")
                }
                guard grant.selected.contains(NotesTree.accountKey(matches[0].id)) else {
                    throw ToolError(.notShared, "Top-level folders can only be created in an account whose folders are all shared.",
                                    remedy: "Pass parent_folder_id of a shared folder, or ask the user to share the whole account.")
                }
                accountID = matches[0].id
            default:
                throw ToolError.invalidArgument("Pass either “parent_folder_id” or “account_name”.")
            }
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                let folder = try await backendCall("Creating the folder") {
                    try await backend.createFolder(name: name, parentID: input.parentFolderId, accountID: accountID)
                }
                let fresh = try await self.tree()
                if !fresh.isShared(folder.id, context.grants[.notes].selected) {
                    context.share(NotesTree.folderKey(folder.id), in: .notes)
                }
                return try .encoding(FolderJSON(folder, tree: fresh), summary: "Created the folder “\(folder.name)”.")
            }
        }
    }

    struct DeleteFolderInput: ToolInput {
        var folderId: String
        var expectedNoteCount: Int

        enum CodingKeys: String, CodingKey, CaseIterable {
            case folderId = "folder_id"
            case expectedNoteCount = "expected_note_count"
        }

        static let schema = Schema.object(nil, [
            "folder_id": .string("The shared folder to delete."),
            "expected_note_count": .integer("How many notes the folder and its subfolders hold. The call is refused if it differs.", min: 0),
        ], required: ["folder_id", "expected_note_count"])
    }

    var deleteFolder: ToolDefinition {
        ToolDefinition(
            "notes_delete_folder",
            title: "Delete note folder",
            description: "Deletes a shared folder with its subfolders and notes (Notes keeps the notes in Recently Deleted for 30 days). Confirm with the user, and pass expected_note_count so the call is refused if the folder changed.",
            integration: .notes,
            access: .delete,
            input: DeleteFolderInput.self
        ) { input, context in
            let grant = try await ready(context, .delete)
            let tree = try await tree()
            try requireSharedFolder(input.folderId, tree, grant)
            let subtree = tree.subtree(input.folderId)
            let count = try await backendCall("Counting notes") { try await backend.notes(inFolders: subtree, includeBody: false) }
                .filter { subtree.contains($0.folderID) }.count
            guard count == input.expectedNoteCount else {
                throw ToolError(
                    .conflict,
                    "The folder holds \(plural(count, "note")), not \(input.expectedNoteCount).",
                    remedy: "Tell the user how many notes will be deleted, then retry with expected_note_count \(count).",
                    details: ["note_count": .int(count)]
                )
            }
            try await backendCall("Deleting the folder") { try await backend.deleteFolder(id: input.folderId) }
            for id in subtree { context.unshare(NotesTree.folderKey(id), in: .notes) }
            struct Output: Encodable { var deleted: Bool; var deletedNoteCount: Int; var recoverable: Bool }
            return try .encoding(Output(deleted: true, deletedNoteCount: count, recoverable: true),
                                 summary: "Deleted the folder and moved \(plural(count, "note")) to Recently Deleted.")
        }
    }

    // MARK: Reading

    struct SearchInput: ToolInput {
        var query: String?
        var searchBody: Bool?
        var folderId: String?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case query
            case searchBody = "search_body"
            case folderId = "folder_id"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "query": .string("Text to find in note titles. Omit to list recent notes.", maxLength: 200),
            "search_body": .boolean("Also search the note text (slower; default false)."),
            "folder_id": .string("Only this shared folder and its subfolders."),
            "limit": .limit,
            "cursor": .cursor,
        ])
    }

    var search: ToolDefinition {
        ToolDefinition(
            "notes_search",
            title: "Search notes",
            description: "Finds notes in shared folders by title (and optionally text). Results include the folder and modification date so notes with the same title can be told apart, plus a short preview. Newest first.",
            integration: .notes,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let tree = try await tree()
            var folders = tree.sharedFolderIDs(grant.selected)
            if let folderID = input.folderId {
                try requireSharedFolder(folderID, tree, grant)
                folders = tree.subtree(folderID).intersection(folders)
            }
            let query = input.query?.nonEmpty
            let searchBody = query != nil && (input.searchBody ?? false)
            var notes = folders.isEmpty ? [] : try await backendCall("Searching notes") {
                try await backend.notes(inFolders: folders, includeBody: searchBody)
            }
            notes.removeAll { !folders.contains($0.folderID) }
            if let query {
                notes.removeAll { !($0.title.matches(query) || (searchBody && !$0.isLocked && $0.body.matches(query))) }
            }
            notes.sort { ($0.modified ?? .distantPast, $1.id) > ($1.modified ?? .distantPast, $0.id) }
            let page = try Paging.page(notes, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var notes: [NoteJSON]; var total: Int; var nextCursor: String? }
            let zone = context.environment.timeZone
            return try .encoding(
                Output(notes: page.items.map { NoteJSON($0, tree: tree, zone: zone) }, total: page.total, nextCursor: page.nextCursor),
                summary: folders.isEmpty ? "No Notes folders are shared." : "\(plural(page.total, "note")) found."
            )
        }
    }

    enum ContentFormat: String, Decodable, CaseIterable { case text, html }

    struct GetInput: ToolInput {
        var noteId: String
        var format: ContentFormat?
        var maxChars: Int?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case noteId = "note_id"
            case format
            case maxChars = "max_chars"
        }

        static let schema = Schema.object(nil, [
            "note_id": .string("The note id from notes_search."),
            "format": .string("text (default) or html (Notes' own HTML).", oneOf: ContentFormat.allCases.map(\.rawValue)),
            "max_chars": .integer("Cut the content after this many characters (default 20000).", min: 100, max: 200_000),
        ], required: ["note_id"])
    }

    var get: ToolDefinition {
        ToolDefinition(
            "notes_get",
            title: "Get note",
            description: "Returns a note's content as plain text (or Notes HTML). Locked notes return a “locked” error.",
            integration: .notes,
            access: .read,
            input: GetInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let tree = try await tree()
            let note = try await sharedNote(input.noteId, tree, grant)
            guard !note.summary.isLocked else { throw Self.lockedError() }
            let format = input.format ?? .text
            let content = TruncatedText(format == .html ? note.html : note.plainText, limit: input.maxChars ?? Self.defaultMaxChars)
            struct Output: Encodable {
                var note: NoteJSON
                var format: String
                var content: String
                var truncated: Bool?
                var attachments: [String]?
            }
            return try .encoding(Output(
                note: NoteJSON(note.summary, tree: tree, zone: context.environment.timeZone, preview: false),
                format: format.rawValue,
                content: content?.text ?? "",
                truncated: content?.truncated == true ? true : nil,
                attachments: note.attachmentNames.isEmpty ? nil : note.attachmentNames
            ))
        }
    }

    // MARK: Writing

    struct CreateInput: ToolInput {
        var folderId: String
        var title: String
        var text: String?
        var format: NotesFormat?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case folderId = "folder_id"
            case title, text, format
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "folder_id": .string("A shared folder from notes_list_folders."),
            "title": .string("The note's title (its first line).", minLength: 1, maxLength: 500),
            "text": .string("The note's body.", maxLength: 200_000),
            "format": .string("text (default) or markdown.", oneOf: NotesFormat.allCases.map(\.rawValue)),
            "idempotency_key": .idempotencyKey,
        ], required: ["folder_id", "title"])
    }

    var create: ToolDefinition {
        ToolDefinition(
            "notes_create",
            title: "Create note",
            description: "Creates a note in a shared folder from plain text or Markdown. The title becomes the note's first line.",
            integration: .notes,
            access: .write,
            input: CreateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            guard let title = input.title.nonEmpty else { throw ToolError.invalidArgument("“title” must not be blank.") }
            let html = NotesHTML.title(title) + (try NotesHTML.body(input.text ?? "", format: input.format ?? .text))
            let tree = try await tree()
            try requireSharedFolder(input.folderId, tree, grant)
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                let id = try await backendCall("Creating the note") { try await backend.createNote(html: html, folderID: input.folderId) }
                let note = try await sharedNote(id, tree, grant)
                struct Output: Encodable { var note: NoteJSON }
                return try .encoding(Output(note: NoteJSON(note.summary, tree: tree, zone: context.environment.timeZone, preview: false)),
                                     summary: "Created “\(note.summary.title)”.")
            }
        }
    }

    struct AppendInput: ToolInput {
        var noteId: String
        var text: String
        var format: NotesFormat?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case noteId = "note_id"
            case text, format
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "note_id": .string("The note id from notes_search."),
            "text": .string("Text to add at the end.", minLength: 1, maxLength: 200_000),
            "format": .string("text (default) or markdown.", oneOf: NotesFormat.allCases.map(\.rawValue)),
            "idempotency_key": .idempotencyKey,
        ], required: ["note_id", "text"])
    }

    var append: ToolDefinition {
        ToolDefinition(
            "notes_append",
            title: "Append to note",
            description: "Appends plain text or Markdown to a note. To protect formatting, it refuses when the note has attachments, tables, lists, checklists or other formatting the scripting interface can't preserve. Pass idempotency_key so a retry doesn't append twice.",
            integration: .notes,
            access: .write,
            input: AppendInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let addition = try NotesHTML.body(input.text, format: input.format ?? .text)
            let tree = try await tree()
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                let note = try await sharedNote(input.noteId, tree, grant)
                guard !note.summary.isLocked else { throw Self.lockedError() }
                if let reason = NotesHTML.unsafeReason(note.html, attachmentCount: note.attachmentNames.count) {
                    throw ToolError(
                        .unsupported,
                        "The note was left unchanged because \(reason), which could be lost when appending through Notes' scripting interface.",
                        remedy: "Create a new note with notes_create (such as “\(note.summary.title) (continued)”), or ask the user to add the text in Notes."
                    )
                }
                guard let modified = note.summary.modified else {
                    throw ToolError(.automationFailed, "Notes didn't report when the note was last changed, so appending isn't safe.")
                }
                let newText = try await backendCall("Appending to the note") {
                    try await backend.setBody(noteID: note.summary.id, html: note.html + addition, expectedModified: modified)
                }
                let original = note.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                let intact = newText.hasPrefix(original.prefix(200))
                let fresh = (try? await sharedNote(note.summary.id, tree, grant))?.summary ?? note.summary
                return ToolResult(structured: .compact([
                    "note": try JSONValue(encodingSnakeCase: NoteJSON(fresh, tree: tree, zone: context.environment.timeZone, preview: false)),
                    "appended": true,
                    "warning": intact ? .null : "Notes reformatted the existing text while appending; ask the user to review the note.",
                ]), summary: "Appended to “\(fresh.title)”.")
            }
        }
    }

    struct MoveInput: ToolInput {
        var noteId: String
        var folderId: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case noteId = "note_id"
            case folderId = "folder_id"
        }

        static let schema = Schema.object(nil, [
            "note_id": .string("The note to move."),
            "folder_id": .string("The shared destination folder."),
        ], required: ["note_id", "folder_id"])
    }

    var move: ToolDefinition {
        ToolDefinition(
            "notes_move",
            title: "Move note",
            description: "Moves a note to another folder. Both folders must be shared. Moving between accounts gives the note a new note_id.",
            integration: .notes,
            access: .write,
            input: MoveInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let tree = try await tree()
            let note = try await sharedNote(input.noteId, tree, grant)
            try requireSharedFolder(input.folderId, tree, grant)
            guard note.summary.folderID != input.folderId else {
                throw ToolError.invalidArgument("The note is already in that folder.")
            }
            guard !note.summary.isLocked else { throw Self.lockedError() }
            let newID = try await backendCall("Moving the note") { try await backend.moveNote(id: note.summary.id, toFolder: input.folderId) }
            guard let newID, let moved = try? await sharedNote(newID, tree, grant) else {
                throw ToolError(.automationFailed, "Notes moved the note but its new id couldn't be found.",
                                remedy: "Search the destination folder with notes_search.")
            }
            struct Output: Encodable { var note: NoteJSON; var idChanged: Bool }
            return try .encoding(Output(note: NoteJSON(moved.summary, tree: tree, zone: context.environment.timeZone, preview: false), idChanged: newID != note.summary.id),
                                 summary: "Moved “\(moved.summary.title)” to \(tree.path(input.folderId)).")
        }
    }

    struct DeleteInput: ToolInput {
        var noteId: String
        enum CodingKeys: String, CodingKey, CaseIterable { case noteId = "note_id" }
        static let schema = Schema.object(nil, ["note_id": .string("The note to delete.")], required: ["note_id"])
    }

    var delete: ToolDefinition {
        ToolDefinition(
            "notes_delete",
            title: "Delete note",
            description: "Deletes a note in a shared folder. Notes moves it to Recently Deleted, where the user can recover it for 30 days.",
            integration: .notes,
            access: .delete,
            input: DeleteInput.self
        ) { input, context in
            let grant = try await ready(context, .delete)
            let note = try await sharedNote(input.noteId, try await tree(), grant)
            try await backendCall("Deleting the note") { try await backend.deleteNote(id: note.summary.id) }
            struct Output: Encodable { var deleted: Bool; var recoverable: Bool }
            return try .encoding(Output(deleted: true, recoverable: true), summary: "Moved “\(note.summary.title)” to Recently Deleted in Notes.")
        }
    }
}
