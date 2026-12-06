public import Foundation

/// Access to Notes. The live implementation sends Apple Events to the Notes app.
public protocol NotesBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func accounts() async throws -> [NotesAccount]
    /// Every folder except Recently Deleted.
    func folders() async throws -> [NotesFolder]
    /// Notes directly in the given folders. `includeBody` adds plain text for body search.
    func notes(inFolders folderIDs: Set<String>, includeBody: Bool) async throws -> [NoteSummary]
    func note(id: String) async throws -> NoteContent?
    func createFolder(name: String, parentID: String?, accountID: String) async throws -> NotesFolder
    /// Returns the new note's ID.
    func createNote(html: String, folderID: String) async throws -> String
    /// Replaces the body unless the note changed after `expectedModified`
    /// (then throws a `conflict` error). Returns the note's new plain text.
    func setBody(noteID: String, html: String, expectedModified: Date) async throws -> String
    func deleteNote(id: String) async throws
    func deleteFolder(id: String) async throws
    /// Returns the note's ID after the move (it changes across accounts), or `nil` if it can't be found.
    func moveNote(id: String, toFolder folderID: String) async throws -> String?
}

public struct NotesAccount: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Where Notes puts new notes when no folder is chosen. Settings lists it first, as Notes does.
    public var defaultFolderID: String?

    public init(id: String, name: String, defaultFolderID: String? = nil) {
        self.id = id
        self.name = name
        self.defaultFolderID = defaultFolderID
    }
}

public struct NotesFolder: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var accountID: String
    /// `nil` for top-level folders.
    public var parentID: String?

    public init(id: String, name: String, accountID: String, parentID: String? = nil) {
        self.id = id
        self.name = name
        self.accountID = accountID
        self.parentID = parentID
    }
}

public struct NoteSummary: Sendable, Equatable {
    public var id: String
    public var title: String
    public var folderID: String
    public var created: Date?
    public var modified: Date?
    public var isLocked: Bool
    /// The start of the text, for search results.
    public var preview: String?
    /// Full plain text, only when requested for body search.
    public var body: String?

    public init(id: String, title: String, folderID: String, created: Date? = nil, modified: Date? = nil, isLocked: Bool = false, preview: String? = nil, body: String? = nil) {
        self.id = id
        self.title = title
        self.folderID = folderID
        self.created = created
        self.modified = modified
        self.isLocked = isLocked
        self.preview = preview
        self.body = body
    }
}

public struct NoteContent: Sendable, Equatable {
    public var summary: NoteSummary
    public var html: String
    public var plainText: String
    public var attachmentNames: [String]

    public init(summary: NoteSummary, html: String, plainText: String, attachmentNames: [String] = []) {
        self.summary = summary
        self.html = html
        self.plainText = plainText
        self.attachmentNames = attachmentNames
    }
}

public enum NotesFormat: String, Sendable, Codable, CaseIterable {
    case text, markdown
}

/// Folder hierarchy and sharing rules. Grants use `account:<id>` (every folder in
/// the account, including ones added later) and `folder:<id>` (the folder and
/// everything inside it).
struct NotesTree: Sendable {
    let accounts: [String: NotesAccount]
    let folders: [String: NotesFolder]

    init(accounts: [NotesAccount], folders: [NotesFolder]) {
        self.accounts = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.folders = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func accountKey(_ id: String) -> String { "account:\(id)" }
    static func folderKey(_ id: String) -> String { "folder:\(id)" }

    func isShared(_ folderID: String, _ selected: Set<String>) -> Bool {
        guard let folder = folders[folderID] else { return false }
        if selected.contains(Self.accountKey(folder.accountID)) { return true }
        var cursor: String? = folderID
        var seen: Set<String> = []
        while let id = cursor, seen.insert(id).inserted {
            if selected.contains(Self.folderKey(id)) { return true }
            cursor = folders[id]?.parentID
        }
        return false
    }

    func sharedFolderIDs(_ selected: Set<String>) -> Set<String> {
        Set(folders.keys.filter { isShared($0, selected) })
    }

    /// The top-level folder that contains this one (or the folder itself).
    func root(_ folderID: String) -> String {
        var current = folderID
        var seen: Set<String> = [folderID]
        while let parent = folders[current]?.parentID, seen.insert(parent).inserted { current = parent }
        return current
    }

    /// The folder and every folder inside it.
    func subtree(_ folderID: String) -> Set<String> {
        var result: Set<String> = [folderID]
        var changed = true
        while changed {
            changed = false
            for folder in folders.values where !result.contains(folder.id) {
                if let parent = folder.parentID, result.contains(parent) {
                    result.insert(folder.id)
                    changed = true
                }
            }
        }
        return result
    }

    /// “Account › Parent › Folder”.
    func path(_ folderID: String) -> String {
        var names: [String] = []
        var cursor: String? = folderID
        var seen: Set<String> = []
        while let id = cursor, let folder = folders[id], seen.insert(id).inserted {
            names.insert(folder.name, at: 0)
            cursor = folder.parentID
        }
        if let account = folders[folderID].flatMap({ accounts[$0.accountID] }) { names.insert(account.name, at: 0) }
        return names.joined(separator: " › ")
    }
}
