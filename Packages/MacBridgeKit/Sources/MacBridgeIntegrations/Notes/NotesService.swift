public import Foundation
public import MacBridgeCore

/// Notes tools over a ``NotesBackend``.
public struct NotesService: IntegrationService {
    public let backend: any NotesBackend
    public var integration: Integration { .notes }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Automation") }

    static let defaultMaxChars = 20_000

    public init(backend: any NotesBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }

    public func resources() async throws -> [ShareableResource] {
        let tree = NotesTree(accounts: try await backend.accounts(), folders: try await backend.folders())
        var resources: [ShareableResource] = []
        for account in tree.accounts.values.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            resources.append(ShareableResource(id: NotesTree.accountKey(account.id), title: String(localized: "All Folders"), group: account.name))
            // The default folder comes first, as in Notes; the rest are alphabetical.
            let folders = tree.folders.values.filter { $0.accountID == account.id }
                .sorted { a, b in
                    let (aDefault, bDefault) = (tree.root(a.id) == account.defaultFolderID, tree.root(b.id) == account.defaultFolderID)
                    if aDefault != bDefault { return aDefault }
                    return tree.path(a.id).localizedStandardCompare(tree.path(b.id)) == .orderedAscending
                }
            for folder in folders {
                resources.append(ShareableResource(
                    id: NotesTree.folderKey(folder.id), title: folder.name, group: account.name,
                    parentID: folder.parentID.map(NotesTree.folderKey) ?? NotesTree.accountKey(account.id)
                ))
            }
        }
        return resources
    }

    public var tools: [ToolDefinition] {
        [listFolders, createFolder, search, get, create, append, move, delete, deleteFolder]
    }

    // MARK: Shared steps

    func ready(_ context: ToolContext, _ access: Access) async throws -> IntegrationGrant {
        let grant = try context.require(.notes, access)
        try await backend.permission().require(for: .notes)
        return grant
    }

    func tree() async throws -> NotesTree {
        try await backendCall("Reading Notes folders") {
            NotesTree(accounts: try await backend.accounts(), folders: try await backend.folders())
        }
    }

    func requireSharedFolder(_ id: String, _ tree: NotesTree, _ grant: IntegrationGrant) throws(ToolError) {
        guard tree.folders[id] != nil else {
            // Don't reveal whether an unshared folder exists.
            throw .notShared("The folder “\(id)”", in: .notes)
        }
        guard tree.isShared(id, grant.selected) else { throw .notShared("The folder “\(id)”", in: .notes) }
    }

    /// A note in a shared folder.
    func sharedNote(_ id: String, _ tree: NotesTree, _ grant: IntegrationGrant) async throws -> NoteContent {
        let note = try await backendCall("Reading the note") { try await backend.note(id: id) }
        guard let note, tree.isShared(note.summary.folderID, grant.selected) else { throw ToolError.notFound("The note") }
        return note
    }

    static func lockedError() -> ToolError {
        ToolError(.locked, "This note is locked with a password.", remedy: "The user must unlock it in Notes; MacBridgeMCP can't read or change locked notes.")
    }
}

// MARK: - Output

struct NoteJSON: Encodable {
    var id: String
    var title: String
    var folderId: String
    var folder: String
    var modified: String?
    var created: String?
    var locked: Bool?
    var preview: String?

    init(_ note: NoteSummary, tree: NotesTree, zone: TimeZone, preview: Bool = true) {
        id = note.id
        title = note.title
        folderId = note.folderID
        folder = tree.path(note.folderID)
        modified = note.modified.map { DateOutput.instant($0, in: zone) }
        created = note.created.map { DateOutput.instant($0, in: zone) }
        locked = note.isLocked ? true : nil
        self.preview = preview && !note.isLocked ? note.preview.flatMap { TruncatedText($0, limit: 160)?.text } : nil
    }
}

struct FolderJSON: Encodable {
    var id: String
    var name: String
    var path: String
    var account: String
    var parentId: String?

    init(_ folder: NotesFolder, tree: NotesTree) {
        id = folder.id
        name = folder.name
        path = tree.path(folder.id)
        account = tree.accounts[folder.accountID]?.name ?? ""
        parentId = folder.parentID
    }
}
