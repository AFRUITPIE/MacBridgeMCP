import Foundation
import os
import Testing
@testable import MacBridgeMCP

// MARK: - Fake Contacts Backend

private final class FakeContactsBackend: ContactsBackend {
    struct State: Sendable {
        var permission: PermissionState = .authorized
        var accounts: [ContactAccountInfo] = []
        var groups: [ContactGroupInfo] = []
        var groupMembership: [String: Set<String>] = [:]
        var contacts: [ContactRecord] = []
    }

    let state: OSAllocatedUnfairLock<State>

    init(_ initial: State = State()) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func accounts() async throws -> [ContactAccountInfo] { state.withLock(\.accounts) }

    func searchContacts(query: String, accountIDs: Set<String>) async throws -> [ContactRecord] {
        let lower = query.lowercased()
        return state.withLock { state in
            state.contacts.filter { contact in
                guard accountIDs.contains(contact.accountID) else { return false }
                return contact.formattedName.lowercased().contains(lower)
                    || contact.organization.lowercased().contains(lower)
                    || contact.emails.contains { $0.value.lowercased().contains(lower) }
                    || contact.phones.contains { $0.value.contains(query) }
            }
        }
    }

    func contact(id: String, allowedAccountIDs: Set<String>) async throws -> (contact: ContactRecord?, inUnsharedAccount: Bool) {
        state.withLock { state in
            guard let found = state.contacts.first(where: { $0.id == id }) else { return (nil, false) }
            guard allowedAccountIDs.contains(found.accountID) else { return (nil, true) }
            return (found, false)
        }
    }

    func groups(in accountIDs: Set<String>) async throws -> [ContactGroupInfo] {
        state.withLock { $0.groups.filter { accountIDs.contains($0.accountID) } }
    }

    func groupExists(id: String) async -> Bool {
        state.withLock { $0.groups.contains { $0.id == id } }
    }

    func groupMembers(groupID: String, accountIDs: Set<String>) async throws -> [ContactRecord] {
        state.withLock { state in
            let ids = state.groupMembership[groupID] ?? []
            return state.contacts.filter { ids.contains($0.id) && accountIDs.contains($0.accountID) }
        }
    }

    func createContact(_ draft: ContactDraft) async throws -> ContactRecord {
        try state.withLock { state in
            guard let account = state.accounts.first(where: { $0.id == draft.accountID }) else {
                throw ToolError.stale("Contact account \(draft.accountID)")
            }
            let given = (draft.scalars.values["given_name"] ?? nil) ?? ""
            let family = (draft.scalars.values["family_name"] ?? nil) ?? ""
            let org = (draft.scalars.values["organization"] ?? nil) ?? ""
            let name = [given, family].filter { !$0.isEmpty }.joined(separator: " ")
            let record = ContactRecord(
                id: "c-\(state.contacts.count + 1)",
                accountID: account.id,
                accountName: account.name,
                isOrganization: name.isEmpty,
                formattedName: name.isEmpty ? org : name,
                namePrefix: "",
                givenName: given,
                middleName: "",
                familyName: family,
                nameSuffix: "",
                nickname: "",
                organization: org,
                department: "",
                jobTitle: "",
                phones: draft.phones.enumerated().map { ContactLabeledString(id: "p-\($0.offset)", label: $0.element.label, value: $0.element.value) },
                emails: draft.emails.enumerated().map { ContactLabeledString(id: "e-\($0.offset)", label: $0.element.label, value: $0.element.value) },
                urls: draft.urls.enumerated().map { ContactLabeledString(id: "u-\($0.offset)", label: $0.element.label, value: $0.element.value) },
                postalAddresses: [],
                birthday: draft.scalars.birthday,
                relations: []
            )
            state.contacts.append(record)
            return record
        }
    }

    func updateContact(id: String, payload: ContactUpdatePayload, allowedAccountIDs: Set<String>) async throws -> ContactRecord {
        try state.withLock { state in
            guard let idx = state.contacts.firstIndex(where: { $0.id == id }) else {
                throw ToolError.stale("The contact")
            }
            let old = state.contacts[idx]
            guard allowedAccountIDs.contains(old.accountID) else {
                throw ToolError.notShared("This contact's account", integration: .contacts)
            }
            var emails = old.emails.filter { !payload.removeEmails.contains($0.id) }
            for upd in payload.updateEmails {
                guard let eIdx = emails.firstIndex(where: { $0.id == upd.id }) else {
                    throw ToolError.stale("Email entry \(upd.id)")
                }
                emails[eIdx] = ContactLabeledString(
                    id: upd.id,
                    label: upd.updateLabel ? upd.label : emails[eIdx].label,
                    value: upd.value ?? emails[eIdx].value
                )
            }
            emails += payload.addEmails.enumerated().map { ContactLabeledString(id: "e-new-\($0.offset)", label: $0.element.label, value: $0.element.value) }
            let updated = ContactRecord(
                id: old.id,
                accountID: old.accountID,
                accountName: old.accountName,
                isOrganization: old.isOrganization,
                formattedName: old.formattedName,
                namePrefix: old.namePrefix,
                givenName: old.givenName,
                middleName: old.middleName,
                familyName: old.familyName,
                nameSuffix: old.nameSuffix,
                nickname: old.nickname,
                organization: old.organization,
                department: old.department,
                jobTitle: (payload.scalars.values["job_title"] ?? old.jobTitle) ?? "",
                phones: old.phones,
                emails: emails,
                urls: old.urls,
                postalAddresses: old.postalAddresses,
                birthday: payload.scalars.updateBirthday ? payload.scalars.birthday : old.birthday,
                relations: old.relations
            )
            state.contacts[idx] = updated
            return updated
        }
    }

    func deleteContact(id: String, allowedAccountIDs: Set<String>) async throws -> String {
        try state.withLock { state in
            guard let idx = state.contacts.firstIndex(where: { $0.id == id }) else {
                throw ToolError.stale("The contact")
            }
            let found = state.contacts[idx]
            guard allowedAccountIDs.contains(found.accountID) else {
                throw ToolError.notShared("This contact's account", integration: .contacts)
            }
            state.contacts.remove(at: idx)
            return found.formattedName
        }
    }

    func displayNames(for handles: Set<String>) async throws -> [String: String] { [:] }
}

// MARK: - Fake Music Backend

private final class FakeMusicBackend: MusicBackend {
    struct State: Sendable {
        var permission: PermissionState = .authorized
        var subscription = MusicSubscriptionInfo(canPlayCatalogContent: true, hasCloudLibraryEnabled: true)
        var storefront = "us"
        var cloudPlaylistMap: [String: String] = ["local-pl-1": "p.cloud123"]
        var postedTracks: [(playlistID: String, count: Int)] = []
        var failChunkAtCallIndex: Int?
        var apiCallCount = 0
    }

    let state: OSAllocatedUnfairLock<State>

    init(_ initial: State = State()) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func subscription() async throws -> MusicSubscriptionInfo { state.withLock(\.subscription) }
    func storefront() async throws -> String { state.withLock(\.storefront) }

    func api(method: String, path: String, query: [URLQueryItem], body: JSONValue?) async throws -> JSONValue {
        try state.withLock { state in
            let callIndex = state.apiCallCount
            state.apiCallCount += 1
            if let failIdx = state.failChunkAtCallIndex, callIndex == failIdx {
                throw MusicProvider.httpError(429)
            }
            if method == "GET", path.hasSuffix("/search") {
                return [
                    "results": [
                        "songs": [
                            "data": [[
                                "id": "12345",
                                "type": "songs",
                                "attributes": ["name": "Clair de Lune", "artistName": "Debussy", "durationInMillis": 300000],
                            ]],
                        ],
                    ],
                ]
            }
            if method == "POST", path == "/v1/me/library/playlists" {
                return ["data": [["id": "p.new999"]]]
            }
            if method == "POST", path.hasSuffix("/tracks") {
                let parts = path.split(separator: "/")
                let pid = parts.count >= 5 ? String(parts[4]) : ""
                let count = body?["data"]?.arrayValue?.count ?? 0
                state.postedTracks.append((pid, count))
                return .object([:])
            }
            if method == "POST", path == "/v1/me/library" {
                return .object([:])
            }
            return ["data": []]
        }
    }

    func librarySearch(term: String, types: [String], limit: Int, offset: Int) async throws -> MusicLibrarySearchResult {
        MusicLibrarySearchResult(
            items: [["id": "local-pl-1", "type": "playlist", "source": "library", "title": "Chill"]],
            hasMore: false
        )
    }

    func libraryItem(type: String, id: String) async throws -> JSONValue? {
        ["id": .string(id), "type": .string(type), "source": "library", "title": "Track"]
    }

    func libraryPlaylistTracks(id: String) async throws -> [JSONValue] {
        [["id": "i.1", "type": "song", "source": "library", "title": "Song 1"]]
    }

    func resolveCloudPlaylistID(localID: String) async throws -> String? {
        state.withLock { $0.cloudPlaylistMap[localID] }
    }
}

// MARK: - Contacts Tests

@Suite("Contacts Integration (Mocked)")
struct ContactsIntegrationTests {
    private func makeFixture() -> (ContactsProvider, FakeContactsBackend, ToolContext) {
        let acctShared = ContactAccountInfo(id: "acct-icloud", name: "iCloud")
        let acctPrivate = ContactAccountInfo(id: "acct-work", name: "Work")
        let group = ContactGroupInfo(id: "grp-1", name: "Friends", accountID: "acct-icloud", accountName: "iCloud")
        let contacts = [
            ContactRecord(
                id: "c-1",
                accountID: "acct-icloud",
                accountName: "iCloud",
                isOrganization: false,
                formattedName: "Jane Doe",
                namePrefix: "",
                givenName: "Jane",
                middleName: "",
                familyName: "Doe",
                nameSuffix: "",
                nickname: "",
                organization: "Acme",
                department: "",
                jobTitle: "Engineer",
                phones: [ContactLabeledString(id: "p-1", label: "mobile", value: "+1-555-0100")],
                emails: [ContactLabeledString(id: "e-1", label: "work", value: "jane@acme.test")],
                urls: [],
                postalAddresses: [],
                birthday: DateComponents(month: 5, day: 14),
                relations: []
            ),
            ContactRecord(
                id: "c-secret",
                accountID: "acct-work",
                accountName: "Work",
                isOrganization: false,
                formattedName: "Secret Person",
                namePrefix: "",
                givenName: "Secret",
                middleName: "",
                familyName: "Person",
                nameSuffix: "",
                nickname: "",
                organization: "",
                department: "",
                jobTitle: "",
                phones: [],
                emails: [],
                urls: [],
                postalAddresses: [],
                birthday: nil,
                relations: []
            ),
        ]
        let backend = FakeContactsBackend(.init(
            accounts: [acctShared, acctPrivate],
            groups: [group],
            groupMembership: ["grp-1": ["c-1", "c-secret"]],
            contacts: contacts
        ))
        let provider = ContactsProvider(backend: backend)
        var grants = Grants()
        grants[.contacts].enabled = true
        grants[.contacts].writesEnabled = true
        grants[.contacts].options = [GrantOption.deletions]
        grants[.contacts].selected = ["acct-icloud"]
        return (provider, backend, TestHarness.makeContext(grants: grants))
    }

    @Test("Contacts enforces account isolation, validates email updates, and round-trips yearless birthdays")
    func contactsCRUDAndValidation() async throws {
        let (provider, _, ctx) = makeFixture()

        let search = try await TestHarness.call(provider: provider, tool: "contacts_search", args: ["query": "Jane"], context: ctx)
        #expect(search.structured?["contacts"]?.arrayValue?.count == 1)

        // Unshared contact denied.
        let denied = try await TestHarness.call(provider: provider, tool: "contacts_get", args: ["id": "c-secret"], context: ctx)
        #expect(denied.errorCode == "not_shared")

        // Group members filters out unshared account contacts.
        let members = try await TestHarness.call(provider: provider, tool: "contacts_list_group_members", args: ["group_id": "grp-1"], context: ctx)
        #expect(members.structured?["contacts"]?.arrayValue?.count == 1)

        // Regression test: update_emails must reject emails without '@'.
        let badEmail = try await TestHarness.call(
            provider: provider,
            tool: "contacts_update",
            args: ["id": "c-1", "update_emails": [["id": "e-1", "value": "not-an-email"]]],
            context: ctx
        )
        #expect(badEmail.errorCode == "invalid_argument")

        // Regression test: yearless birthday --MM-DD round-trips through contacts_create and contacts_update.
        let created = try await TestHarness.call(
            provider: provider,
            tool: "contacts_create",
            args: ["given_name": "Alex", "birthday": "--07-04"],
            context: ctx
        )
        #expect(created.isError == false)

        let updated = try await TestHarness.call(
            provider: provider,
            tool: "contacts_update",
            args: ["id": "c-1", "birthday": "--05-14", "update_emails": [["id": "e-1", "value": "jane.new@acme.test"]]],
            context: ctx
        )
        #expect(updated.isError == false)
        #expect(updated.structured?["contact"]?["birthday"]?.stringValue == "--05-14")

        // Delete works with deletion switch enabled.
        let deleted = try await TestHarness.call(provider: provider, tool: "contacts_delete", args: ["id": "c-1"], context: ctx)
        #expect(deleted.structured?["deleted"]?.boolValue == true)
    }

    @Test("ContactsProvider.addressKey strips Unicode bidi formatting characters")
    func addressKeyBidiStripping() {
        let withBidi = "\u{202A}+1\u{00A0}(555)\u{00A0}010-1123\u{202C}"
        #expect(ContactsProvider.addressKey(withBidi, northAmerican: true) == "phone:5550101123")
    }
}

// MARK: - Apple Music Tests

@Suite("Apple Music Integration (Mocked)")
struct MusicIntegrationTests {
    private func makeFixture() -> (MusicProvider, FakeMusicBackend, ToolContext) {
        let backend = FakeMusicBackend()
        let provider = MusicProvider(backend: backend)
        var grants = Grants()
        grants[.music].enabled = true
        grants[.music].writesEnabled = true
        return (provider, backend, TestHarness.makeContext(grants: grants))
    }

    @Test("music_add_to_playlist resolves local library playlist IDs to cloud IDs and rejects catalog playlists")
    func localPlaylistResolution() async throws {
        let (provider, backend, ctx) = makeFixture()

        // Regression test: local playlist ID returned by music_search must resolve to "p.cloud123".
        let added = try await TestHarness.call(
            provider: provider,
            tool: "music_add_to_playlist",
            args: ["playlist_id": "local-pl-1", "track_ids": ["12345", "i.song1"]],
            context: ctx
        )
        #expect(added.isError == false)
        #expect(added.structured?["added_count"]?.intValue == 2)
        let posted = backend.state.withLock(\.postedTracks)
        #expect(posted.first?.playlistID == "p.cloud123")

        // Catalog playlists ("pl.") remain unsupported for mutation.
        let catalogDenied = try await TestHarness.call(
            provider: provider,
            tool: "music_add_to_playlist",
            args: ["playlist_id": "pl.u-123", "track_ids": ["12345"]],
            context: ctx
        )
        #expect(catalogDenied.errorCode == "unsupported")
    }

    @Test("music_create_playlist reports accurate chunk_start_index on partial failure and resumes idempotently")
    func createPlaylistChunkResume() async throws {
        let (provider, backend, ctx) = makeFixture()
        // Call 0 creates playlist with first 100 tracks; call 1 appends tracks 100..<120 -> inject 429 failure on call 1.
        backend.state.withLock { $0.failChunkAtCallIndex = 1 }
        let trackIDs = (1...120).map { JSONValue.string(String($0)) }
        let args: [String: JSONValue] = [
            "name": "Big Mix",
            "track_ids": .array(trackIDs),
            "idempotency_key": "mix-1",
        ]

        let first = try await TestHarness.call(provider: provider, tool: "music_create_playlist", args: args, context: ctx)
        #expect(first.structured?["added_count"]?.intValue == 100)
        #expect(first.structured?["failed_count"]?.intValue == 20)
        #expect(first.structured?["failure"]?["chunk_start_index"]?.intValue == 100)

        // Retry after rate limit clears -> should resume from chunk 1 without creating a second playlist.
        backend.state.withLock { $0.failChunkAtCallIndex = nil }
        let resumed = try await TestHarness.call(provider: provider, tool: "music_create_playlist", args: args, context: ctx)
        #expect(resumed.isError == false, "Unexpected error: \(resumed.text)")
        #expect(resumed.structured?["playlist_id"]?.stringValue == "p.new999")
        #expect(resumed.structured?["added_count"]?.intValue == 120)
        #expect(resumed.structured?["failed_count"]?.intValue == 0)
    }

    @Test("music_add_to_library requires subscription and rejects library track IDs")
    func addToLibraryValidation() async throws {
        let (provider, backend, ctx) = makeFixture()

        let badID = try await TestHarness.call(
            provider: provider,
            tool: "music_add_to_library",
            args: ["items": [["id": "i.local1", "type": "song"]]],
            context: ctx
        )
        #expect(badID.errorCode == "invalid_argument")

        backend.state.withLock { $0.subscription = MusicSubscriptionInfo(canPlayCatalogContent: false, hasCloudLibraryEnabled: true) }
        let noSub = try await TestHarness.call(
            provider: provider,
            tool: "music_add_to_library",
            args: ["items": [["id": "12345", "type": "song"]]],
            context: ctx
        )
        #expect(noSub.errorCode == "subscription_required")
    }
}
