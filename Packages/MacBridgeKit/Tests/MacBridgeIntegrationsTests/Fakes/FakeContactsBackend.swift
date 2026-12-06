import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakeContactsBackend: ContactsBackend {
    struct State {
        var permission = PermissionState.authorized
        var accounts: [ContactAccount] = []
        var contacts: [Contact] = []
        var groups: [ContactGroup] = []
        var members: [String: [String]] = [:]
        var nextID = 1
        var saved: [Contact] = []
    }

    let state = Mutex(State())

    init(accounts: [ContactAccount], contacts: [Contact], groups: [ContactGroup] = [], members: [String: [String]] = [:]) {
        state.withLock {
            $0.accounts = accounts
            $0.contacts = contacts
            $0.groups = groups
            $0.members = members
        }
    }

    var contacts: [Contact] { state.withLock(\.contacts) }
    var saved: [Contact] { state.withLock(\.saved) }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func accounts() async throws -> [ContactAccount] { state.withLock(\.accounts) }

    func contacts(in accountIDs: Set<String>) async throws -> [Contact] {
        state.withLock { $0.contacts.filter { accountIDs.contains($0.accountID) } }
    }

    func contact(id: String) async throws -> Contact? {
        state.withLock { $0.contacts.first { $0.id == id } }
    }

    func groups(in accountIDs: Set<String>) async throws -> [ContactGroup] {
        state.withLock { $0.groups.filter { accountIDs.contains($0.accountID) } }
    }

    func members(ofGroup groupID: String) async throws -> [Contact] {
        state.withLock { state in
            let ids = state.members[groupID] ?? []
            return state.contacts.filter { ids.contains($0.id) }
        }
    }

    func create(_ contact: Contact, in accountID: String) async throws -> Contact {
        state.withLock { state in
            var contact = Self.assignIDs(contact, state: &state)
            contact.id = "c-\(state.nextID)"
            contact.accountID = accountID
            state.nextID += 1
            state.contacts.append(contact)
            state.saved.append(contact)
            return contact
        }
    }

    func update(_ contact: Contact) async throws -> Contact {
        try state.withLock { state in
            guard let index = state.contacts.firstIndex(where: { $0.id == contact.id }) else { throw ToolError.stale("The contact") }
            let saved = Self.assignIDs(contact, state: &state)
            state.contacts[index] = saved
            state.saved.append(saved)
            return saved
        }
    }

    func delete(id: String) async throws {
        state.withLock { $0.contacts.removeAll { $0.id == id } }
    }

    /// New entries get IDs, as the Contacts framework assigns them on save.
    private static func assignIDs(_ contact: Contact, state: inout State) -> Contact {
        var contact = contact
        func next() -> String { defer { state.nextID += 1 }; return "e-\(state.nextID)" }
        for i in contact.phones.indices where contact.phones[i].id.isEmpty { contact.phones[i].id = next() }
        for i in contact.emails.indices where contact.emails[i].id.isEmpty { contact.emails[i].id = next() }
        for i in contact.urls.indices where contact.urls[i].id.isEmpty { contact.urls[i].id = next() }
        for i in contact.postalAddresses.indices where contact.postalAddresses[i].id.isEmpty { contact.postalAddresses[i].id = next() }
        return contact
    }
}
