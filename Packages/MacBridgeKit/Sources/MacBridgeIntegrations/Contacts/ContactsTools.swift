import Foundation
import MacBridgeCore

extension ContactsService {
    // MARK: Reading

    struct SearchInput: ToolInput {
        var query: String
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable { case query, limit, cursor }

        static let schema = Schema.object(nil, [
            "query": .string("A name, organization, email address or phone number (at least 3 digits).", minLength: 1, maxLength: 200),
            "limit": .limit,
            "cursor": .cursor,
        ], required: ["query"])
    }

    var search: ToolDefinition {
        ToolDefinition(
            "contacts_search",
            title: "Search contacts",
            description: "Finds contacts in shared accounts by name, organization, email or phone. Returns compact matches (name, organization, one email, one phone, city, account) so people with the same name can be told apart. Use contacts_get for all fields.",
            integration: .contacts,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            guard let query = input.query.nonEmpty else { throw ToolError.invalidArgument("“query” must not be blank.") }
            let accounts = try await sharedAccounts(grant)
            let ids = Set(accounts.keys)
            let all = ids.isEmpty ? [] : try await backendCall("Searching contacts") { try await backend.contacts(in: ids) }
            let matches = Self.sorted(all.filter { ids.contains($0.accountID) && Self.matches($0, query: query) })
            let page = try Paging.page(matches, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var contacts: [ContactSummaryJSON]; var total: Int; var nextCursor: String? }
            return try .encoding(
                Output(contacts: page.items.map { ContactSummaryJSON($0, accounts: accounts) }, total: page.total, nextCursor: page.nextCursor),
                summary: "\(plural(page.total, "contact")) found."
            )
        }
    }

    struct IDInput: ToolInput {
        var id: String
        enum CodingKeys: String, CodingKey, CaseIterable { case id }
        static let schema = Schema.object(nil, ["id": .string("The contact id from contacts_search.")], required: ["id"])
    }

    var get: ToolDefinition {
        ToolDefinition(
            "contacts_get",
            title: "Get contact",
            description: "Returns all supported fields of one contact. Each phone, email, URL and address has an id for targeted edits with contacts_update.",
            integration: .contacts,
            access: .read,
            input: IDInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let contact = try await sharedContact(input.id, grant: grant)
            return try .encoding(ContactJSON(contact, accounts: try await sharedAccounts(grant)))
        }
    }

    var listGroups: ToolDefinition {
        ToolDefinition(
            "contacts_list_groups",
            title: "List contact groups",
            description: "Lists contact groups in shared accounts.",
            integration: .contacts,
            access: .read,
            input: NoInput.self
        ) { _, context in
            let grant = try await ready(context, .read)
            let accounts = try await sharedAccounts(grant)
            let groups = accounts.isEmpty ? [] : try await backendCall("Reading groups") { try await backend.groups(in: Set(accounts.keys)) }
            struct Group: Encodable { var id: String; var name: String; var account: String? }
            struct Output: Encodable { var groups: [Group] }
            let output = groups.filter { accounts[$0.accountID] != nil }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { Group(id: $0.id, name: $0.name, account: accounts[$0.accountID]?.title) }
            return try .encoding(Output(groups: output), summary: plural(output.count, "group"))
        }
    }

    struct MembersInput: ToolInput {
        var groupId: String
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case groupId = "group_id"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "group_id": .string("The group id from contacts_list_groups."),
            "limit": .limit,
            "cursor": .cursor,
        ], required: ["group_id"])
    }

    var listGroupMembers: ToolDefinition {
        ToolDefinition(
            "contacts_list_group_members",
            title: "List group members",
            description: "Lists the contacts in a group (compact form, paginated).",
            integration: .contacts,
            access: .read,
            input: MembersInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let accounts = try await sharedAccounts(grant)
            let groups = accounts.isEmpty ? [] : try await backendCall("Reading groups") { try await backend.groups(in: Set(accounts.keys)) }
            guard let group = groups.first(where: { $0.id == input.groupId }), accounts[group.accountID] != nil else {
                throw ToolError.notFound("The group")
            }
            let members = try await backendCall("Reading group members") { try await backend.members(ofGroup: group.id) }
            let shared = Self.sorted(members.filter { accounts[$0.accountID] != nil })
            let page = try Paging.page(shared, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var groupId: String; var contacts: [ContactSummaryJSON]; var total: Int; var nextCursor: String? }
            return try .encoding(
                Output(groupId: group.id, contacts: page.items.map { ContactSummaryJSON($0, accounts: accounts) }, total: page.total, nextCursor: page.nextCursor),
                summary: "\(plural(page.total, "contact")) in \(group.name)."
            )
        }
    }

    // MARK: Writing

    struct CreateInput: ToolInput {
        var accountId: String?
        var namePrefix: String?
        var givenName: String?
        var middleName: String?
        var familyName: String?
        var nameSuffix: String?
        var nickname: String?
        var organization: String?
        var department: String?
        var jobTitle: String?
        var birthday: String?
        var phones: [ContactFields.Entry]?
        var emails: [ContactFields.Entry]?
        var urls: [ContactFields.Entry]?
        var postalAddresses: [ContactFields.Address]?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case accountId = "account_id"
            case namePrefix = "name_prefix"
            case givenName = "given_name"
            case middleName = "middle_name"
            case familyName = "family_name"
            case nameSuffix = "name_suffix"
            case nickname, organization, department
            case jobTitle = "job_title"
            case birthday, phones, emails, urls
            case postalAddresses = "postal_addresses"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "account_id": .string("A shared, writable account. Optional when only one is shared."),
            "name_prefix": .string("Prefix, such as Dr.", maxLength: 100),
            "given_name": .string("First name.", maxLength: 200),
            "middle_name": .string("Middle name.", maxLength: 200),
            "family_name": .string("Last name.", maxLength: 200),
            "name_suffix": .string("Suffix, such as Jr.", maxLength: 100),
            "nickname": .string("Nickname.", maxLength: 200),
            "organization": .string("Company or organization.", maxLength: 200),
            "department": .string("Department.", maxLength: 200),
            "job_title": .string("Job title.", maxLength: 200),
            "birthday": .string("YYYY-MM-DD, or --MM-DD without a year."),
            "phones": ContactFields.entries("Phone numbers."),
            "emails": ContactFields.entries("Email addresses."),
            "urls": ContactFields.entries("URLs."),
            "postal_addresses": ContactFields.addresses("Addresses."),
            "idempotency_key": .idempotencyKey,
        ])
    }

    var create: ToolDefinition {
        ToolDefinition(
            "contacts_create",
            title: "Create contact",
            description: "Creates a contact in a shared account. Pass idempotency_key so a retry can't create a duplicate.",
            integration: .contacts,
            access: .write,
            input: CreateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                let accounts = try await sharedAccounts(grant)
                let account: ContactAccount
                if let id = input.accountId {
                    account = try writableAccount(id, in: accounts)
                } else {
                    let writable = accounts.values.filter(\.isWritable).sorted { $0.title < $1.title }
                    guard writable.count == 1 else {
                        throw writable.isEmpty
                            ? ToolError(.readOnly, "None of the shared contact accounts accept changes.")
                            : ToolError(.ambiguous, "Several shared accounts accept changes, so “account_id” is required.",
                                        remedy: "Ask the user which account to use.",
                                        details: ["accounts": .array(writable.map { ["id": .string($0.id), "title": .string($0.title)] })])
                    }
                    account = writable[0]
                }
                var contact = Contact(
                    accountID: account.id, namePrefix: input.namePrefix?.nonEmpty, givenName: input.givenName?.nonEmpty,
                    middleName: input.middleName?.nonEmpty, familyName: input.familyName?.nonEmpty, nameSuffix: input.nameSuffix?.nonEmpty,
                    nickname: input.nickname?.nonEmpty, organization: input.organization?.nonEmpty, department: input.department?.nonEmpty,
                    jobTitle: input.jobTitle?.nonEmpty
                )
                contact.birthday = try input.birthday?.nonEmpty.map { raw throws(ToolError) in try Birthday.parse(raw) }
                contact.phones = try ContactFields.validated(input.phones ?? [], kind: .phones)
                contact.emails = try ContactFields.validated(input.emails ?? [], kind: .emails)
                contact.urls = try ContactFields.validated(input.urls ?? [], kind: .urls)
                contact.postalAddresses = (input.postalAddresses ?? []).map(\.address).filter { !$0.isEmpty }
                guard contact.hasIdentity else {
                    throw ToolError.invalidArgument("Give the contact a name, organization, email or phone.")
                }
                let created = try await backendCall("Creating the contact") { try await backend.create(contact, in: account.id) }
                return try .encoding(ContactJSON(created, accounts: accounts), summary: "Created \(created.displayName) in \(account.title).")
            }
        }
    }

    struct UpdateInput: ToolInput {
        var id: String
        var namePrefix: Patch<String>
        var givenName: Patch<String>
        var middleName: Patch<String>
        var familyName: Patch<String>
        var nameSuffix: Patch<String>
        var nickname: Patch<String>
        var organization: Patch<String>
        var department: Patch<String>
        var jobTitle: Patch<String>
        var birthday: Patch<String>
        var addPhones: [ContactFields.Entry]?
        var addEmails: [ContactFields.Entry]?
        var addUrls: [ContactFields.Entry]?
        var addPostalAddresses: [ContactFields.Address]?
        var updatePhones: [ContactFields.EntryUpdate]?
        var updateEmails: [ContactFields.EntryUpdate]?
        var updateUrls: [ContactFields.EntryUpdate]?
        var updatePostalAddresses: [ContactFields.AddressUpdate]?
        var removePhones: [String]?
        var removeEmails: [String]?
        var removeUrls: [String]?
        var removePostalAddresses: [String]?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id
            case namePrefix = "name_prefix"
            case givenName = "given_name"
            case middleName = "middle_name"
            case familyName = "family_name"
            case nameSuffix = "name_suffix"
            case nickname, organization, department
            case jobTitle = "job_title"
            case birthday
            case addPhones = "add_phones"
            case addEmails = "add_emails"
            case addUrls = "add_urls"
            case addPostalAddresses = "add_postal_addresses"
            case updatePhones = "update_phones"
            case updateEmails = "update_emails"
            case updateUrls = "update_urls"
            case updatePostalAddresses = "update_postal_addresses"
            case removePhones = "remove_phones"
            case removeEmails = "remove_emails"
            case removeUrls = "remove_urls"
            case removePostalAddresses = "remove_postal_addresses"
        }

        static let schema: Schema = {
            let text = { (description: String) in Schema.string(description + " null clears it.", maxLength: 200) }
            let updates = { (noun: String) in Schema.array(of: ContactFields.EntryUpdate.schema, "Existing \(noun) to change, by id.", maxItems: ContactsService.maxEntries) }
            let removals = { (noun: String) in Schema.array(of: .string(), "Ids of \(noun) to remove.", maxItems: ContactsService.maxEntries) }
            return .object(nil, [
                "id": .string("The contact id from contacts_search."),
                "name_prefix": text("Prefix."),
                "given_name": text("First name."),
                "middle_name": text("Middle name."),
                "family_name": text("Last name."),
                "name_suffix": text("Suffix."),
                "nickname": text("Nickname."),
                "organization": text("Organization."),
                "department": text("Department."),
                "job_title": text("Job title."),
                "birthday": .string("YYYY-MM-DD or --MM-DD; null clears it."),
                "add_phones": ContactFields.entries("Phone numbers to add; existing ones are kept."),
                "add_emails": ContactFields.entries("Email addresses to add; existing ones are kept."),
                "add_urls": ContactFields.entries("URLs to add; existing ones are kept."),
                "add_postal_addresses": ContactFields.addresses("Addresses to add; existing ones are kept."),
                "update_phones": updates("phone numbers"),
                "update_emails": updates("email addresses"),
                "update_urls": updates("URLs"),
                "update_postal_addresses": .array(of: ContactFields.AddressUpdate.schema, "Existing addresses to change, by id.", maxItems: ContactsService.maxEntries),
                "remove_phones": removals("phone numbers"),
                "remove_emails": removals("email addresses"),
                "remove_urls": removals("URLs"),
                "remove_postal_addresses": removals("addresses"),
            ], required: ["id"])
        }()
    }

    var update: ToolDefinition {
        ToolDefinition(
            "contacts_update",
            title: "Update contact",
            description: "Makes targeted edits to a contact. Name fields replace only that field (null clears). add_* appends entries and keeps existing ones, such as adding a work phone without touching the mobile. update_* and remove_* use entry ids from contacts_get.",
            integration: .contacts,
            access: .write,
            input: UpdateInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let accounts = try await sharedAccounts(grant)
            let original = try await sharedContact(input.id, grant: grant)
            _ = try writableAccount(original.accountID, in: accounts)

            var contact = original
            contact.namePrefix = input.namePrefix.resolved(contact.namePrefix)?.nonEmpty
            contact.givenName = input.givenName.resolved(contact.givenName)?.nonEmpty
            contact.middleName = input.middleName.resolved(contact.middleName)?.nonEmpty
            contact.familyName = input.familyName.resolved(contact.familyName)?.nonEmpty
            contact.nameSuffix = input.nameSuffix.resolved(contact.nameSuffix)?.nonEmpty
            contact.nickname = input.nickname.resolved(contact.nickname)?.nonEmpty
            contact.organization = input.organization.resolved(contact.organization)?.nonEmpty
            contact.department = input.department.resolved(contact.department)?.nonEmpty
            contact.jobTitle = input.jobTitle.resolved(contact.jobTitle)?.nonEmpty
            switch input.birthday {
            case .unchanged: break
            case .clear: contact.birthday = nil
            case .set(let raw): contact.birthday = try raw.nonEmpty.map { raw throws(ToolError) in try Birthday.parse(raw) }
            }

            contact.phones = try Self.edit(contact.phones, kind: .phones, add: input.addPhones, update: input.updatePhones, remove: input.removePhones)
            contact.emails = try Self.edit(contact.emails, kind: .emails, add: input.addEmails, update: input.updateEmails, remove: input.removeEmails)
            contact.urls = try Self.edit(contact.urls, kind: .urls, add: input.addUrls, update: input.updateUrls, remove: input.removeUrls)
            contact.postalAddresses = try Self.editAddresses(
                contact.postalAddresses, add: input.addPostalAddresses, update: input.updatePostalAddresses, remove: input.removePostalAddresses)

            guard contact != original else { throw ToolError.invalidArgument("Nothing to change. Pass at least one field.") }
            guard contact.hasIdentity else { throw ToolError.invalidArgument("A contact needs a name, organization, email or phone.") }
            let updated = try await backendCall("Updating the contact") { try await backend.update(contact) }
            return try .encoding(ContactJSON(updated, accounts: accounts), summary: "Updated \(updated.displayName).")
        }
    }

    static func edit(
        _ entries: [LabeledValue], kind: ContactFields.EntryKind,
        add: [ContactFields.Entry]?, update: [ContactFields.EntryUpdate]?, remove: [String]?
    ) throws(ToolError) -> [LabeledValue] {
        var entries = entries
        for id in remove ?? [] {
            guard let index = entries.firstIndex(where: { $0.id == id }) else { throw unknownEntry(id, kind.rawValue) }
            entries.remove(at: index)
        }
        for change in update ?? [] {
            guard let index = entries.firstIndex(where: { $0.id == change.id }) else { throw unknownEntry(change.id, kind.rawValue) }
            entries[index].label = change.label.resolved(entries[index].label)?.nonEmpty
            if let value = change.value { entries[index].value = try kind.validate(value) }
        }
        entries += try ContactFields.validated(add ?? [], kind: kind)
        guard entries.count <= maxEntries * 2 else { throw .invalidArgument("A contact can have at most \(maxEntries * 2) \(kind.rawValue).") }
        return entries
    }

    static func editAddresses(
        _ addresses: [PostalAddress], add: [ContactFields.Address]?, update: [ContactFields.AddressUpdate]?, remove: [String]?
    ) throws(ToolError) -> [PostalAddress] {
        var addresses = addresses
        for id in remove ?? [] {
            guard let index = addresses.firstIndex(where: { $0.id == id }) else { throw unknownEntry(id, "postal_addresses") }
            addresses.remove(at: index)
        }
        for change in update ?? [] {
            guard let index = addresses.firstIndex(where: { $0.id == change.id }) else { throw unknownEntry(change.id, "postal_addresses") }
            change.apply(to: &addresses[index])
        }
        addresses += (add ?? []).map(\.address).filter { !$0.isEmpty }
        return addresses.filter { !$0.isEmpty }
    }

    private static func unknownEntry(_ id: String, _ field: String) -> ToolError {
        .invalidArgument("No \(field) entry has the id “\(id)”.", remedy: "Call contacts_get for current entry ids.")
    }

    var delete: ToolDefinition {
        ToolDefinition(
            "contacts_delete",
            title: "Delete contact",
            description: "Permanently deletes a contact from a shared account. It can't be recovered from MacBridgeMCP. Confirm with the user first.",
            integration: .contacts,
            access: .delete,
            input: IDInput.self
        ) { input, context in
            let grant = try await ready(context, .delete)
            let accounts = try await sharedAccounts(grant)
            let contact = try await sharedContact(input.id, grant: grant)
            _ = try writableAccount(contact.accountID, in: accounts)
            try await backendCall("Deleting the contact") { try await backend.delete(id: contact.id) }
            struct Output: Encodable { var deleted: Bool; var id: String; var name: String }
            return try .encoding(Output(deleted: true, id: contact.id, name: contact.displayName), summary: "Deleted \(contact.displayName).")
        }
    }
}
