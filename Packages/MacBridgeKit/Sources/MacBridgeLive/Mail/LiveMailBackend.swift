public import Foundation
import MacBridgeCore
public import MacBridgeIntegrations

/// Read-only Mail through Apple Events. The script has no handler that changes
/// anything except restoring a message's read status after reading it.
public struct LiveMailBackend: MailBackend {
    private let host = AppleScriptHost(bundleID: "com.apple.mail", appName: "Mail", source: MailScript.source)

    public init() {}

    public func permission() async -> PermissionState { await host.permission(prompt: false) }
    public func requestPermission() async -> PermissionState { await host.permission(prompt: true) }

    public func accounts() async throws -> [MailAccount] { MailParsing.tree(try await host.call("list_tree")).accounts }
    public func mailboxes() async throws -> [MailMailbox] { MailParsing.tree(try await host.call("list_tree")).mailboxes }

    public func search(in mailbox: MailMailbox, sender: String?, subject: String?, from start: Date, to end: Date) async throws -> [MailHit] {
        let result = try await host.call("search", [
            .text(mailbox.accountID), .texts(mailbox.path), .text(sender ?? ""), .text(subject ?? ""), .date(start), .date(end),
        ])
        return MailParsing.hits(result)
    }

    public func summaries(ids: [Int], in mailbox: MailMailbox) async throws -> [MailMessageSummary] {
        guard !ids.isEmpty else { return [] }
        let result = try await host.call("details", [.text(mailbox.accountID), .texts(mailbox.path), .integers(ids)])
        return result.elements.compactMap(MailParsing.summary)
    }

    public func locate(id: Int, messageID: String, in mailbox: MailMailbox) async throws -> Int? {
        let found = try await host.call("locate", [.text(mailbox.accountID), .texts(mailbox.path), .integer(id), .text(messageID)]).integer
        return found.flatMap { $0 > 0 ? $0 : nil }
    }

    public func message(id: Int, in mailbox: MailMailbox) async throws -> MailMessage? {
        do {
            return MailParsing.message(try await host.call("read_message", [.text(mailbox.accountID), .texts(mailbox.path), .integer(id)]), id: id)
        } catch let error as ToolError where error.code == .notFound || error.code == .staleReference {
            return nil
        }
    }
}

/// Decodes script results. Internal for tests.
enum MailParsing {
    /// `{{accountID, name, {{"INBOX"}, {"Archive"}, {"Archive", "2026"}}}, …}`
    static func tree(_ result: NSAppleEventDescriptor) -> (accounts: [MailAccount], mailboxes: [MailMailbox]) {
        var accounts: [MailAccount] = []
        var mailboxes: [MailMailbox] = []
        for account in result.elements {
            guard let id = account[0]?.string, let name = account[1]?.string else { continue }
            accounts.append(MailAccount(id: id, name: name))
            mailboxes += (account[2]?.elements ?? []).map(\.strings).filter { !$0.isEmpty }.map { MailMailbox(accountID: id, path: $0) }
        }
        return (accounts, mailboxes)
    }

    /// `{{ids…}, {dates…}}`
    static func hits(_ result: NSAppleEventDescriptor) -> [MailHit] {
        let ids = result[0]?.elements.compactMap(\.integer) ?? []
        let dates = result[1]?.elements.map(\.date) ?? []
        return zip(ids, dates).compactMap { id, date in date.map { MailHit(id: id, date: $0) } }
    }

    /// `{id, messageID, sender, subject, date, read}`
    static func summary(_ row: NSAppleEventDescriptor) -> MailMessageSummary? {
        guard let id = row[0]?.integer else { return nil }
        return MailMessageSummary(id: id, messageID: row[1]?.string ?? "", sender: row[2]?.string, subject: row[3]?.string, date: row[4]?.date, isRead: row[5]?.bool ?? true)
    }

    /// `{messageID, sender, subject, date, read, to, cc, attachments, content}`
    static func message(_ result: NSAppleEventDescriptor, id: Int) -> MailMessage? {
        guard result.numberOfItems >= 9 else { return nil }
        let summary = MailMessageSummary(id: id, messageID: result[0]?.string ?? "", sender: result[1]?.string, subject: result[2]?.string,
                                         date: result[3]?.date, isRead: result[4]?.bool ?? true)
        return MailMessage(summary: summary, to: result[5]?.strings ?? [], cc: result[6]?.strings ?? [], attachmentNames: result[7]?.strings ?? [],
                           body: result[8]?.string ?? "")
    }
}

// Read-only handlers for Mail. Every user value arrives as a handler parameter.
// Mailboxes are an account id plus mailbox names from the top. Custom error: 1001 not found.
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

on mailbox_ref(aid, comps)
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
			error "The mailbox wasn't found." number 1001
		end try
	end tell
end mailbox_ref

on search(aid, comps, senderQ, subjectQ, d1, d2)
	tell application "Mail"
		set m to my mailbox_ref(aid, comps)
		-- Bulk reads avoid one Apple Event per message. Mail treats `contains ""` as false.
		if senderQ is "" and subjectQ is "" then
			set found to (messages of m whose date received ≥ d1 and date received < d2)
		else if subjectQ is "" then
			set found to (messages of m whose sender contains senderQ and date received ≥ d1 and date received < d2)
		else if senderQ is "" then
			set found to (messages of m whose subject contains subjectQ and date received ≥ d1 and date received < d2)
		else
			set found to (messages of m whose sender contains senderQ and subject contains subjectQ and date received ≥ d1 and date received < d2)
		end if
		set ids to {}
		set ds to {}
		repeat with msg in found
			set end of ids to id of msg
			set end of ds to date received of msg
		end repeat
		return {ids, ds}
	end tell
end search

on details(aid, comps, idList)
	tell application "Mail"
		set m to my mailbox_ref(aid, comps)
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

on locate(aid, comps, mid, rfcId)
	tell application "Mail"
		set m to my mailbox_ref(aid, comps)
		try
			set msg to first message of m whose id is mid
			if rfcId is "" or message id of msg is rfcId then return id of msg
		end try
		if rfcId is not "" then
			try
				return id of (first message of m whose message id is rfcId)
			end try
		end if
		return 0
	end tell
end locate

on read_message(aid, comps, mid)
	tell application "Mail"
		set m to my mailbox_ref(aid, comps)
		try
			set msg to first message of m whose id is mid
		on error
			error "The message wasn't found." number 1001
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
		-- Reading must leave the read/unread state as it was, even if it fails.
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
