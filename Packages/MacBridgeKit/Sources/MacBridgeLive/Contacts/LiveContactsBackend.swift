import Contacts
import Foundation
import MacBridgeCore
public import MacBridgeIntegrations

/// Contacts over the Contacts framework. Contacts are read per account (container),
/// never unified, so sharing one account never reveals cards from another.
/// Notes aren't read: they need an entitlement Apple grants case by case.
public struct LiveContactsBackend: ContactsBackend {
    private let box = StoreBox()

    public init() {}

    /// `CNContactStore` isn't `Sendable`; every use runs on one serial queue.
    private final class StoreBox: @unchecked Sendable {
        let store = CNContactStore()
        let queue = BlockingQueue(label: "com.haydenhong.MacBridgeMCP.contacts")

        func perform<T: Sendable>(_ body: @escaping @Sendable (CNContactStore) throws -> T) async throws -> T {
            try await queue.run { try body(self.store) }
        }
    }

    public func permission() async -> PermissionState {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: .authorized
        case .limited: .limited
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    public func requestPermission() async -> PermissionState {
        _ = try? await CNContactStore().requestAccess(for: .contacts)
        return await permission()
    }

    /// Names for phone numbers and email addresses, for labeling Messages conversations.
    /// Empty unless Contacts access was already granted; never prompts.
    public func displayNames(for handles: Set<String>) async -> [String: String] {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized, !handles.isEmpty else { return [:] }
        // One pass over every contact. Asking Contacts about each phone number found
        // none of them, even numbers saved exactly as Messages stores them.
        return (try? await box.perform { store in
            var index = HandleIndex()
            let keys: [any CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactPhoneNumbersKey as any CNKeyDescriptor,
                CNContactEmailAddressesKey as any CNKeyDescriptor,
            ]
            try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
                guard let name = CNContactFormatter.string(from: contact, style: .fullName), !name.isEmpty else { return }
                index.add(name: name, phones: contact.phoneNumbers.map(\.value.stringValue), emails: contact.emailAddresses.map { $0.value as String })
            }
            return index.names(for: handles)
        }) ?? [:]
    }

    public func accounts() async throws -> [ContactAccount] {
        try await box.perform { store in
            try store.containers(matching: nil).map {
                ContactAccount(id: $0.identifier, title: ContactMapping.title($0), isWritable: true)
            }
        }
    }

    public func contacts(in accountIDs: Set<String>) async throws -> [Contact] {
        try await box.perform { store in
            try accountIDs.sorted().flatMap { id in
                try ContactMapping.fetch(CNContact.predicateForContactsInContainer(withIdentifier: id), in: store).map { ContactMapping.contact($0, accountID: id) }
            }
        }
    }

    public func contact(id: String) async throws -> Contact? {
        try await box.perform { store in try ContactMapping.contact(id: id, in: store) }
    }

    public func groups(in accountIDs: Set<String>) async throws -> [ContactGroup] {
        try await box.perform { store in
            try accountIDs.sorted().flatMap { accountID in
                try store.groups(matching: CNGroup.predicateForGroupsInContainer(withIdentifier: accountID)).map {
                    ContactGroup(id: $0.identifier, name: $0.name, accountID: accountID)
                }
            }
        }
    }

    public func members(ofGroup groupID: String) async throws -> [Contact] {
        try await box.perform { store in
            guard let accountID = try store.containers(matching: CNContainer.predicateForContainerOfGroup(withIdentifier: groupID)).first?.identifier else { return [] }
            return try ContactMapping.fetch(CNContact.predicateForContactsInGroup(withIdentifier: groupID), in: store).map { ContactMapping.contact($0, accountID: accountID) }
        }
    }

    public func create(_ contact: Contact, in accountID: String) async throws -> Contact {
        try await box.perform { store in
            let card = CNMutableContact()
            ContactMapping.apply(contact, to: card)
            let request = CNSaveRequest()
            request.add(card, toContainerWithIdentifier: accountID)
            try ContactMapping.execute(request, in: store)
            guard let saved = try ContactMapping.contact(id: card.identifier, in: store) else { throw ToolError(.internalError, "The contact was saved but couldn't be read back.") }
            return saved
        }
    }

    public func update(_ contact: Contact) async throws -> Contact {
        try await box.perform { store in
            guard let existing = try ContactMapping.fetch(CNContact.predicateForContacts(withIdentifiers: [contact.id]), in: store).first,
                  let card = existing.mutableCopy() as? CNMutableContact
            else { throw ToolError.stale("The contact") }
            ContactMapping.apply(contact, to: card)
            let request = CNSaveRequest()
            request.update(card)
            try ContactMapping.execute(request, in: store)
            guard let saved = try ContactMapping.contact(id: contact.id, in: store) else { throw ToolError.stale("The contact") }
            return saved
        }
    }

    public func delete(id: String) async throws {
        try await box.perform { store in
            guard let existing = try ContactMapping.fetch(CNContact.predicateForContacts(withIdentifiers: [id]), in: store).first,
                  let card = existing.mutableCopy() as? CNMutableContact
            else { throw ToolError.stale("The contact") }
            let request = CNSaveRequest()
            request.delete(card)
            try ContactMapping.execute(request, in: store)
        }
    }
}

/// Conversions between the Contacts framework and the integration model. Internal for tests.
enum ContactMapping {
    static let keyNames = [
        CNContactIdentifierKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey,
        CNContactNameSuffixKey, CNContactNicknameKey, CNContactOrganizationNameKey, CNContactDepartmentNameKey, CNContactJobTitleKey,
        CNContactBirthdayKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactUrlAddressesKey, CNContactPostalAddressesKey,
    ]

    static var keys: [any CNKeyDescriptor] { keyNames.map { $0 as NSString } }

    static func fetch(_ predicate: NSPredicate, in store: CNContactStore) throws -> [CNContact] {
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.predicate = predicate
        request.unifyResults = false
        var contacts: [CNContact] = []
        try store.enumerateContacts(with: request) { contact, _ in contacts.append(contact) }
        return contacts
    }

    static func contact(id: String, in store: CNContactStore) throws -> Contact? {
        guard let card = try fetch(CNContact.predicateForContacts(withIdentifiers: [id]), in: store).first,
              let accountID = try store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: id)).first?.identifier
        else { return nil }
        return contact(card, accountID: accountID)
    }

    static func execute(_ request: CNSaveRequest, in store: CNContactStore) throws {
        do {
            try store.execute(request)
        } catch let error as CNError where error.code == .policyViolation || error.code == .insertedRecordAlreadyExists {
            throw ToolError(.readOnly, "That contact account doesn't accept this change.", remedy: "Try another account.")
        } catch let error as CNError where error.code == .recordDoesNotExist {
            throw ToolError.stale("The contact")
        }
    }

    static func title(_ container: CNContainer) -> String {
        if !container.name.isEmpty { return container.name }
        return switch container.type {
        case .local: String(localized: "On My Mac")
        case .exchange: "Exchange"
        case .cardDAV: "CardDAV"
        default: String(localized: "Contacts")
        }
    }

    static func contact(_ card: CNContact, accountID: String) -> Contact {
        Contact(
            id: card.identifier,
            accountID: accountID,
            namePrefix: card.namePrefix.nonEmptyValue,
            givenName: card.givenName.nonEmptyValue,
            middleName: card.middleName.nonEmptyValue,
            familyName: card.familyName.nonEmptyValue,
            nameSuffix: card.nameSuffix.nonEmptyValue,
            nickname: card.nickname.nonEmptyValue,
            organization: card.organizationName.nonEmptyValue,
            department: card.departmentName.nonEmptyValue,
            jobTitle: card.jobTitle.nonEmptyValue,
            birthday: card.birthday.map { DateComponents(year: $0.year == NSDateComponentUndefined ? nil : $0.year, month: $0.month, day: $0.day) },
            phones: card.phoneNumbers.map { LabeledValue(id: $0.identifier, label: label(from: $0.label), value: $0.value.stringValue) },
            emails: card.emailAddresses.map { LabeledValue(id: $0.identifier, label: label(from: $0.label), value: $0.value as String) },
            urls: card.urlAddresses.map { LabeledValue(id: $0.identifier, label: label(from: $0.label), value: $0.value as String) },
            postalAddresses: card.postalAddresses.map { entry in
                let address = entry.value
                return PostalAddress(
                    id: entry.identifier, label: label(from: entry.label), street: address.street.nonEmptyValue, city: address.city.nonEmptyValue,
                    state: address.state.nonEmptyValue, postalCode: address.postalCode.nonEmptyValue, country: address.country.nonEmptyValue,
                    isoCountryCode: address.isoCountryCode.nonEmptyValue
                )
            }
        )
    }

    static func apply(_ contact: Contact, to card: CNMutableContact) {
        card.namePrefix = contact.namePrefix ?? ""
        card.givenName = contact.givenName ?? ""
        card.middleName = contact.middleName ?? ""
        card.familyName = contact.familyName ?? ""
        card.nameSuffix = contact.nameSuffix ?? ""
        card.nickname = contact.nickname ?? ""
        card.organizationName = contact.organization ?? ""
        card.departmentName = contact.department ?? ""
        card.jobTitle = contact.jobTitle ?? ""
        card.birthday = contact.birthday.map { DateComponents(calendar: Calendar(identifier: .gregorian), year: $0.year, month: $0.month, day: $0.day) }
        card.phoneNumbers = merge(contact.phones, into: card.phoneNumbers) { CNPhoneNumber(stringValue: $0) }
        card.emailAddresses = merge(contact.emails, into: card.emailAddresses) { $0 as NSString }
        card.urlAddresses = merge(contact.urls, into: card.urlAddresses) { $0 as NSString }
        card.postalAddresses = mergeAddresses(contact.postalAddresses, into: card.postalAddresses)
    }

    /// Keeps entry identifiers for existing entries, so other apps see edits rather than replacements.
    private static func merge<Value>(_ entries: [LabeledValue], into existing: [CNLabeledValue<Value>], make: (String) -> Value) -> [CNLabeledValue<Value>] {
        let byID = Dictionary(existing.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.map { entry in
            let value = make(entry.value)
            if let current = byID[entry.id] { return current.settingLabel(label(to: entry.label), value: value) }
            return CNLabeledValue(label: label(to: entry.label), value: value)
        }
    }

    private static func mergeAddresses(_ entries: [PostalAddress], into existing: [CNLabeledValue<CNPostalAddress>]) -> [CNLabeledValue<CNPostalAddress>] {
        let byID = Dictionary(existing.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.map { entry in
            let address = CNMutablePostalAddress()
            address.street = entry.street ?? ""
            address.city = entry.city ?? ""
            address.state = entry.state ?? ""
            address.postalCode = entry.postalCode ?? ""
            address.country = entry.country ?? ""
            address.isoCountryCode = entry.isoCountryCode ?? ""
            let value = address.copy() as! CNPostalAddress
            if let current = byID[entry.id] { return current.settingLabel(label(to: entry.label), value: value) }
            return CNLabeledValue(label: label(to: entry.label), value: value)
        }
    }

    private static let labels: [(String, String)] = [
        ("home", CNLabelHome), ("work", CNLabelWork), ("school", CNLabelSchool), ("other", CNLabelOther),
        ("mobile", CNLabelPhoneNumberMobile), ("iphone", CNLabelPhoneNumberiPhone), ("main", CNLabelPhoneNumberMain),
        ("home_fax", CNLabelPhoneNumberHomeFax), ("work_fax", CNLabelPhoneNumberWorkFax), ("pager", CNLabelPhoneNumberPager),
        ("homepage", CNLabelURLAddressHomePage),
    ]

    /// Tool vocabulary for a Contacts label; custom labels pass through, built-in unknown ones are localized.
    static func label(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let known = labels.first(where: { $0.1 == raw }) { return known.0 }
        return raw.hasPrefix("_$!<") ? CNLabeledValue<NSString>.localizedString(forLabel: raw) : raw
    }

    static func label(to value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return labels.first(where: { $0.0 == value.lowercased() })?.1 ?? value
    }
}
