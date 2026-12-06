import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Testing

@Suite("Contacts")
struct ContactsTests {
    let backend: FakeContactsBackend
    let harness: ToolHarness

    static let accounts = [
        ContactAccount(id: "icloud", title: "iCloud"),
        ContactAccount(id: "directory", title: "Company Directory", isWritable: false),
        ContactAccount(id: "work", title: "Work"),
    ]

    static let contacts = [
        Contact(id: "ana", accountID: "icloud", givenName: "Ana", familyName: "García", organization: "Acme",
                phones: [LabeledValue(id: "p1", label: "mobile", value: "+1 (415) 555-0101")],
                emails: [LabeledValue(id: "m1", label: "home", value: "ana@example.com")],
                postalAddresses: [PostalAddress(id: "a1", label: "home", city: "Oakland")]),
        Contact(id: "ana2", accountID: "directory", givenName: "Ana", familyName: "Garcia", organization: "Contoso",
                emails: [LabeledValue(id: "m2", label: "work", value: "agarcia@contoso.example")]),
        Contact(id: "bob", accountID: "icloud", givenName: "Bob", familyName: "Stone", birthday: DateComponents(month: 2, day: 29)),
        Contact(id: "hidden", accountID: "work", givenName: "Ana", familyName: "Hidden"),
    ]

    static func grants(writes: Bool = true, deletions: Bool = false) -> Grants {
        var grants = Grants()
        grants[.contacts] = IntegrationGrant(enabled: true, writesEnabled: writes, deletionsEnabled: deletions, selected: ["icloud", "directory"])
        return grants
    }

    init() {
        backend = FakeContactsBackend(
            accounts: Self.accounts, contacts: Self.contacts,
            groups: [ContactGroup(id: "g1", name: "Family", accountID: "icloud"), ContactGroup(id: "g2", name: "Team", accountID: "work")],
            members: ["g1": ["ana", "bob"], "g2": ["hidden"]]
        )
        harness = ToolHarness(tools: ContactsService(backend: backend).tools, grants: Self.grants())
    }

    func ids(_ result: JSONValue) -> [String] {
        result["contacts"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
    }

    @Test func searchesSharedAccountsByNameEmailAndPhone() async {
        let anas = await harness.ok("contacts_search", ["query": "ana garcia"])
        #expect(ids(anas) == ["ana2", "ana"], "Accent-insensitive, hidden account excluded")
        #expect(anas["contacts"]?[1]?["city"] == "Oakland")
        #expect(anas["contacts"]?[0]?["account"] == "Company Directory")
        #expect(ids(await harness.ok("contacts_search", ["query": "contoso.example"])) == ["ana2"])
        #expect(ids(await harness.ok("contacts_search", ["query": "555-0101"])) == ["ana"])
        #expect(ids(await harness.ok("contacts_search", ["query": "4155550101"])) == ["ana"])
        #expect(ids(await harness.ok("contacts_search", ["query": "Hidden"])) == [])
        #expect(await harness.errorCode("contacts_search", ["query": ""]) == "invalid_argument")
    }

    @Test func getReturnsEntryIDs() async {
        let ana = await harness.ok("contacts_get", ["id": "ana"])
        #expect(ana["phones"] == [["id": "p1", "label": "mobile", "value": "+1 (415) 555-0101"]])
        #expect(ana["postal_addresses"]?[0]?["city"] == "Oakland")
        #expect(await harness.ok("contacts_get", ["id": "bob"])["birthday"] == "--02-29")
        #expect(await harness.errorCode("contacts_get", ["id": "hidden"]) == "not_found")
    }

    @Test func groupsAreLimitedToSharedAccounts() async {
        let groups = await harness.ok("contacts_list_groups")
        #expect(groups["groups"] == [["id": "g1", "name": "Family", "account": "iCloud"]])
        let members = await harness.ok("contacts_list_group_members", ["group_id": "g1"])
        #expect(ids(members) == ["ana", "bob"])
        #expect(await harness.errorCode("contacts_list_group_members", ["group_id": "g2"]) == "not_found")
    }

    @Test func createsAContact() async throws {
        let result = await harness.ok("contacts_create", [
            "given_name": "Cleo", "family_name": "Ng", "birthday": "1990-04-12",
            "phones": [["label": "work", "value": "+44 20 7946 0000"]],
            "emails": [["value": "cleo@example.com"]],
            "postal_addresses": [["city": "London", "iso_country_code": "GB"], ["label": "empty"]],
        ])
        #expect(result["name"] == "Cleo Ng")
        #expect(result["account"] == "iCloud", "The only writable shared account is picked")
        let saved = try #require(backend.saved.last)
        #expect(saved.birthday == DateComponents(year: 1990, month: 4, day: 12))
        #expect(saved.postalAddresses.count == 1, "Empty addresses are dropped")
        #expect(saved.postalAddresses.first?.isoCountryCode == "gb")
    }

    @Test func createValidates() async {
        #expect(await harness.errorCode("contacts_create", ["nickname": "  "]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_create", ["given_name": "X", "emails": [["value": "not-an-email"]]]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_create", ["given_name": "X", "phones": [["value": "call me"]]]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_create", ["given_name": "X", "birthday": "1990-02-30"]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_create", ["given_name": "X", "birthday": "April 12"]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_create", ["given_name": "X", "account_id": "directory"]) == "read_only")
        #expect(await harness.errorCode("contacts_create", ["given_name": "X", "account_id": "work"]) == "not_shared")
        #expect(backend.saved.isEmpty)
    }

    @Test func createAsksWhichAccountWhenSeveralAreWritable() async {
        var grants = Self.grants()
        grants[.contacts].selected = ["icloud", "work"]
        let harness = ToolHarness(tools: ContactsService(backend: backend).tools, grants: grants)
        let error = await harness.failure("contacts_create", ["given_name": "X"])
        #expect(error["code"] == "ambiguous")
        #expect(error["details"]?["accounts"]?.arrayValue?.count == 2)
    }

    @Test func targetedEditsKeepOtherEntries() async throws {
        let result = await harness.ok("contacts_update", [
            "id": "ana",
            "job_title": "CTO",
            "organization": .null,
            "add_phones": [["label": "work", "value": "+1 415 555 0199"]],
            "update_emails": [["id": "m1", "label": "work"]],
            "update_postal_addresses": [["id": "a1", "city": "Berkeley", "street": "1 Main St"]],
        ])
        #expect(result["job_title"] == "CTO")
        #expect(result["organization"] == nil)
        let saved = try #require(backend.saved.last)
        #expect(saved.phones.map(\.value) == ["+1 (415) 555-0101", "+1 415 555 0199"])
        #expect(saved.phones.first?.id == "p1", "Existing entries keep their IDs")
        #expect(saved.emails == [LabeledValue(id: "m1", label: "work", value: "ana@example.com")])
        #expect(saved.postalAddresses.first?.city == "Berkeley")
        #expect(saved.postalAddresses.first?.street == "1 Main St")
    }

    @Test func removesEntriesByID() async throws {
        await harness.ok("contacts_update", ["id": "ana", "remove_phones": ["p1"], "remove_postal_addresses": ["a1"]])
        let saved = try #require(backend.saved.last)
        #expect(saved.phones.isEmpty)
        #expect(saved.postalAddresses.isEmpty)
        #expect(saved.emails.count == 1)
    }

    @Test func updateRules() async {
        #expect(await harness.errorCode("contacts_update", ["id": "ana"]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_update", ["id": "ana", "remove_phones": ["nope"]]) == "invalid_argument")
        #expect(await harness.errorCode("contacts_update", ["id": "ana2", "job_title": "X"]) == "read_only")
        #expect(await harness.errorCode("contacts_update", ["id": "hidden", "job_title": "X"]) == "not_found")
        #expect(await harness.errorCode("contacts_update", ["id": "bob", "given_name": .null, "family_name": .null]) == "invalid_argument")
        #expect(backend.saved.isEmpty)
    }

    @Test func deletingNeedsTheDeletionSwitch() async {
        #expect(await harness.errorCode("contacts_delete", ["id": "bob"]) == "read_only")
        let harness = ToolHarness(tools: ContactsService(backend: backend).tools, grants: Self.grants(deletions: true))
        await harness.ok("contacts_delete", ["id": "bob"])
        #expect(!backend.contacts.contains { $0.id == "bob" })
        #expect(await harness.errorCode("contacts_delete", ["id": "ana2"]) == "read_only")
        #expect(await harness.errorCode("contacts_delete", ["id": "hidden"]) == "not_found")
    }

    @Test func birthdayParsing() throws {
        #expect(try Birthday.parse("--02-29") == DateComponents(month: 2, day: 29))
        #expect(throws: ToolError.self) { try Birthday.parse("2026-02-29") }
        #expect(throws: ToolError.self) { try Birthday.parse("--13-01") }
        #expect(Birthday.format(DateComponents(year: 1990, month: 4, day: 2)) == "1990-04-02")
    }
}
