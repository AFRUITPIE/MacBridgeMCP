import Contacts
import Foundation

// MARK: - Backend abstraction

struct ContactAccountInfo: Sendable, Equatable {
    let id: String
    let name: String
}

struct ContactGroupInfo: Sendable, Equatable {
    let id: String
    let name: String
    let accountID: String
    let accountName: String
}

struct ContactPostalAddressValue: Sendable, Equatable {
    var street: String = ""
    var city: String = ""
    var state: String = ""
    var postalCode: String = ""
    var country: String = ""
    var isoCountryCode: String = ""
}

struct ContactLabeledString: Sendable, Equatable {
    let id: String
    let label: String?
    let value: String
}

struct ContactLabeledAddress: Sendable, Equatable {
    let id: String
    let label: String?
    let value: ContactPostalAddressValue
}

struct ContactRecord: Sendable, Equatable {
    let id: String
    let accountID: String
    let accountName: String
    let isOrganization: Bool
    let formattedName: String
    let namePrefix: String
    let givenName: String
    let middleName: String
    let familyName: String
    let nameSuffix: String
    let nickname: String
    let organization: String
    let department: String
    let jobTitle: String
    let phones: [ContactLabeledString]
    let emails: [ContactLabeledString]
    let urls: [ContactLabeledString]
    let postalAddresses: [ContactLabeledAddress]
    let birthday: DateComponents?
    let relations: [ContactLabeledString]
}

struct ContactScalarPatch: Sendable, DefaultInitializable {
    var values: [String: String?] = [:]
    var updateBirthday = false
    var birthday: DateComponents?
}

protocol DefaultInitializable {
    init()
}

struct ContactStringEntryDraft: Sendable {
    let label: String?
    let value: String
}

struct ContactStringEntryUpdate: Sendable {
    let id: String
    let label: String?
    let updateLabel: Bool
    let value: String?
}

struct ContactAddressEntryDraft: Sendable {
    let label: String?
    let address: ContactPostalAddressValue
}

struct ContactAddressEntryUpdate: Sendable {
    let id: String
    let label: String?
    let updateLabel: Bool
    let street: String?
    let updateStreet: Bool
    let city: String?
    let updateCity: Bool
    let state: String?
    let updateState: Bool
    let postalCode: String?
    let updatePostalCode: Bool
    let country: String?
    let updateCountry: Bool
    let isoCountryCode: String?
    let updateISOCountryCode: Bool
}

struct ContactDraft: Sendable {
    let accountID: String
    let scalars: ContactScalarPatch
    let phones: [ContactStringEntryDraft]
    let emails: [ContactStringEntryDraft]
    let urls: [ContactStringEntryDraft]
    let postalAddresses: [ContactAddressEntryDraft]
}

struct ContactUpdatePayload: Sendable {
    let scalars: ContactScalarPatch
    let addPhones: [ContactStringEntryDraft]
    let updatePhones: [ContactStringEntryUpdate]
    let removePhones: [String]
    let addEmails: [ContactStringEntryDraft]
    let updateEmails: [ContactStringEntryUpdate]
    let removeEmails: [String]
    let addURLs: [ContactStringEntryDraft]
    let updateURLs: [ContactStringEntryUpdate]
    let removeURLs: [String]
    let addAddresses: [ContactAddressEntryDraft]
    let updateAddresses: [ContactAddressEntryUpdate]
    let removeAddresses: [String]
}

protocol ContactsBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func accounts() async throws -> [ContactAccountInfo]
    func searchContacts(query: String, accountIDs: Set<String>) async throws -> [ContactRecord]
    func contact(id: String, allowedAccountIDs: Set<String>) async throws -> (contact: ContactRecord?, inUnsharedAccount: Bool)
    func groups(in accountIDs: Set<String>) async throws -> [ContactGroupInfo]
    func groupExists(id: String) async -> Bool
    func groupMembers(groupID: String, accountIDs: Set<String>) async throws -> [ContactRecord]
    func createContact(_ draft: ContactDraft) async throws -> ContactRecord
    func updateContact(id: String, payload: ContactUpdatePayload, allowedAccountIDs: Set<String>) async throws -> ContactRecord
    func deleteContact(id: String, allowedAccountIDs: Set<String>) async throws -> String
    func displayNames(for handles: Set<String>) async throws -> [String: String]
}

// MARK: - Live Contacts.framework backend

final class CNContactsBackend: ContactsBackend, @unchecked Sendable {
    private let store = CNContactStore()
    private let queue = DispatchQueue(
        label: "\(MacBridgeIPC.appBundleIdentifier).contacts",
        qos: .userInitiated
    )

    private static var compactKeys: [CNKeyDescriptor] {
        [CNContactFormatter.descriptorForRequiredKeys(for: .fullName)] + [
            CNContactIdentifierKey, CNContactOrganizationNameKey, CNContactJobTitleKey,
            CNContactEmailAddressesKey, CNContactPhoneNumbersKey, CNContactPostalAddressesKey, CNContactTypeKey,
        ].map { $0 as CNKeyDescriptor }
    }

    private static var fullKeys: [CNKeyDescriptor] {
        compactKeys + ([
            CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey,
            CNContactNameSuffixKey, CNContactNicknameKey, CNContactDepartmentNameKey, CNContactUrlAddressesKey,
            CNContactBirthdayKey, CNContactPhoneticGivenNameKey, CNContactPhoneticFamilyNameKey,
            CNContactRelationsKey, CNContactDatesKey,
        ] as [String]).map { $0 as CNKeyDescriptor }
    }

    private static let labelMap: [String: String] = [
        "home": CNLabelHome, "work": CNLabelWork, "school": CNLabelSchool, "other": CNLabelOther,
        "mobile": CNLabelPhoneNumberMobile, "iphone": CNLabelPhoneNumberiPhone, "main": CNLabelPhoneNumberMain,
        "home_fax": CNLabelPhoneNumberHomeFax, "work_fax": CNLabelPhoneNumberWorkFax, "pager": CNLabelPhoneNumberPager,
        "icloud": CNLabelEmailiCloud, "homepage": CNLabelURLAddressHomePage,
    ]

    private func perform<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func permission() async -> PermissionState {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    func requestPermission() async -> PermissionState {
        _ = try? await store.requestAccess(for: .contacts)
        return await permission()
    }

    func accounts() async throws -> [ContactAccountInfo] {
        try await perform {
            try self.containers().map { ContactAccountInfo(id: $0.identifier, name: Self.containerName($0)) }
        }
    }

    func searchContacts(query: String, accountIDs: Set<String>) async throws -> [ContactRecord] {
        try await perform {
            let sharedContainers = try self.containers().filter { accountIDs.contains($0.identifier) }
            guard !sharedContainers.isEmpty else { return [] }
            let containerNames = Dictionary(uniqueKeysWithValues: sharedContainers.map { ($0.identifier, Self.containerName($0)) })

            let digits = query.filter(\.isNumber)
            let predicate: NSPredicate?
            if query.contains("@") {
                predicate = CNContact.predicateForContacts(matchingEmailAddress: query)
            } else if digits.count >= 4 && digits.count * 2 >= query.count {
                predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: query))
            } else {
                predicate = CNContact.predicateForContacts(matchingName: query)
            }

            var matchedByID: [String: CNContact] = [:]
            if let predicate {
                for contact in try self.fetch(predicate, keys: Self.compactKeys) {
                    matchedByID[contact.identifier] = contact
                }
            }

            // Map each matched contact to its container in O(1) per match rather than scanning the entire store.
            var results: [ContactRecord] = []
            var seen = Set<String>()
            for contact in matchedByID.values {
                if let container = try self.container(ofContactID: contact.identifier),
                   let accountName = containerNames[container.identifier] {
                    seen.insert(contact.identifier)
                    results.append(Self.record(from: contact, accountID: container.identifier, accountName: accountName, full: false))
                }
            }

            // For non-email/non-phone queries, also match organization names within shared containers.
            if !query.contains("@"), !(digits.count >= 4 && digits.count * 2 >= query.count) {
                let lower = query.lowercased()
                for container in sharedContainers {
                    let req = CNContactFetchRequest(keysToFetch: Self.compactKeys)
                    req.predicate = CNContact.predicateForContactsInContainer(withIdentifier: container.identifier)
                    req.unifyResults = false
                    let accountName = Self.containerName(container)
                    do {
                        try self.store.enumerateContacts(with: req) { contact, _ in
                            guard !seen.contains(contact.identifier),
                                  contact.organizationName.lowercased().contains(lower) else { return }
                            seen.insert(contact.identifier)
                            results.append(Self.record(from: contact, accountID: container.identifier, accountName: accountName, full: false))
                        }
                    } catch {
                        throw Self.mapError(error, "read contacts")
                    }
                }
            }

            return results
        }
    }

    func contact(id: String, allowedAccountIDs: Set<String>) async throws -> (contact: ContactRecord?, inUnsharedAccount: Bool) {
        try await perform {
            guard let found = try self.fetch(CNContact.predicateForContacts(withIdentifiers: [id]), keys: Self.fullKeys).first else {
                return (nil, false)
            }
            guard let container = try self.container(ofContactID: found.identifier) else {
                return (nil, true)
            }
            guard allowedAccountIDs.contains(container.identifier) else {
                return (nil, true)
            }
            return (Self.record(from: found, accountID: container.identifier, accountName: Self.containerName(container), full: true), false)
        }
    }

    func groups(in accountIDs: Set<String>) async throws -> [ContactGroupInfo] {
        try await perform {
            var out: [ContactGroupInfo] = []
            for container in try self.containers() where accountIDs.contains(container.identifier) {
                let groups = (try? self.store.groups(matching: CNGroup.predicateForGroupsInContainer(withIdentifier: container.identifier))) ?? []
                let accountName = Self.containerName(container)
                out += groups.map {
                    ContactGroupInfo(id: $0.identifier, name: $0.name, accountID: container.identifier, accountName: accountName)
                }
            }
            return out
        }
    }

    func groupExists(id: String) async -> Bool {
        (try? await perform {
            let groups = (try? self.store.groups(matching: CNGroup.predicateForGroups(withIdentifiers: [id]))) ?? []
            return !groups.isEmpty
        }) ?? false
    }

    func groupMembers(groupID: String, accountIDs: Set<String>) async throws -> [ContactRecord] {
        try await perform {
            let sharedContainers = try self.containers().filter { accountIDs.contains($0.identifier) }
            let containerNames = Dictionary(uniqueKeysWithValues: sharedContainers.map { ($0.identifier, Self.containerName($0)) })
            let contacts = try self.fetch(CNContact.predicateForContactsInGroup(withIdentifier: groupID), keys: Self.compactKeys)
            var results: [ContactRecord] = []
            for contact in contacts {
                if let container = try self.container(ofContactID: contact.identifier),
                   let accountName = containerNames[container.identifier] {
                    results.append(Self.record(from: contact, accountID: container.identifier, accountName: accountName, full: false))
                }
            }
            return results
        }
    }

    func createContact(_ draft: ContactDraft) async throws -> ContactRecord {
        try await perform {
            let containers = try self.containers()
            guard let target = containers.first(where: { $0.identifier == draft.accountID }) else {
                throw ToolError.stale("Contact account \(draft.accountID)")
            }
            let mutable = CNMutableContact()
            Self.applyScalars(draft.scalars, to: mutable)
            mutable.phoneNumbers = draft.phones.map {
                CNLabeledValue(label: Self.labelIn($0.label), value: CNPhoneNumber(stringValue: $0.value))
            }
            mutable.emailAddresses = draft.emails.map {
                CNLabeledValue(label: Self.labelIn($0.label), value: $0.value as NSString)
            }
            mutable.urlAddresses = draft.urls.map {
                CNLabeledValue(label: Self.labelIn($0.label), value: $0.value as NSString)
            }
            mutable.postalAddresses = draft.postalAddresses.map {
                CNLabeledValue(label: Self.labelIn($0.label), value: Self.makeAddress($0.address))
            }
            if mutable.givenName.isEmpty && mutable.familyName.isEmpty {
                mutable.contactType = .organization
            }
            let request = CNSaveRequest()
            request.add(mutable, toContainerWithIdentifier: target.identifier)
            do {
                try self.store.execute(request)
            } catch {
                throw Self.mapError(error, "create the contact")
            }
            return Self.record(from: mutable, accountID: target.identifier, accountName: Self.containerName(target), full: true)
        }
    }

    func updateContact(id: String, payload: ContactUpdatePayload, allowedAccountIDs: Set<String>) async throws -> ContactRecord {
        try await perform {
            guard let found = try self.fetch(CNContact.predicateForContacts(withIdentifiers: [id]), keys: Self.fullKeys).first else {
                throw ToolError.stale("The contact")
            }
            guard let container = try self.container(ofContactID: found.identifier),
                  allowedAccountIDs.contains(container.identifier) else {
                throw ToolError.notShared("This contact's account", integration: .contacts)
            }
            guard let mutable = found.mutableCopy() as? CNMutableContact else {
                throw ToolError(.internal, "Could not edit the contact.")
            }
            Self.applyScalars(payload.scalars, to: mutable)
            mutable.phoneNumbers = try Self.applyStringEdits(
                mutable.phoneNumbers,
                add: payload.addPhones,
                update: payload.updatePhones,
                remove: payload.removePhones,
                makeValue: { CNPhoneNumber(stringValue: $0) },
                field: "Phone"
            )
            mutable.emailAddresses = try Self.applyStringEdits(
                mutable.emailAddresses,
                add: payload.addEmails,
                update: payload.updateEmails,
                remove: payload.removeEmails,
                makeValue: { $0 as NSString },
                field: "Email"
            )
            mutable.urlAddresses = try Self.applyStringEdits(
                mutable.urlAddresses,
                add: payload.addURLs,
                update: payload.updateURLs,
                remove: payload.removeURLs,
                makeValue: { $0 as NSString },
                field: "URL"
            )
            mutable.postalAddresses = try Self.applyAddressEdits(
                mutable.postalAddresses,
                add: payload.addAddresses,
                update: payload.updateAddresses,
                remove: payload.removeAddresses
            )

            let request = CNSaveRequest()
            request.update(mutable)
            do {
                try self.store.execute(request)
            } catch {
                throw Self.mapError(error, "update the contact")
            }
            return Self.record(from: mutable, accountID: container.identifier, accountName: Self.containerName(container), full: true)
        }
    }

    func deleteContact(id: String, allowedAccountIDs: Set<String>) async throws -> String {
        try await perform {
            guard let found = try self.fetch(CNContact.predicateForContacts(withIdentifiers: [id]), keys: Self.fullKeys).first else {
                throw ToolError.stale("The contact")
            }
            guard let container = try self.container(ofContactID: found.identifier),
                  allowedAccountIDs.contains(container.identifier) else {
                throw ToolError.notShared("This contact's account", integration: .contacts)
            }
            guard let mutable = found.mutableCopy() as? CNMutableContact else {
                throw ToolError(.internal, "Could not delete the contact.")
            }
            let displayName = Self.formattedName(found)
            let request = CNSaveRequest()
            request.delete(mutable)
            do {
                try self.store.execute(request)
            } catch {
                throw Self.mapError(error, "delete the contact")
            }
            return displayName
        }
    }

    func displayNames(for handles: Set<String>) async throws -> [String: String] {
        guard await permission().isUsable, !handles.isEmpty else { return [:] }
        return try await perform {
            let keys: [CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            ] + [
                CNContactNicknameKey, CNContactGivenNameKey, CNContactOrganizationNameKey,
                CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
            ].map { $0 as CNKeyDescriptor }
            let useNorthAmericanLocalNumbers = ["US", "CA"].contains(Locale.current.region?.identifier ?? "")
            let wanted = Set(handles.compactMap { ContactsProvider.addressKey($0, northAmerican: useNorthAmericanLocalNumbers) })
            var labelsByAddress: [String: Set<String>] = [:]
            let request = CNContactFetchRequest(keysToFetch: keys)
            try? self.store.enumerateContacts(with: request) { contact, _ in
                guard let label = Self.messageLabel(for: contact) else { return }
                let addresses = contact.emailAddresses.map { $0.value as String }
                    + contact.phoneNumbers.map { $0.value.stringValue }
                for address in addresses {
                    if let key = ContactsProvider.addressKey(address, northAmerican: useNorthAmericanLocalNumbers),
                       wanted.contains(key) {
                        labelsByAddress[key, default: []].insert(label)
                    }
                }
            }

            var names: [String: String] = [:]
            for handle in handles {
                guard let key = ContactsProvider.addressKey(handle, northAmerican: useNorthAmericanLocalNumbers) else { continue }
                if let labels = labelsByAddress[key] {
                    if labels.count == 1 { names[handle] = labels.first }
                    continue
                }
                let predicate = handle.contains("@")
                    ? CNContact.predicateForContacts(matchingEmailAddress: handle)
                    : CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: handle))
                guard let matches = try? self.store.unifiedContacts(matching: predicate, keysToFetch: keys) else { continue }
                let labels = Set(matches.compactMap(Self.messageLabel))
                if labels.count == 1 { names[handle] = labels.first }
            }
            return names
        }
    }

    // MARK: Private helpers

    private func containers() throws -> [CNContainer] {
        do {
            return try store.containers(matching: nil)
        } catch {
            throw Self.mapError(error, "list contact accounts")
        }
    }

    private func container(ofContactID id: String) throws -> CNContainer? {
        do {
            return try store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: id)).first
        } catch {
            throw Self.mapError(error, "check contact account")
        }
    }

    private func fetch(_ predicate: NSPredicate, keys: [CNKeyDescriptor]) throws -> [CNContact] {
        let req = CNContactFetchRequest(keysToFetch: keys)
        req.predicate = predicate
        req.unifyResults = false
        var out: [CNContact] = []
        do {
            try store.enumerateContacts(with: req) { contact, _ in out.append(contact) }
        } catch {
            throw Self.mapError(error, "read contacts")
        }
        return out
    }

    private static func containerName(_ container: CNContainer) -> String {
        if !container.name.isEmpty { return container.name }
        switch container.type {
        case .local: return "On My Mac"
        case .exchange: return "Exchange"
        case .cardDAV: return "iCloud / CardDAV"
        default: return "Contacts"
        }
    }

    private static func labelIn(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return labelMap[raw.lowercased()] ?? raw
    }

    private static func labelOut(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let key = labelMap.first(where: { $0.value == raw })?.key { return key }
        return CNLabeledValue<NSString>.localizedString(forLabel: raw)
    }

    private static func formattedName(_ contact: CNContact) -> String {
        CNContactFormatter.string(from: contact, style: .fullName)
            ?? (contact.organizationName.isEmpty ? "(No name)" : contact.organizationName)
    }

    private static func messageLabel(for contact: CNContact) -> String? {
        if !contact.nickname.isEmpty { return contact.nickname }
        if !contact.givenName.isEmpty { return contact.givenName }
        return CNContactFormatter.string(from: contact, style: .fullName)
            ?? (contact.organizationName.isEmpty ? nil : contact.organizationName)
    }

    private static func makeAddress(_ value: ContactPostalAddressValue) -> CNMutablePostalAddress {
        let postal = CNMutablePostalAddress()
        postal.street = value.street
        postal.city = value.city
        postal.state = value.state
        postal.postalCode = value.postalCode
        postal.country = value.country
        postal.isoCountryCode = value.isoCountryCode
        return postal
    }

    private static func applyScalars(_ patch: ContactScalarPatch, to mutable: CNMutableContact) {
        for (key, value) in patch.values {
            let text = value ?? ""
            switch key {
            case "name_prefix": mutable.namePrefix = text
            case "given_name": mutable.givenName = text
            case "middle_name": mutable.middleName = text
            case "family_name": mutable.familyName = text
            case "name_suffix": mutable.nameSuffix = text
            case "nickname": mutable.nickname = text
            case "organization": mutable.organizationName = text
            case "department": mutable.departmentName = text
            case "job_title": mutable.jobTitle = text
            default: break
            }
        }
        if patch.updateBirthday {
            mutable.birthday = patch.birthday
        }
    }

    private static func applyStringEdits<T>(
        _ list: [CNLabeledValue<T>],
        add: [ContactStringEntryDraft],
        update: [ContactStringEntryUpdate],
        remove: [String],
        makeValue: (String) -> T,
        field: String
    ) throws -> [CNLabeledValue<T>] {
        var out = list
        for id in remove {
            guard let index = out.firstIndex(where: { $0.identifier == id }) else {
                throw ToolError.stale("\(field) entry \(id)")
            }
            out.remove(at: index)
        }
        for item in update {
            guard let index = out.firstIndex(where: { $0.identifier == item.id }) else {
                throw ToolError.stale("\(field) entry \(item.id)")
            }
            var entry = out[index]
            if let value = item.value {
                entry = entry.settingValue(makeValue(value))
            }
            if item.updateLabel {
                entry = entry.settingLabel(labelIn(item.label))
            }
            out[index] = entry
        }
        out += add.map { CNLabeledValue(label: labelIn($0.label), value: makeValue($0.value)) }
        return out
    }

    private static func applyAddressEdits(
        _ list: [CNLabeledValue<CNPostalAddress>],
        add: [ContactAddressEntryDraft],
        update: [ContactAddressEntryUpdate],
        remove: [String]
    ) throws -> [CNLabeledValue<CNPostalAddress>] {
        var out = list
        for id in remove {
            guard let index = out.firstIndex(where: { $0.identifier == id }) else {
                throw ToolError.stale("Address entry \(id)")
            }
            out.remove(at: index)
        }
        for item in update {
            guard let index = out.firstIndex(where: { $0.identifier == item.id }) else {
                throw ToolError.stale("Address entry \(item.id)")
            }
            var entry = out[index]
            if let mutable = entry.value.mutableCopy() as? CNMutablePostalAddress {
                if item.updateStreet { mutable.street = item.street ?? "" }
                if item.updateCity { mutable.city = item.city ?? "" }
                if item.updateState { mutable.state = item.state ?? "" }
                if item.updatePostalCode { mutable.postalCode = item.postalCode ?? "" }
                if item.updateCountry { mutable.country = item.country ?? "" }
                if item.updateISOCountryCode { mutable.isoCountryCode = item.isoCountryCode ?? "" }
                entry = entry.settingValue(mutable)
            }
            if item.updateLabel {
                entry = entry.settingLabel(labelIn(item.label))
            }
            out[index] = entry
        }
        out += add.map { CNLabeledValue(label: labelIn($0.label), value: makeAddress($0.address)) }
        return out
    }

    private static func record(from contact: CNContact, accountID: String, accountName: String, full: Bool) -> ContactRecord {
        let phones = contact.phoneNumbers.map {
            ContactLabeledString(id: $0.identifier, label: labelOut($0.label), value: $0.value.stringValue)
        }
        let emails = contact.emailAddresses.map {
            ContactLabeledString(id: $0.identifier, label: labelOut($0.label), value: $0.value as String)
        }
        let addresses = contact.postalAddresses.map {
            ContactLabeledAddress(
                id: $0.identifier,
                label: labelOut($0.label),
                value: ContactPostalAddressValue(
                    street: $0.value.street,
                    city: $0.value.city,
                    state: $0.value.state,
                    postalCode: $0.value.postalCode,
                    country: $0.value.country,
                    isoCountryCode: $0.value.isoCountryCode
                )
            )
        }
        let urls = full ? contact.urlAddresses.map {
            ContactLabeledString(id: $0.identifier, label: labelOut($0.label), value: $0.value as String)
        } : []
        let relations = full ? contact.contactRelations.map {
            ContactLabeledString(id: $0.identifier, label: labelOut($0.label), value: $0.value.name)
        } : []

        return ContactRecord(
            id: contact.identifier,
            accountID: accountID,
            accountName: accountName,
            isOrganization: contact.contactType == .organization,
            formattedName: formattedName(contact),
            namePrefix: full ? contact.namePrefix : "",
            givenName: full ? contact.givenName : "",
            middleName: full ? contact.middleName : "",
            familyName: full ? contact.familyName : "",
            nameSuffix: full ? contact.nameSuffix : "",
            nickname: full ? contact.nickname : "",
            organization: contact.organizationName,
            department: full ? contact.departmentName : "",
            jobTitle: contact.jobTitle,
            phones: phones,
            emails: emails,
            urls: urls,
            postalAddresses: addresses,
            birthday: full ? contact.birthday : nil,
            relations: relations
        )
    }

    private static func mapError(_ error: Error, _ action: String) -> ToolError {
        if let toolError = error as? ToolError { return toolError }
        let nsError = error as NSError
        if nsError.domain == CNErrorDomain {
            switch CNError.Code(rawValue: nsError.code) {
            case .authorizationDenied:
                return ToolError(
                    .permissionDenied,
                    "macOS has denied MacBridgeMCP access to Contacts.",
                    remedy: "Ask the user to allow MacBridgeMCP in System Settings › Privacy & Security › Contacts."
                )
            case .recordDoesNotExist, .recordIdentifierInvalid:
                return ToolError.stale("The contact")
            case .policyViolation, .insertedRecordAlreadyExists:
                return ToolError(.unsupported, "This account does not allow that change.")
            case .validationMultipleErrors, .validationTypeMismatch, .validationConfigurationError:
                return ToolError(.invalidArgument, nsError.localizedDescription)
            default:
                break
            }
        }
        return ToolError(.internal, "Could not \(action): \(nsError.localizedDescription)")
    }
}

// MARK: - Provider

final class ContactsProvider: IntegrationProvider {
    static let shared = ContactsProvider()
    let integration = Integration.contacts
    let privacySettingsURL = Providers.privacyURL("Privacy_Contacts")
    private let backend: any ContactsBackend

    private static let scalarKeys = [
        "name_prefix", "given_name", "middle_name", "family_name",
        "name_suffix", "nickname", "organization", "department", "job_title",
    ]

    init(backend: any ContactsBackend = CNContactsBackend()) {
        self.backend = backend
    }

    func permission() async -> PermissionState { await backend.permission() }
    func requestPermission() async -> PermissionState { await backend.requestPermission() }

    func resources() async throws -> [ResourceItem] {
        try await requirePermission()
        return try await backend.accounts().map {
            ResourceItem(id: $0.id, title: $0.name, group: "Contact accounts")
        }
    }

    func displayNames(for handles: Set<String>) async throws -> [String: String] {
        try await backend.displayNames(for: handles)
    }

    /// Normalizes email addresses and phone numbers for matching Messages handles against Contacts.
    static func addressKey(_ raw: String, northAmerican: Bool) -> String? {
        // Strip invisible Unicode bidi control characters and non-breaking spaces common in Apple Contacts.
        let cleaned = String(raw.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF:
                return false
            default:
                return true
            }
        }).trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.contains("@") {
            return "email:" + cleaned.lowercased()
        }
        guard cleaned.allSatisfy({ $0.isNumber || "+().- ".contains($0) || $0.isWhitespace }) else {
            return nil
        }
        var digits = cleaned.compactMap(\.wholeNumberValue).map(String.init).joined()
        guard !digits.isEmpty else { return nil }
        if digits.hasPrefix("00") { digits.removeFirst(2) }
        if northAmerican, digits.count == 11, digits.hasPrefix("1") { digits.removeFirst() }
        return "phone:" + digits
    }

    // MARK: Formatting

    private func compactJSON(_ contact: ContactRecord) -> JSONValue {
        let phone = contact.phones.first
        return .compact([
            "id": .string(contact.id),
            "name": .string(contact.formattedName),
            "organization": contact.organization.isEmpty ? .null : .string(contact.organization),
            "job_title": contact.jobTitle.isEmpty ? .null : .string(contact.jobTitle),
            "email": .from(contact.emails.first?.value),
            "phone": phone.map { .compact(["value": .string($0.value), "label": .from($0.label)]) } ?? .null,
            "city": .from(contact.postalAddresses.first.flatMap { $0.value.city.isEmpty ? nil : $0.value.city }),
            "account": .string(contact.accountName),
        ])
    }

    private func fullJSON(_ contact: ContactRecord) -> JSONValue {
        func nonEmpty(_ value: String) -> JSONValue { value.isEmpty ? .null : .string(value) }
        func renderStrings(_ entries: [ContactLabeledString]) -> JSONValue {
            .array(entries.map {
                .compact(["id": .string($0.id), "label": .from($0.label), "value": .string($0.value)])
            })
        }
        let birthday: JSONValue = contact.birthday.map { comps in
            let text = comps.year.map { String(format: "%04d-%02d-%02d", $0, comps.month ?? 0, comps.day ?? 0) }
                ?? String(format: "--%02d-%02d", comps.month ?? 0, comps.day ?? 0)
            return .string(text)
        } ?? .null

        return .compact([
            "id": .string(contact.id),
            "name": .string(contact.formattedName),
            "account": .string(contact.accountName),
            "kind": .string(contact.isOrganization ? "organization" : "person"),
            "name_prefix": nonEmpty(contact.namePrefix),
            "given_name": nonEmpty(contact.givenName),
            "middle_name": nonEmpty(contact.middleName),
            "family_name": nonEmpty(contact.familyName),
            "name_suffix": nonEmpty(contact.nameSuffix),
            "nickname": nonEmpty(contact.nickname),
            "organization": nonEmpty(contact.organization),
            "department": nonEmpty(contact.department),
            "job_title": nonEmpty(contact.jobTitle),
            "phones": renderStrings(contact.phones),
            "emails": renderStrings(contact.emails),
            "urls": renderStrings(contact.urls),
            "postal_addresses": .array(contact.postalAddresses.map { entry in
                .compact([
                    "id": .string(entry.id),
                    "label": .from(entry.label),
                    "value": .compact([
                        "street": nonEmpty(entry.value.street),
                        "city": nonEmpty(entry.value.city),
                        "state": nonEmpty(entry.value.state),
                        "postal_code": nonEmpty(entry.value.postalCode),
                        "country": nonEmpty(entry.value.country),
                        "iso_country_code": nonEmpty(entry.value.isoCountryCode),
                    ]),
                ])
            }),
            "birthday": birthday,
            "relations": renderStrings(contact.relations),
        ])
    }

    // MARK: Argument parsing

    private func parseScalars(_ args: Args) throws -> ContactScalarPatch {
        var patch = ContactScalarPatch()
        for key in Self.scalarKeys where args.isPresent(key) {
            patch.values[key] = try args.string(key)
        }
        if args.isPresent("birthday") {
            patch.updateBirthday = true
            if let raw = try args.string("birthday") {
                patch.birthday = try DateCodec.parseBirthday(raw, field: "birthday")
            } else {
                patch.birthday = nil
            }
        }
        return patch
    }

    private func parseStringDraft(_ args: Args, requireEmail: Bool = false) throws -> ContactStringEntryDraft {
        let value = try args.requiredString("value")
        if requireEmail && !value.contains("@") {
            throw ToolError.invalid("“\(value)” is not an email address.")
        }
        return ContactStringEntryDraft(label: try args.string("label"), value: value)
    }

    private func parseStringUpdate(_ args: Args, requireEmail: Bool = false) throws -> ContactStringEntryUpdate {
        let id = try args.requiredString("id")
        var value: String?
        if args.isPresent("value") {
            let trimmed = try args.requiredString("value")
            if requireEmail && !trimmed.contains("@") {
                throw ToolError.invalid("“\(trimmed)” is not an email address.")
            }
            value = trimmed
        }
        return ContactStringEntryUpdate(
            id: id,
            label: try args.string("label"),
            updateLabel: args.isPresent("label"),
            value: value
        )
    }

    private func parseAddressDraft(_ args: Args) throws -> ContactAddressEntryDraft {
        let address = ContactPostalAddressValue(
            street: try args.string("street") ?? "",
            city: try args.string("city") ?? "",
            state: try args.string("state") ?? "",
            postalCode: try args.string("postal_code") ?? "",
            country: try args.string("country") ?? "",
            isoCountryCode: try args.string("iso_country_code") ?? ""
        )
        return ContactAddressEntryDraft(label: try args.string("label"), address: address)
    }

    private func parseAddressUpdate(_ args: Args) throws -> ContactAddressEntryUpdate {
        ContactAddressEntryUpdate(
            id: try args.requiredString("id"),
            label: try args.string("label"),
            updateLabel: args.isPresent("label"),
            street: try args.string("street"),
            updateStreet: args.isPresent("street"),
            city: try args.string("city"),
            updateCity: args.isPresent("city"),
            state: try args.string("state"),
            updateState: args.isPresent("state"),
            postalCode: try args.string("postal_code"),
            updatePostalCode: args.isPresent("postal_code"),
            country: try args.string("country"),
            updateCountry: args.isPresent("country"),
            isoCountryCode: try args.string("iso_country_code"),
            updateISOCountryCode: args.isPresent("iso_country_code")
        )
    }

    private func sharedAccountIDs(_ grant: IntegrationGrant) async throws -> [ContactAccountInfo] {
        let shared = try await backend.accounts().filter { grant.selected.contains($0.id) }
        guard !shared.isEmpty else {
            throw ToolError(
                .notShared,
                "No contact accounts are shared.",
                remedy: "Ask the user to choose accounts in MacBridgeMCP Settings › Contacts."
            )
        }
        return shared
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let entry: ([String: JSONValue]) -> JSONValue = { extra in
            Schema.object(
                ["label": Schema.string("Label: home, work, mobile, iphone, main, other, school, home_fax, work_fax, pager, or custom text")]
                    .merging(extra) { a, _ in a }
            )
        }
        let valueEntry = entry(["value": Schema.string("Value")])
        let addressEntry = entry([
            "street": Schema.string("Street"),
            "city": Schema.string("City"),
            "state": Schema.string("State/region"),
            "postal_code": Schema.string("Postal code"),
            "country": Schema.string("Country"),
            "iso_country_code": Schema.string("ISO country code"),
        ])
        func withID(_ schema: JSONValue) -> JSONValue {
            var object = schema.objectValue ?? [:]
            var props = object["properties"]?.objectValue ?? [:]
            props["id"] = Schema.string("Entry id from contacts_get")
            object["properties"] = .object(props)
            object["required"] = ["id"]
            return .object(object)
        }
        var scalarProps: [String: JSONValue] = [:]
        for key in Self.scalarKeys {
            scalarProps[key] = Schema.string(key.replacingOccurrences(of: "_", with: " ").capitalized)
        }
        scalarProps["birthday"] = Schema.string("Birthday YYYY-MM-DD or --MM-DD")

        var updateProps = scalarProps
        for (key, schema) in [("phones", valueEntry), ("emails", valueEntry), ("urls", valueEntry), ("postal_addresses", addressEntry)] {
            updateProps["add_\(key)"] = Schema.array(schema, "New \(key) entries to add (existing entries are kept)")
            updateProps["update_\(key)"] = Schema.array(withID(schema), "Existing \(key) entries to change, by id")
            updateProps["remove_\(key)"] = Schema.stringArray("Ids of \(key) entries to remove")
        }

        return [
            ToolSpec(
                name: "contacts_search",
                integration: .contacts,
                access: .read,
                title: "Search contacts",
                description: "Finds contacts in shared accounts by name, organization, email, or phone. Returns compact matches (name, organization, one email, one phone, city, account) so people with the same name can be told apart. Use contacts_get for all fields.",
                input: Schema.object([
                    "query": Schema.string("Name, organization, email address, or phone number"),
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ], required: ["query"]),
                output: Schema.listOutput("contacts", item: Schema.anyObject),
                handler: { [self] args, ctx in try await searchContacts(args, ctx) }
            ),
            ToolSpec(
                name: "contacts_get",
                integration: .contacts,
                access: .read,
                title: "Get contact",
                description: "Returns all supported fields of one contact. Each phone, email, URL, and address has an id for targeted edits with contacts_update.",
                input: Schema.object(["id": Schema.string("Contact ID")], required: ["id"]),
                output: Schema.output(["contact": Schema.anyObject], required: ["contact"]),
                handler: { [self] args, ctx in try await getContact(args, ctx) }
            ),
            ToolSpec(
                name: "contacts_list_groups",
                integration: .contacts,
                access: .read,
                title: "List contact groups",
                description: "Lists contact groups in shared accounts.",
                input: Schema.object([:]),
                output: Schema.listOutput("groups", item: Schema.anyObject, paged: false),
                handler: { [self] args, ctx in try await listGroups(args, ctx) }
            ),
            ToolSpec(
                name: "contacts_list_group_members",
                integration: .contacts,
                access: .read,
                title: "List group members",
                description: "Lists contacts in a group (compact form, paginated).",
                input: Schema.object([
                    "group_id": Schema.string("Group ID"),
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ], required: ["group_id"]),
                output: Schema.listOutput("contacts", item: Schema.anyObject),
                handler: { [self] args, ctx in try await listGroupMembers(args, ctx) }
            ),
            ToolSpec(
                name: "contacts_create",
                integration: .contacts,
                access: .write,
                title: "Create contact",
                description: "Creates a contact in a shared account. Use idempotency_key to avoid duplicates on retry.",
                input: Schema.object(scalarProps.merging([
                    "account_id": Schema.string("Shared contact account (container) ID. Optional if only one is shared."),
                    "phones": Schema.array(valueEntry, "Phone numbers"),
                    "emails": Schema.array(valueEntry, "Email addresses"),
                    "urls": Schema.array(valueEntry, "URLs"),
                    "postal_addresses": Schema.array(addressEntry, "Addresses"),
                    "idempotency_key": Schema.idempotencyKey,
                ]) { a, _ in a }),
                output: Schema.output(["contact": Schema.anyObject], required: ["contact"]),
                handler: { [self] args, ctx in try await createContact(args, ctx) }
            ),
            ToolSpec(
                name: "contacts_delete",
                integration: .contacts,
                access: .delete,
                title: "Delete contact",
                description: "Permanently deletes a contact from a shared account. This cannot be undone from MacBridgeMCP.",
                input: Schema.object(["id": Schema.string("Contact ID")], required: ["id"]),
                output: Schema.output(["deleted": ["type": "boolean"], "name": ["type": "string"]]),
                handler: { [self] args, ctx in try await deleteContact(args, ctx) }
            ),
            ToolSpec(
                name: "contacts_update",
                integration: .contacts,
                access: .write,
                title: "Update contact",
                description: "Makes targeted edits to a contact. Scalar fields replace only that field (null clears). add_* appends entries and keeps existing ones, e.g. add a work phone without touching the mobile. update_*/remove_* use entry ids from contacts_get.",
                input: Schema.object(updateProps.merging(["id": Schema.string("Contact ID")]) { a, _ in a }, required: ["id"]),
                output: Schema.output(["contact": Schema.anyObject], required: ["contact"]),
                handler: { [self] args, ctx in try await updateContact(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func searchContacts(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .read)
        try await requirePermission()
        let query = try args.requiredString("query").trimmingCharacters(in: .whitespacesAndNewlines)
        let shared = try await sharedAccountIDs(grant)
        var found = try await backend.searchContacts(query: query, accountIDs: Set(shared.map(\.id)))
        found.sort { $0.formattedName.localizedCaseInsensitiveCompare($1.formattedName) == .orderedAscending }
        let page = try Paging.page(found, args: args, limit: args.limit(default: 10))
        return ToolOutput(.compact([
            "contacts": .array(page.items.map(compactJSON)),
            "total": .int(found.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func getContact(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .read)
        try await requirePermission()
        let shared = try await sharedAccountIDs(grant)
        let id = try args.requiredString("id")
        let lookup = try await backend.contact(id: id, allowedAccountIDs: Set(shared.map(\.id)))
        if let found = lookup.contact {
            return ToolOutput(["contact": fullJSON(found)])
        }
        throw lookup.inUnsharedAccount
            ? ToolError.notShared("This contact's account", integration: .contacts)
            : ToolError.stale("The contact")
    }

    private func listGroups(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .read)
        try await requirePermission()
        let groups = try await backend.groups(in: grant.selected)
        return ToolOutput(["groups": .array(groups.map {
            ["id": .string($0.id), "name": .string($0.name), "account": .string($0.accountName)]
        })])
    }

    private func listGroupMembers(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .read)
        try await requirePermission()
        let groupID = try args.requiredString("group_id")
        let shared = try await sharedAccountIDs(grant)
        let sharedIDs = Set(shared.map(\.id))
        let groups = try await backend.groups(in: sharedIDs)
        guard groups.contains(where: { $0.id == groupID }) else {
            let exists = await backend.groupExists(id: groupID)
            throw exists
                ? ToolError.notShared("This group's account", integration: .contacts)
                : ToolError.stale("The group")
        }
        var members = try await backend.groupMembers(groupID: groupID, accountIDs: sharedIDs)
        members.sort { $0.formattedName.localizedCaseInsensitiveCompare($1.formattedName) == .orderedAscending }
        let page = try Paging.page(members, args: args, limit: args.limit())
        return ToolOutput(.compact([
            "contacts": .array(page.items.map(compactJSON)),
            "total": .int(members.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func createContact(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .write)
        try await requirePermission()
        let shared = try await sharedAccountIDs(grant)
        let target: ContactAccountInfo
        if let id = try args.string("account_id") {
            guard let match = shared.first(where: { $0.id == id }) else {
                throw ToolError.notShared("Contact account \(id)", integration: .contacts)
            }
            target = match
        } else if shared.count == 1 {
            target = shared[0]
        } else {
            throw ToolError(
                .ambiguous,
                "More than one contact account is shared.",
                remedy: "Pass “account_id”.",
                details: .array(shared.map { ["id": .string($0.id), "name": .string($0.name)] })
            )
        }

        let scalars = try parseScalars(args)
        let given = (scalars.values["given_name"] ?? nil) ?? ""
        let family = (scalars.values["family_name"] ?? nil) ?? ""
        let org = (scalars.values["organization"] ?? nil) ?? ""
        guard !(given + family + org).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError.invalid("Provide at least given_name, family_name, or organization.")
        }

        let draft = ContactDraft(
            accountID: target.id,
            scalars: scalars,
            phones: try (args.objectArray("phones") ?? []).map { try parseStringDraft($0) },
            emails: try (args.objectArray("emails") ?? []).map { try parseStringDraft($0, requireEmail: true) },
            urls: try (args.objectArray("urls") ?? []).map { try parseStringDraft($0) },
            postalAddresses: try (args.objectArray("postal_addresses") ?? []).map(parseAddressDraft)
        )

        return try await Idempotent.run(tool: "contacts_create", args: args, context: ctx) { _ in
            let created = try await backend.createContact(draft)
            return ToolOutput(["contact": compactJSON(created)], summary: "Created contact.")
        }
    }

    private func updateContact(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .write)
        try await requirePermission()
        let shared = try await sharedAccountIDs(grant)
        let id = try args.requiredString("id")
        let payload = ContactUpdatePayload(
            scalars: try parseScalars(args),
            addPhones: try (args.objectArray("add_phones") ?? []).map { try parseStringDraft($0) },
            updatePhones: try (args.objectArray("update_phones") ?? []).map { try parseStringUpdate($0) },
            removePhones: try args.stringArray("remove_phones") ?? [],
            addEmails: try (args.objectArray("add_emails") ?? []).map { try parseStringDraft($0, requireEmail: true) },
            updateEmails: try (args.objectArray("update_emails") ?? []).map { try parseStringUpdate($0, requireEmail: true) },
            removeEmails: try args.stringArray("remove_emails") ?? [],
            addURLs: try (args.objectArray("add_urls") ?? []).map { try parseStringDraft($0) },
            updateURLs: try (args.objectArray("update_urls") ?? []).map { try parseStringUpdate($0) },
            removeURLs: try args.stringArray("remove_urls") ?? [],
            addAddresses: try (args.objectArray("add_postal_addresses") ?? []).map(parseAddressDraft),
            updateAddresses: try (args.objectArray("update_postal_addresses") ?? []).map(parseAddressUpdate),
            removeAddresses: try args.stringArray("remove_postal_addresses") ?? []
        )
        let updated = try await backend.updateContact(id: id, payload: payload, allowedAccountIDs: Set(shared.map(\.id)))
        return ToolOutput(["contact": fullJSON(updated)], summary: "Updated contact.")
    }

    private func deleteContact(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.contacts, .delete)
        try await requirePermission()
        let shared = try await sharedAccountIDs(grant)
        let deletedName = try await backend.deleteContact(
            id: try args.requiredString("id"),
            allowedAccountIDs: Set(shared.map(\.id))
        )
        return ToolOutput(["deleted": true, "name": .string(deletedName)])
    }
}
