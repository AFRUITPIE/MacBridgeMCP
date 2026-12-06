public import Foundation
import MacBridgeCore
public import MacBridgeIntegrations

/// Notes through Apple Events. Notes has no other API.
public struct LiveNotesBackend: NotesBackend {
    private let host = AppleScriptHost(bundleID: "com.apple.Notes", appName: "Notes", source: NotesScript.source)

    public init() {}

    public func permission() async -> PermissionState { await host.permission(prompt: false) }
    public func requestPermission() async -> PermissionState { await host.permission(prompt: true) }

    public func accounts() async throws -> [NotesAccount] { NotesParsing.tree(try await host.call("list_tree")).accounts }
    public func folders() async throws -> [NotesFolder] { NotesParsing.tree(try await host.call("list_tree")).folders }

    public func notes(inFolders folderIDs: Set<String>, includeBody: Bool) async throws -> [NoteSummary] {
        let result = try await host.call("list_notes", [.texts(folderIDs.sorted()), .flag(includeBody)])
        return result.elements.compactMap(NotesParsing.summary)
    }

    public func note(id: String) async throws -> NoteContent? {
        do {
            return NotesParsing.content(try await host.call("get_note", [.text(id)]))
        } catch let error as ToolError where error.code == .notFound || error.code == .staleReference {
            return nil
        }
    }

    public func createFolder(name: String, parentID: String?, accountID: String) async throws -> NotesFolder {
        let id = try await host.call("create_folder", [.text(parentID == nil ? "account" : "folder"), .text(parentID ?? accountID), .text(name)]).string
        guard let id else { throw ToolError(.automationFailed, "Notes didn't return the new folder.") }
        return NotesFolder(id: id, name: name, accountID: accountID, parentID: parentID)
    }

    public func createNote(html: String, folderID: String) async throws -> String {
        guard let id = try await host.call("create_note", [.text(folderID), .text(html)]).string else {
            throw ToolError(.automationFailed, "Notes didn't return the new note.")
        }
        return id
    }

    public func setBody(noteID: String, html: String, expectedModified: Date) async throws -> String {
        try await host.call("set_body", [.text(noteID), .text(html), .date(expectedModified)]).string ?? ""
    }

    public func deleteNote(id: String) async throws { _ = try await host.call("delete_note", [.text(id)]) }
    public func deleteFolder(id: String) async throws { _ = try await host.call("delete_folder", [.text(id)]) }

    public func moveNote(id: String, toFolder folderID: String) async throws -> String? {
        try await host.call("move_note", [.text(id), .text(folderID)]).string?.nonEmptyValue
    }
}

/// Decodes script results. Internal for tests.
enum NotesParsing {
    /// `{{accountID, name, {{folderID, name, parentID, isTrash}, …}, defaultFolderID}, …}`
    static func tree(_ result: NSAppleEventDescriptor) -> (accounts: [NotesAccount], folders: [NotesFolder]) {
        var accounts: [NotesAccount] = []
        var folders: [NotesFolder] = []
        for account in result.elements {
            guard let id = account[0]?.string, let name = account[1]?.string else { continue }
            accounts.append(NotesAccount(id: id, name: name, defaultFolderID: account[3]?.string?.nonEmptyValue))
            for folder in account[2]?.elements ?? [] {
                guard let folderID = folder[0]?.string, let folderName = folder[1]?.string, folder[3]?.bool != true else { continue }
                folders.append(NotesFolder(id: folderID, name: folderName, accountID: id, parentID: folder[2]?.string?.nonEmptyValue))
            }
        }
        return (accounts, folders)
    }

    /// `{id, name, folderID, created, modified, locked, plaintext or missing}`
    static func summary(_ row: NSAppleEventDescriptor) -> NoteSummary? {
        guard let id = row[0]?.string, let folderID = row[2]?.string else { return nil }
        let body = row[6]?.string
        return NoteSummary(
            id: id, title: row[1]?.string ?? "", folderID: folderID, created: row[3]?.date, modified: row[4]?.date,
            isLocked: row[5]?.bool ?? false, preview: body.map { String($0.prefix(160)) }, body: body
        )
    }

    /// `{summary row, html, plaintext, attachment names}`
    static func content(_ result: NSAppleEventDescriptor) -> NoteContent? {
        guard let summary = result[0].flatMap(summary) else { return nil }
        return NoteContent(summary: summary, html: result[1]?.string ?? "", plainText: result[2]?.string ?? "", attachmentNames: result[3]?.strings ?? [])
    }
}

// Handlers for Notes. Every user value arrives as a handler parameter; nothing is
// concatenated into this source. Custom errors: 1001 not found, 1002 locked, 1003 changed.
enum NotesScript {
    static let source = #"""
on list_tree()
	tell application "Notes"
		set out to {}
		repeat with a in accounts
			set trashId to ""
			try
				-- Recently Deleted is the account's default trash; its name is localized.
				set trashId to id of (first folder of a whose name is "Recently Deleted")
			end try
			set defaultId to ""
			try
				set defaultId to id of default folder of a
			end try
			set fl to {}
			repeat with f in folders of a
				set fl to fl & my walk(f, "", trashId)
			end repeat
			set end of out to {id of a, name of a, fl, defaultId}
		end repeat
		return out
	end tell
end list_tree

on walk(f, parentId, trashId)
	tell application "Notes"
		set fid to id of f
		set r to {{fid, name of f, parentId, fid is trashId}}
		try
			repeat with sf in folders of f
				set r to r & my walk(sf, fid, trashId)
			end repeat
		end try
		return r
	end tell
end walk

on note_ref(nid)
	tell application "Notes"
		try
			set n to note id nid
			get id of n
			return n
		on error
			error "The note wasn't found." number 1001
		end try
	end tell
end note_ref

on list_notes(folderIds, withBody)
	tell application "Notes"
		set out to {}
		repeat with fid in folderIds
			try
				set fidText to fid as text
				set f to folder id fidText
				-- Bulk property reads: one Apple Event per property, not per note.
				set nids to id of every note of f
				set nnames to name of every note of f
				set ncreated to creation date of every note of f
				set nmods to modification date of every note of f
				set nlocks to password protected of every note of f
				if withBody then
					set ntexts to plaintext of every note of f
				end if
				repeat with i from 1 to count of nids
					set t to missing value
					if withBody and not (item i of nlocks) then set t to item i of ntexts
					set end of out to {item i of nids, item i of nnames, fidText, item i of ncreated, item i of nmods, item i of nlocks, t}
				end repeat
			end try
		end repeat
		return out
	end tell
end list_notes

on get_note(nid)
	tell application "Notes"
		set n to my note_ref(nid)
		set row to {id of n, name of n, id of container of n, creation date of n, modification date of n, password protected of n, missing value}
		if password protected of n then error "This note is locked with a password." number 1002
		set attNames to {}
		try
			set attNames to name of every attachment of n
		end try
		return {row, body of n, plaintext of n, attNames}
	end tell
end get_note

on set_body(nid, html, expectedMod)
	tell application "Notes"
		set n to my note_ref(nid)
		if password protected of n then error "This note is locked with a password." number 1002
		if modification date of n is not expectedMod then error "The note changed since it was read." number 1003
		set body of n to html
		return plaintext of n
	end tell
end set_body

on create_note(fid, html)
	tell application "Notes"
		set n to make new note at folder id fid with properties {body:html}
		return id of n
	end tell
end create_note

on move_note(nid, fid)
	tell application "Notes"
		set n to my note_ref(nid)
		set f to folder id fid
		set oldName to name of n
		move n to f
		try
			set n2 to note id nid
			get id of n2
			return nid
		on error
			-- Moving across accounts makes a copy with a new id.
			set candidates to (every note of f whose name is oldName)
			if (count of candidates) is 1 then return id of item 1 of candidates
			return ""
		end try
	end tell
end move_note

on delete_note(nid)
	tell application "Notes"
		delete my note_ref(nid)
	end tell
	return true
end delete_note

on delete_folder(fid)
	tell application "Notes"
		try
			set f to folder id fid
			get id of f
		on error
			error "The folder wasn't found." number 1001
		end try
		delete f
	end tell
	return true
end delete_folder

on create_folder(parentKind, parentId, folderName)
	tell application "Notes"
		if parentKind is "account" then
			set p to account id parentId
		else
			set p to folder id parentId
		end if
		set f to make new folder at p with properties {name:folderName}
		return id of f
	end tell
end create_folder
"""#
}
