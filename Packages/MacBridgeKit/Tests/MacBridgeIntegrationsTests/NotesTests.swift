import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

@Suite("Notes")
struct NotesTests {
    let backend: FakeNotesBackend
    let harness: ToolHarness

    static let accounts = [NotesAccount(id: "icloud", name: "iCloud"), NotesAccount(id: "gmail", name: "Gmail")]
    static let folders = [
        NotesFolder(id: "f-recipes", name: "Recipes", accountID: "icloud"),
        NotesFolder(id: "f-desserts", name: "Desserts", accountID: "icloud", parentID: "f-recipes"),
        NotesFolder(id: "f-journal", name: "Journal", accountID: "icloud"),
        NotesFolder(id: "f-work", name: "Notes", accountID: "gmail"),
    ]

    static func note(_ id: String, _ title: String, folder: String, modified: String, html: String? = nil, text: String? = nil,
                     locked: Bool = false, attachments: [String] = []) -> NoteContent {
        let text = text ?? "\(title)\nSome text about \(title.lowercased())."
        return NoteContent(
            summary: NoteSummary(id: id, title: title, folderID: folder, modified: Date(modified), isLocked: locked, preview: text),
            html: html ?? NotesHTML.title(title) + NotesHTML.text("Some text about \(title.lowercased())."),
            plainText: text,
            attachmentNames: attachments
        )
    }

    static let notes = [
        note("n-soup", "Tomato soup", folder: "f-recipes", modified: "2026-11-20T10:00:00Z"),
        note("n-cake", "Chocolate cake", folder: "f-desserts", modified: "2026-11-25T10:00:00Z", text: "Chocolate cake\nUse dark cocoa."),
        note("n-list", "Shopping", folder: "f-recipes", modified: "2026-11-28T10:00:00Z", html: "<div><h1>Shopping</h1></div><ul><li>Eggs</li></ul>"),
        note("n-photo", "Plating", folder: "f-recipes", modified: "2026-11-10T10:00:00Z", attachments: ["plate.jpg"]),
        note("n-secret", "Diary", folder: "f-journal", modified: "2026-11-29T10:00:00Z"),
        note("n-locked", "Passwords", folder: "f-recipes", modified: "2026-11-01T10:00:00Z", locked: true),
        note("n-work", "Standup notes", folder: "f-work", modified: "2026-11-27T10:00:00Z"),
    ]

    static func grants(selected: Set<String> = ["folder:f-recipes", "account:gmail"], deletions: Bool = false) -> Grants {
        var grants = Grants()
        grants[.notes] = IntegrationGrant(enabled: true, writesEnabled: true, deletionsEnabled: deletions, selected: selected)
        return grants
    }

    init() {
        backend = FakeNotesBackend(accounts: Self.accounts, folders: Self.folders, notes: Self.notes)
        harness = ToolHarness(tools: NotesService(backend: backend).tools, grants: Self.grants())
    }

    func ids(_ result: JSONValue) -> [String] {
        result["notes"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
    }

    @Test func sharingAFolderSharesItsSubfolders() async {
        let result = await harness.ok("notes_list_folders")
        #expect(result["folders"]?.arrayValue?.compactMap { $0["path"]?.stringValue } == [
            "Gmail › Notes", "iCloud › Recipes", "iCloud › Recipes › Desserts",
        ])
    }

    @Test func searchIsNewestFirstAndSkipsUnsharedFolders() async {
        let all = await harness.ok("notes_search")
        #expect(ids(all) == ["n-list", "n-work", "n-cake", "n-soup", "n-photo", "n-locked"])
        #expect(all["notes"]?[2]?["folder"] == "iCloud › Recipes › Desserts")
        #expect(all["notes"]?[5]?["locked"] == true)
        #expect(all["notes"]?[5]?["preview"] == nil, "Locked notes have no preview")

        #expect(ids(await harness.ok("notes_search", ["query": "cocoa"])) == [])
        #expect(ids(await harness.ok("notes_search", ["query": "cocoa", "search_body": true])) == ["n-cake"])
        #expect(ids(await harness.ok("notes_search", ["folder_id": "f-desserts"])) == ["n-cake"])
        #expect(ids(await harness.ok("notes_search", ["query": "diary", "search_body": true])) == [])
        #expect(await harness.errorCode("notes_search", ["folder_id": "f-journal"]) == "not_shared")
    }

    @Test func getsTextOrHTML() async {
        let text = await harness.ok("notes_get", ["note_id": "n-cake"])
        #expect(text["content"] == "Chocolate cake\nUse dark cocoa.")
        #expect(text["note"]?["title"] == "Chocolate cake")
        let html = await harness.ok("notes_get", ["note_id": "n-list", "format": "html", "max_chars": 100])
        #expect(html["content"]?.stringValue?.contains("<ul>") == true)
        let photo = await harness.ok("notes_get", ["note_id": "n-photo"])
        #expect(photo["attachments"] == ["plate.jpg"])
        #expect(await harness.errorCode("notes_get", ["note_id": "n-locked"]) == "locked")
        #expect(await harness.errorCode("notes_get", ["note_id": "n-secret"]) == "not_found")
    }

    @Test func createsNotesFromTextAndMarkdown() async throws {
        let created = await harness.ok("notes_create", ["folder_id": "f-desserts", "title": "Pie <3", "text": "Line one\n\nLine two"])
        let id = try #require(created["note"]?["id"]?.stringValue)
        #expect(backend.note(id)?.html == "<div><h1>Pie &lt;3</h1></div><div>Line one</div><div><br></div><div>Line two</div>")

        let markdown = await harness.ok("notes_create", ["folder_id": "f-recipes", "title": "Bread", "format": "markdown", "text": "# Steps\n\n1. **Mix**\n2. Bake [here](https://example.com)"])
        let html = try #require(backend.note(markdown["note"]?["id"]?.stringValue ?? "")?.html)
        #expect(html.contains("<h1>Steps</h1>"))
        #expect(html.contains("<ol><li><p><strong>Mix</strong></p></li>"))
        #expect(html.contains("<a href=\"https://example.com\">here</a>"))
        #expect(await harness.errorCode("notes_create", ["folder_id": "f-journal", "title": "X"]) == "not_shared")
    }

    @Test func markdownDropsUnsafeLinks() throws {
        let html = try NotesHTML.render(markdown: "[click](javascript:alert(1)) and <script>x</script>")
        #expect(!html.contains("javascript:"))
        #expect(!html.contains("<script>"))
    }

    @Test func appendsToPlainNotes() async {
        let result = await harness.ok("notes_append", ["note_id": "n-soup", "text": "Add basil."])
        #expect(result["appended"] == true)
        #expect(result["warning"] == nil)
        #expect(backend.note("n-soup")?.html.hasSuffix("<div>Add basil.</div>") == true)
    }

    @Test func appendRefusesNotesItCouldDamage() async {
        let list = await harness.failure("notes_append", ["note_id": "n-list", "text": "Milk"])
        #expect(list["code"] == "unsupported")
        #expect(list["message"]?.stringValue?.contains("list or checklist") == true)
        #expect(await harness.errorCode("notes_append", ["note_id": "n-photo", "text": "x"]) == "unsupported")
        #expect(await harness.errorCode("notes_append", ["note_id": "n-locked", "text": "x"]) == "locked")
        #expect(backend.state.withLock(\.bodySets) == 0)
    }

    @Test func appendIsIdempotent() async {
        let args: JSONValue = ["note_id": "n-soup", "text": "Once.", "idempotency_key": "a1"]
        await harness.ok("notes_append", args)
        let replay = await harness.ok("notes_append", args)
        #expect(replay["replayed"] == true)
        #expect(backend.state.withLock(\.bodySets) == 1)
    }

    @Test func foldersCreatedAtTheTopLevelNeedAWholeAccount() async throws {
        #expect(await harness.errorCode("notes_create_folder", ["name": "Ideas", "account_name": "iCloud"]) == "not_shared")
        let top = await harness.ok("notes_create_folder", ["name": "Ideas", "account_name": "gmail"])
        #expect(top["path"] == "Gmail › Ideas")
        let nested = await harness.ok("notes_create_folder", ["name": "Soups", "parent_folder_id": "f-recipes"])
        #expect(nested["path"] == "iCloud › Recipes › Soups")
        #expect(await harness.errorCode("notes_create_folder", ["name": "X"]) == "invalid_argument")
        #expect(await harness.errorCode("notes_create_folder", ["name": "X", "parent_folder_id": "f-journal"]) == "not_shared")
    }

    @Test func movesBetweenSharedFolders() async {
        let moved = await harness.ok("notes_move", ["note_id": "n-soup", "folder_id": "f-work"])
        #expect(moved["id_changed"] == true, "Moving across accounts changes the id")
        #expect(moved["note"]?["folder"] == "Gmail › Notes")
        #expect(await harness.errorCode("notes_move", ["note_id": "n-cake", "folder_id": "f-journal"]) == "not_shared")
        #expect(await harness.errorCode("notes_move", ["note_id": "n-cake", "folder_id": "f-desserts"]) == "invalid_argument")
    }

    @Test func deletingNeedsTheDeletionSwitch() async {
        #expect(await harness.errorCode("notes_delete", ["note_id": "n-soup"]) == "read_only")
        let harness = ToolHarness(tools: NotesService(backend: backend).tools, grants: Self.grants(deletions: true))
        let result = await harness.ok("notes_delete", ["note_id": "n-soup"])
        #expect(result["recoverable"] == true)
        #expect(backend.state.withLock(\.deletedNotes) == ["n-soup"])
    }

    @Test func deletingAFolderChecksTheCountAndUnshares() async {
        let harness = ToolHarness(tools: NotesService(backend: backend).tools, grants: Self.grants(selected: ["folder:f-recipes", "folder:f-desserts"], deletions: true))
        let mismatch = await harness.failure("notes_delete_folder", ["folder_id": "f-recipes", "expected_note_count": 1])
        #expect(mismatch["details"]?["note_count"] == 5, "Counts notes in subfolders too")
        await harness.ok("notes_delete_folder", ["folder_id": "f-recipes", "expected_note_count": 5])
        #expect(harness.grants.grant(for: .notes).selected.isEmpty)
    }

    @Test func treeHandlesCyclesAndPaths() {
        let tree = NotesTree(accounts: Self.accounts, folders: [
            NotesFolder(id: "a", name: "A", accountID: "icloud", parentID: "b"),
            NotesFolder(id: "b", name: "B", accountID: "icloud", parentID: "a"),
        ])
        #expect(!tree.isShared("a", ["folder:c"]), "A corrupt cycle terminates")
        #expect(tree.isShared("a", ["account:icloud"]))
        #expect(!tree.path("a").isEmpty)
    }

    @Test func automationPermissionIsCheckedLazily() async {
        // Notes isn't running: tools still try, and the backend reports Automation errors itself.
        await harness.ok("notes_list_folders")
        backend.state.withLock { $0.permission = .denied }
        #expect(await harness.errorCode("notes_list_folders") == "permission_denied")
    }

    @Test func settingsListTheDefaultFolderFirst() async throws {
        let accounts = [NotesAccount(id: "icloud", name: "iCloud", defaultFolderID: "f-notes")]
        let folders = [
            NotesFolder(id: "f-archive", name: "Archive", accountID: "icloud"),
            NotesFolder(id: "f-notes", name: "Notes", accountID: "icloud"),
            NotesFolder(id: "f-ideas", name: "Ideas", accountID: "icloud", parentID: "f-notes"),
            NotesFolder(id: "f-work", name: "Work", accountID: "icloud"),
        ]
        let service = NotesService(backend: FakeNotesBackend(accounts: accounts, folders: folders, notes: []))
        let titles = try await service.resources().map(\.title)
        #expect(titles == ["All Folders", "Notes", "Ideas", "Archive", "Work"])
    }
}
