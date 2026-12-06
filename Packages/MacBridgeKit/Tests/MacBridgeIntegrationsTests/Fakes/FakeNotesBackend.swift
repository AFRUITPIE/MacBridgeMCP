import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakeNotesBackend: NotesBackend {
    struct State {
        var permission = PermissionState.appNotRunning
        var accounts: [NotesAccount] = []
        var folders: [NotesFolder] = []
        var notes: [NoteContent] = []
        var deletedNotes: [String] = []
        var bodySets = 0
        var nextID = 1
        var clock = Date("2026-12-01T00:00:00Z")
    }

    let state = Mutex(State())

    init(accounts: [NotesAccount], folders: [NotesFolder], notes: [NoteContent]) {
        state.withLock {
            $0.accounts = accounts
            $0.folders = folders
            $0.notes = notes
        }
    }

    func note(_ id: String) -> NoteContent? { state.withLock { $0.notes.first { $0.summary.id == id } } }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func accounts() async throws -> [NotesAccount] { state.withLock(\.accounts) }
    func folders() async throws -> [NotesFolder] { state.withLock(\.folders) }

    func notes(inFolders folderIDs: Set<String>, includeBody: Bool) async throws -> [NoteSummary] {
        state.withLock { state in
            state.notes.filter { folderIDs.contains($0.summary.folderID) }.map { note in
                var summary = note.summary
                summary.body = includeBody ? note.plainText : nil
                return summary
            }
        }
    }

    func note(id: String) async throws -> NoteContent? { note(id) }

    func createFolder(name: String, parentID: String?, accountID: String) async throws -> NotesFolder {
        state.withLock { state in
            let folder = NotesFolder(id: "f-new-\(state.nextID)", name: name, accountID: accountID, parentID: parentID)
            state.nextID += 1
            state.folders.append(folder)
            return folder
        }
    }

    func createNote(html: String, folderID: String) async throws -> String {
        state.withLock { state in
            let id = "n-new-\(state.nextID)"
            state.nextID += 1
            let title = html.firstMatch(of: /<h1>(.*?)<\/h1>/).map { String($0.output.1) } ?? "Untitled"
            state.notes.append(NoteContent(summary: NoteSummary(id: id, title: title, folderID: folderID, modified: state.clock), html: html, plainText: title))
            return id
        }
    }

    func setBody(noteID: String, html: String, expectedModified: Date) async throws -> String {
        try state.withLock { state in
            guard let index = state.notes.firstIndex(where: { $0.summary.id == noteID }) else { throw ToolError.stale("The note") }
            guard state.notes[index].summary.modified == expectedModified else {
                throw ToolError(.conflict, "The note changed while appending.")
            }
            state.bodySets += 1
            state.clock.addTimeInterval(60)
            state.notes[index].html = html
            state.notes[index].plainText += "\n" + html.replacing(/<[^>]+>/, with: "")
            state.notes[index].summary.modified = state.clock
            return state.notes[index].plainText
        }
    }

    func deleteNote(id: String) async throws {
        state.withLock { state in
            state.notes.removeAll { $0.summary.id == id }
            state.deletedNotes.append(id)
        }
    }

    func deleteFolder(id: String) async throws {
        state.withLock { state in
            let tree = NotesTree(accounts: state.accounts, folders: state.folders)
            let subtree = tree.subtree(id)
            state.folders.removeAll { subtree.contains($0.id) }
            state.notes.removeAll { subtree.contains($0.summary.folderID) }
        }
    }

    func moveNote(id: String, toFolder folderID: String) async throws -> String? {
        state.withLock { state in
            guard let index = state.notes.firstIndex(where: { $0.summary.id == id }) else { return nil }
            let fromAccount = state.folders.first { $0.id == state.notes[index].summary.folderID }?.accountID
            let toAccount = state.folders.first { $0.id == folderID }?.accountID
            state.notes[index].summary.folderID = folderID
            if fromAccount != toAccount {
                state.notes[index].summary.id = "\(id)-moved"
            }
            return state.notes[index].summary.id
        }
    }
}
