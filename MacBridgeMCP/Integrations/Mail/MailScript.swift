// AppleScript handlers for Mail (read-only). All user values arrive as parameters.
// Mailboxes are addressed as an account id plus a list of mailbox names from the top.
// Custom errors: 1001 = not found.

enum MailScript {
    static let source = #"""
on list_tree()
	tell application "Mail"
		set out to {}
		repeat with a in accounts
			set tops to {}
			repeat with mb in mailboxes of a
				set isTop to true
				try
					if class of (container of mb) is mailbox then set isTop to false
				end try
				if isTop then set tops to tops & my walk(mb, {})
			end repeat
			set end of out to {id of a, name of a, tops}
		end repeat
		return out
	end tell
end list_tree

on walk(mb, prefix)
	tell application "Mail"
		set p to prefix & {name of mb}
		set r to {p}
		try
			repeat with sub in mailboxes of mb
				set r to r & my walk(sub, p)
			end repeat
		end try
		return r
	end tell
end walk

on mb_ref(aid, comps)
	tell application "Mail"
		try
			set a to first account whose id is aid
			set m to mailbox (item 1 of comps) of a
			repeat with i from 2 to count of comps
				set m to mailbox (item i of comps) of m
			end repeat
			get name of m
			return m
		on error
			error "Mailbox not found" number 1001
		end try
	end tell
end mb_ref

on search(aid, comps, senderQ, subjectQ, d1, d2)
	tell application "Mail"
		set m to my mb_ref(aid, comps)
		-- Bulk property fetches avoid sending 2N Apple Events for large mailboxes.
		-- Mail treats `contains ""` as false, so empty filters are omitted.
		if senderQ is "" and subjectQ is "" then
			set ids to id of (messages of m whose date received ≥ d1 and date received < d2)
			set ds to date received of (messages of m whose date received ≥ d1 and date received < d2)
		else if subjectQ is "" then
			set ids to id of (messages of m whose sender contains senderQ and date received ≥ d1 and date received < d2)
			set ds to date received of (messages of m whose sender contains senderQ and date received ≥ d1 and date received < d2)
		else if senderQ is "" then
			set ids to id of (messages of m whose subject contains subjectQ and date received ≥ d1 and date received < d2)
			set ds to date received of (messages of m whose subject contains subjectQ and date received ≥ d1 and date received < d2)
		else
			set ids to id of (messages of m whose sender contains senderQ and subject contains subjectQ and date received ≥ d1 and date received < d2)
			set ds to date received of (messages of m whose sender contains senderQ and subject contains subjectQ and date received ≥ d1 and date received < d2)
		end if
		return {ids, ds}
	end tell
end search

on details(aid, comps, idList)
	tell application "Mail"
		set m to my mb_ref(aid, comps)
		set out to {}
		repeat with i in idList
			try
				set msg to first message of m whose id is (i as integer)
				set end of out to {id of msg, message id of msg, sender of msg, subject of msg, date received of msg, read status of msg}
			end try
		end repeat
		return out
	end tell
end details

-- Finds the message in the given mailbox by Mail id, or by RFC Message-ID.
on locate(aid, comps, mid, rfcId)
	tell application "Mail"
		set m to my mb_ref(aid, comps)
		try
			set msg to first message of m whose id is mid
			return id of msg
		end try
		if rfcId is not "" then
			try
				set msg to first message of m whose message id is rfcId
				return id of msg
			end try
		end if
		return 0
	end tell
end locate

on read_message(aid, comps, mid)
	tell application "Mail"
		set m to my mb_ref(aid, comps)
		try
			set msg to first message of m whose id is mid
		on error
			error "Message not found" number 1001
		end try
		set wasRead to read status of msg
		set toList to {}
		repeat with r in to recipients of msg
			set end of toList to address of r
		end repeat
		set ccList to {}
		repeat with r in cc recipients of msg
			set end of ccList to address of r
		end repeat
		set attNames to {}
		try
			set attNames to name of every mail attachment of msg
		end try
		-- Reading must not change read/unread state, even if reading the content fails.
		try
			set c to content of msg
		on error errMsg number errNum
			if read status of msg is not wasRead then set read status of msg to wasRead
			error errMsg number errNum
		end try
		if read status of msg is not wasRead then set read status of msg to wasRead
		return {message id of msg, sender of msg, subject of msg, date received of msg, wasRead, toList, ccList, attNames, c}
	end tell
end read_message
"""#
}
