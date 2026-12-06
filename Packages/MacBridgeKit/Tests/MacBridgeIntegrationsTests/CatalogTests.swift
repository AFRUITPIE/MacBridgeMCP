import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

/// Every service built over empty fakes, for checks that span all tools.
struct AllServices {
    let calendar = FakeCalendarBackend()
    let reminders = FakeRemindersBackend()
    let contacts = FakeContactsBackend(accounts: [ContactAccount(id: "icloud", title: "iCloud")], contacts: [])
    let music = FakeMusicBackend()
    let notes = FakeNotesBackend(accounts: [], folders: [], notes: [])
    let mail = FakeMailBackend(accounts: [], mailboxes: [], messages: [])
    let photos = FakePhotosBackend(albums: [PhotoAlbum(id: "trip", title: "Trip")], assets: [])
    let messages = FakeMessagesBackend(conversations: [], messages: [:])

    var services: [any IntegrationService] {
        [
            CalendarService(backend: calendar), RemindersService(backend: reminders), ContactsService(backend: contacts),
            MusicService(backend: music), NotesService(backend: notes), MailService(backend: mail),
            PhotosService(backend: photos), MessagesService(backend: messages),
        ]
    }

    var tools: [ToolDefinition] {
        services.flatMap(\.tools) + [StatusTool(services: services, appVersion: "1.0").definition]
    }
}

@Suite("Tool catalog")
struct CatalogTests {
    let all = AllServices()

    @Test func everyIntegrationHasAService() {
        #expect(Set(all.services.map(\.integration)) == Set(Integration.allCases))
    }

    @Test func toolNamesAreUniqueAndPrefixed() {
        let names = all.tools.map(\.name)
        #expect(Set(names).count == names.count)
        for tool in all.tools {
            #expect(tool.name.wholeMatch(of: /[a-z][a-z0-9_]{0,63}/) != nil, "\(tool.name)")
            let prefix = tool.integration.map { $0 == .music ? "music" : $0.rawValue } ?? "macbridge"
            #expect(tool.name.hasPrefix(prefix + "_"), "\(tool.name) should start with \(prefix)_")
        }
    }

    @Test func toolsBelongToTheirService() {
        for service in all.services {
            for tool in service.tools {
                #expect(tool.integration == service.integration, "\(tool.name)")
            }
        }
    }

    /// The schema the assistant sees must name exactly the keys the decoder reads.
    @Test func schemasMatchCodingKeys() throws {
        for tool in all.tools {
            guard case .object(let properties, let required, _) = tool.schema else {
                Issue.record("\(tool.name) input isn't an object")
                continue
            }
            let names = properties.map(\.0)
            #expect(Set(names).count == names.count, "\(tool.name) repeats a property")
            #expect(Set(names) == Set(tool.codingKeys), "\(tool.name): schema \(names.sorted()) vs keys \(tool.codingKeys.sorted())")
            #expect(required.isSubset(of: Set(names)), "\(tool.name) requires an unknown property")
        }
    }

    @Test func readOnlyIntegrationsHaveOnlyReadTools() {
        for tool in all.tools {
            guard let integration = tool.integration else { continue }
            if !integration.supportsWrites { #expect(tool.access == .read, "\(tool.name)") }
            if tool.access == .delete { #expect(integration.supportsDeletions, "\(tool.name)") }
        }
    }

    @Test func annotationsFollowAccess() {
        for tool in all.tools {
            let annotations = tool.mcpJSON["annotations"]
            #expect(annotations?["readOnlyHint"] == .bool(tool.access == .read), "\(tool.name)")
            if tool.access == .delete { #expect(annotations?["destructiveHint"] == true, "\(tool.name)") }
            #expect(!tool.description.isEmpty && tool.description.count <= 500, "\(tool.name) description length \(tool.description.count)")
        }
    }

    /// No grants means no data: every integration tool refuses before touching a backend.
    @Test func everyToolRefusesWhenNothingIsShared() async {
        let harness = ToolHarness(tools: all.tools, grants: Grants())
        for tool in all.tools where tool.integration != nil {
            let result = await harness.call(tool.name, [:])
            #expect(result["isError"] == true, "\(tool.name) ran without a grant")
        }
    }
}

@Suite("Status tool")
struct StatusTests {
    let all = AllServices()

    func status(_ grants: Grants) async -> [String: JSONValue] {
        let harness = ToolHarness(tools: all.tools, grants: grants)
        let result = await harness.ok("macbridge_status")
        #expect(result["app_version"] == "1.0")
        let entries = result["integrations"]?.arrayValue ?? []
        #expect(entries.compactMap { $0["id"]?.stringValue } == Integration.allCases.map(\.rawValue))
        return Dictionary(uniqueKeysWithValues: entries.compactMap { entry in entry["id"]?.stringValue.map { ($0, entry) } })
    }

    @Test func reportsDisabledIntegrations() async {
        let entries = await status(Grants())
        #expect(entries["calendar"]?["enabled"] == false)
        #expect(entries["calendar"]?["permission"] == nil, "Permission isn't checked while off")
        #expect(entries["calendar"]?["issues"]?[0]?["remedy"]?.stringValue?.contains("turn on Calendar") == true)
    }

    @Test func reportsAccessAndSharing() async {
        var grants = Grants()
        grants[.photos] = IntegrationGrant(enabled: true, writesEnabled: true, deletionsEnabled: true, selected: ["album:trip", "album:gone"])
        grants[.reminders] = IntegrationGrant(enabled: true)
        grants[.mail] = IntegrationGrant(enabled: true, writesEnabled: true, selected: ["account:a1"])
        let entries = await status(grants)

        let photos = entries["photos"]
        #expect(photos?["permission"] == "authorized")
        #expect(photos?["can_write"] == true)
        #expect(photos?["can_delete"] == true)
        #expect(photos?["shared_count"] == 2)
        #expect(photos?["stale_selections"] == 1)

        #expect(entries["reminders"]?["issues"]?[0]?["message"]?.stringValue?.contains("no lists are shared") == true)

        let mail = entries["mail"]
        #expect(mail?["can_write"] == false, "Mail stays read-only")
        #expect(mail?["permission"] == "app_not_running")
        #expect(mail?["issues"]?.arrayValue?.isEmpty == true, "Mail isn't launched just to check selections")
    }

    @Test func reportsPermissionProblems() async {
        all.calendar.setPermission(.denied)
        all.messages.state.withLock { $0.permission = .denied }
        var grants = Grants()
        grants[.calendar] = IntegrationGrant(enabled: true, selected: ["c1"])
        grants[.messages] = IntegrationGrant(enabled: true, selected: ["chat"])
        let entries = await status(grants)
        #expect(entries["calendar"]?["permission"] == "denied")
        #expect(entries["calendar"]?["issues"]?[0]?["remedy"]?.stringValue?.contains("Privacy & Security") == true)
        #expect(entries["messages"]?["permission"] == "denied")
    }
}
