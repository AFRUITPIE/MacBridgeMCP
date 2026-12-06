public import Foundation

/// Access to the user's contacts. The live implementation wraps the Contacts framework.
public protocol ContactsBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    /// Contact accounts (containers): iCloud, Exchange, On My Mac, …
    func accounts() async throws -> [ContactAccount]
    /// Every contact in the given accounts.
    func contacts(in accountIDs: Set<String>) async throws -> [Contact]
    func contact(id: String) async throws -> Contact?
    func groups(in accountIDs: Set<String>) async throws -> [ContactGroup]
    func members(ofGroup groupID: String) async throws -> [Contact]
    func create(_ contact: Contact, in accountID: String) async throws -> Contact
    /// Saves every supported field of `contact`. Entries with an empty `id` are new;
    /// existing entries missing from `contact` are removed.
    func update(_ contact: Contact) async throws -> Contact
    func delete(id: String) async throws
}

public struct ContactAccount: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var isWritable: Bool

    public init(id: String, title: String, isWritable: Bool = true) {
        self.id = id
        self.title = title
        self.isWritable = isWritable
    }
}

public struct ContactGroup: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var accountID: String

    public init(id: String, name: String, accountID: String) {
        self.id = id
        self.name = name
        self.accountID = accountID
    }
}

/// A phone, email or URL with its label. Labels use the tool vocabulary
/// (`home`, `work`, `mobile`, …) or custom text.
public struct LabeledValue: Sendable, Equatable, Codable {
    /// Stable entry ID; empty for entries that haven't been saved.
    public var id: String
    public var label: String?
    public var value: String

    public init(id: String = "", label: String? = nil, value: String) {
        self.id = id
        self.label = label
        self.value = value
    }
}

public struct PostalAddress: Sendable, Equatable, Codable {
    public var id: String
    public var label: String?
    public var street: String?
    public var city: String?
    public var state: String?
    public var postalCode: String?
    public var country: String?
    public var isoCountryCode: String?

    public init(id: String = "", label: String? = nil, street: String? = nil, city: String? = nil, state: String? = nil,
                postalCode: String? = nil, country: String? = nil, isoCountryCode: String? = nil) {
        self.id = id
        self.label = label
        self.street = street
        self.city = city
        self.state = state
        self.postalCode = postalCode
        self.country = country
        self.isoCountryCode = isoCountryCode
    }

    var isEmpty: Bool {
        [street, city, state, postalCode, country, isoCountryCode].allSatisfy { $0?.nonEmpty == nil }
    }
}

public struct Contact: Sendable, Equatable {
    public var id: String
    public var accountID: String
    public var namePrefix: String?
    public var givenName: String?
    public var middleName: String?
    public var familyName: String?
    public var nameSuffix: String?
    public var nickname: String?
    public var organization: String?
    public var department: String?
    public var jobTitle: String?
    /// Year is optional (`nil` when unknown).
    public var birthday: DateComponents?
    public var phones: [LabeledValue]
    public var emails: [LabeledValue]
    public var urls: [LabeledValue]
    public var postalAddresses: [PostalAddress]

    public init(
        id: String = "", accountID: String = "", namePrefix: String? = nil, givenName: String? = nil, middleName: String? = nil,
        familyName: String? = nil, nameSuffix: String? = nil, nickname: String? = nil, organization: String? = nil,
        department: String? = nil, jobTitle: String? = nil, birthday: DateComponents? = nil, phones: [LabeledValue] = [],
        emails: [LabeledValue] = [], urls: [LabeledValue] = [], postalAddresses: [PostalAddress] = []
    ) {
        self.id = id
        self.accountID = accountID
        self.namePrefix = namePrefix
        self.givenName = givenName
        self.middleName = middleName
        self.familyName = familyName
        self.nameSuffix = nameSuffix
        self.nickname = nickname
        self.organization = organization
        self.department = department
        self.jobTitle = jobTitle
        self.birthday = birthday
        self.phones = phones
        self.emails = emails
        self.urls = urls
        self.postalAddresses = postalAddresses
    }

    /// The name people would recognize: the person's name, else the organization, else an email or phone.
    public var displayName: String {
        let parts: [String?] = [namePrefix, givenName, middleName, familyName, nameSuffix]
        let name = parts.compactMap { $0?.nonEmpty }.joined(separator: " ")
        if let name = name.nonEmpty { return name }
        if let nickname = nickname?.nonEmpty { return nickname }
        if let organization = organization?.nonEmpty { return organization }
        return emails.first?.value ?? phones.first?.value ?? String(localized: "No Name")
    }

    var hasIdentity: Bool {
        let names: [String?] = [givenName, familyName, middleName, nickname, organization]
        return names.contains { $0?.nonEmpty != nil } || !emails.isEmpty || !phones.isEmpty
    }
}
