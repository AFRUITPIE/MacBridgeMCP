// AppleScript handlers for Notes. Every user-provided value arrives as a handler
// parameter; nothing is ever concatenated into this source.
// Custom errors: 1001 = not found, 1002 = locked, 1003 = changed concurrently.

enum NotesScript {
    static let source = #"""
on list_tree()
	tell application "Notes"
		set out to {}
		repeat with a in accounts
			set fl to {}
			repeat with f in folders of a
				set fl to fl & my walk(f, "")
			end repeat
			set end of out to {id of a, name of a, fl}
		end repeat
		return out
	end tell
end list_tree

on walk(f, parentId)
	tell application "Notes"
		set fid to id of f
		set r to {{fid, name of f, parentId}}
		try
			repeat with sf in folders of f
				set r to r & my walk(sf, fid)
			end repeat
		end try
		return r
	end tell
end walk

on account_of(x)
	tell application "Notes"
		repeat 50 times
			if class of x is account then return x
			set x to container of x
		end repeat
	end tell
	error "Could not determine the note's account" number 1001
end account_of

on get_note_ref(nid)
	tell application "Notes"
		try
			set n to note id nid
			get id of n
			return n
		on error
			error "Note not found" number 1001
		end try
	end tell
end get_note_ref

on note_info(nid)
	tell application "Notes"
		set n to my get_note_ref(nid)
		set c to container of n
		set acc to my account_of(c)
		return {id of n, name of n, id of c, name of c, id of acc, name of acc, modification date of n, creation date of n, password protected of n}
	end tell
end note_info

on search_notes(folderIds, q, inBody)
	tell application "Notes"
		set out to {}
		repeat with fid in folderIds
			try
				set fidText to fid as text
				set f to folder id fidText
				if q is "" then
					set nids to id of every note of f
					set nnames to name of every note of f
					set nmods to modification date of every note of f
					set nlocks to password protected of every note of f
				else if inBody then
					set nids to id of (every note of f whose name contains q or plaintext contains q)
					set nnames to name of (every note of f whose name contains q or plaintext contains q)
					set nmods to modification date of (every note of f whose name contains q or plaintext contains q)
					set nlocks to password protected of (every note of f whose name contains q or plaintext contains q)
				else
					set nids to id of (every note of f whose name contains q)
					set nnames to name of (every note of f whose name contains q)
					set nmods to modification date of (every note of f whose name contains q)
					set nlocks to password protected of (every note of f whose name contains q)
				end if
				repeat with i from 1 to count of nids
					set end of out to {item i of nids, item i of nnames, fidText, item i of nmods, item i of nlocks}
				end repeat
			end try
		end repeat
		return out
	end tell
end search_notes

on snippets(nids)
	tell application "Notes"
		set out to {}
		repeat with nid in nids
			try
				set n to note id (nid as text)
				if password protected of n then
					set end of out to ""
				else
					set t to plaintext of n
					if length of t > 160 then set t to text 1 thru 160 of t
					set end of out to t
				end if
			on error
				set end of out to ""
			end try
		end repeat
		return out
	end tell
end snippets

on get_note(nid)
	tell application "Notes"
		set n to my get_note_ref(nid)
		if password protected of n then error "This note is locked with a password" number 1002
		set attNames to {}
		try
			set attNames to name of every attachment of n
		end try
		return {body of n, plaintext of n, attNames}
	end tell
end get_note

on body_for_append(nid)
	tell application "Notes"
		set n to my get_note_ref(nid)
		if password protected of n then error "This note is locked with a password" number 1002
		set ac to 0
		try
			set ac to count of attachments of n
		end try
		return {body of n, plaintext of n, ac, modification date of n}
	end tell
end body_for_append

on set_body(nid, html, expectedMod)
	tell application "Notes"
		set n to my get_note_ref(nid)
		if modification date of n is not expectedMod then error "The note changed while appending" number 1003
		set body of n to html
		return {plaintext of n, modification date of n}
	end tell
end set_body

on create_note(fid, html)
	tell application "Notes"
		set f to folder id fid
		set n to make new note at f with properties {body:html}
		return id of n
	end tell
end create_note

on move_note(nid, fid)
	tell application "Notes"
		set n to my get_note_ref(nid)
		set f to folder id fid
		set oldName to name of n
		move n to f
		try
			set n2 to note id nid
			get id of n2
			return nid
		on error
			-- Moving across accounts creates a new note with a new id.
			set cands to (every note of f whose name is oldName)
			if (count of cands) is 1 then return id of item 1 of cands
			return ""
		end try
	end tell
end move_note

on count_folder_notes(fid)
	tell application "Notes"
		set f to folder id fid
		set c to count of notes of f
		repeat with sf in folders of f
			set c to c + (my count_folder_notes(id of sf))
		end repeat
		return c
	end tell
end count_folder_notes

on delete_note(nid)
	tell application "Notes"
		set n to my get_note_ref(nid)
		delete n
	end tell
	return true
end delete_note

on delete_folder(fid)
	tell application "Notes"
		delete folder id fid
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
