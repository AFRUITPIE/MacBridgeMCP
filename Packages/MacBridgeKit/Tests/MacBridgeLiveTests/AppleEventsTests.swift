import Foundation
import MacBridgeCore
import MacBridgeIntegrations
@testable import MacBridgeLive
import Testing

/// Script compilation and result parsing. Compiling reads the apps' scripting
/// dictionaries; it sends no Apple Events, so Notes and Mail data are never touched.
@Suite("Apple Events")
struct AppleEventsTests {
    @Test(arguments: [("Notes", NotesScript.source), ("Mail", MailScript.source)])
    func scriptsCompile(name: String, source: String) throws {
        let script = try #require(NSAppleScript(source: source))
        var error: NSDictionary?
        let compiled = script.compileAndReturnError(&error)
        #expect(compiled, "\(name): \(String(describing: error))")
    }

    @Test func mailScriptHasNoWritingCommands() {
        let source = MailScript.source.lowercased()
        for command in ["delete ", "move ", "make new", " send ", "send message", "set mailbox", "set flagged", "set junk"] {
            #expect(!source.contains(command), "Mail script contains “\(command)”")
        }
        // The only property it sets is restoring read status.
        let sets = source.split(separator: "\n").filter { $0.contains("set read status") }
        #expect(sets.count == 2)
    }

    @Test func mapsErrors() {
        #expect(AppleScriptHost.error(number: -1743, message: "", appName: "Notes").code == .permissionDenied)
        #expect(AppleScriptHost.error(number: -1744, message: "", appName: "Notes").code == .permissionNotDetermined)
        #expect(AppleScriptHost.error(number: -1728, message: "", appName: "Mail").code == .staleReference)
        #expect(AppleScriptHost.error(number: 1002, message: "Locked", appName: "Notes").code == .locked)
        #expect(AppleScriptHost.error(number: 1003, message: "Changed", appName: "Notes").code == .conflict)
        #expect(AppleScriptHost.error(number: -50, message: "", appName: "Mail").code == .automationFailed)
    }

    @Test func parsesNotesTree() {
        let tree = NSAppleEventDescriptor.list([
            .list([.text("acc1"), .text("iCloud"), .list([
                .list([.text("f1"), .text("Notes"), .text(""), .flag(false)]),
                .list([.text("f2"), .text("Work"), .text("f1"), .flag(false)]),
                .list([.text("trash"), .text("Recently Deleted"), .text(""), .flag(true)]),
            ]), .text("f1")]),
        ])
        let parsed = NotesParsing.tree(tree)
        #expect(parsed.accounts == [NotesAccount(id: "acc1", name: "iCloud", defaultFolderID: "f1")])
        #expect(parsed.folders == [
            NotesFolder(id: "f1", name: "Notes", accountID: "acc1"),
            NotesFolder(id: "f2", name: "Work", accountID: "acc1", parentID: "f1"),
        ])
    }

    @Test func parsesNoteRows() throws {
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let row = NSAppleEventDescriptor.list([.text("n1"), .text("Title"), .text("f1"), .date(date), .date(date), .flag(false), .text("Body text")])
        let summary = try #require(NotesParsing.summary(row))
        #expect(summary.title == "Title")
        #expect(summary.body == "Body text")
        #expect(summary.modified == date)
        let locked = NSAppleEventDescriptor.list([.text("n2"), .text("Secret"), .text("f1"), .date(date), .date(date), .flag(true), NSAppleEventDescriptor.null()])
        #expect(NotesParsing.summary(locked)?.isLocked == true)
        #expect(NotesParsing.summary(locked)?.body == nil)
    }

    @Test func parsesMail() throws {
        let tree = NSAppleEventDescriptor.list([
            .list([.text("a1"), .text("Work"), .list([.texts(["INBOX"]), .texts(["Archive", "2026"])])]),
        ])
        #expect(MailParsing.tree(tree).mailboxes == [MailMailbox(accountID: "a1", path: ["INBOX"]), MailMailbox(accountID: "a1", path: ["Archive", "2026"])])

        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let hits = MailParsing.hits(.list([.integers([7, 9]), .list([.date(date), .date(date)])]))
        #expect(hits.map(\.id) == [7, 9])

        let message = try #require(MailParsing.message(.list([
            .text("<1@x>"), .text("A <a@x>"), .text("Hi"), .date(date), .flag(false), .texts(["me@x"]), .texts([]), .texts(["f.pdf"]), .text("Body"),
        ]), id: 7))
        #expect(message.summary.isRead == false)
        #expect(message.attachmentNames == ["f.pdf"])
        #expect(message.body == "Body")
    }
}
