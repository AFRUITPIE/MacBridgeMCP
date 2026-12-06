public import Foundation
public import MacBridgeCore

/// Contacts tools over a ``ContactsBackend``. Users share whole accounts.
public struct ContactsService: IntegrationService {
    public let backend: any ContactsBackend
    public var integration: Integration { .contacts }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Contacts") }

    static let maxEntries = 20

    public init(backend: any ContactsBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }

    public func resources() async throws -> [ShareableResource] {
        try await backend.accounts().map {
            ShareableResource(id: $0.id, title: $0.title, group: String(localized: "Accounts"), isReadOnly: !$0.isWritable)
        }
    }

    public var tools: [ToolDefinition] {
        [search, get, listGroups, listGroupMembers, create, update, delete]
    }

    // MARK: Shared steps

    func ready(_ context: ToolContext, _ access: Access) async throws -> IntegrationGrant {
        let grant = try context.require(.contacts, access)
        try await backend.permission().require(for: .contacts)
        return grant
    }

    func sharedAccounts(_ grant: IntegrationGrant) async throws -> [String: ContactAccount] {
        let all = try await backendCall("Reading contact accounts") { try await backend.accounts() }
        return Dictionary(all.filter { grant.selected.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func sharedContact(_ id: String, grant: IntegrationGrant) async throws -> Contact {
        let contact = try await backendCall("Reading the contact") { try await backend.contact(id: id) }
        guard let contact, grant.selected.contains(contact.accountID) else { throw ToolError.notFound("The contact") }
        return contact
    }

    func writableAccount(_ id: String, in accounts: [String: ContactAccount]) throws(ToolError) -> ContactAccount {
        guard let account = accounts[id] else { throw .notShared("The account “\(id)”", in: .contacts) }
        guard account.isWritable else {
            throw ToolError(.readOnly, "The account “\(account.title)” doesn't accept changes (such as a company directory).")
        }
        return account
    }

    /// Name, organization, email or phone match. Every word of a name query must match some name field.
    static func matches(_ contact: Contact, query: String) -> Bool {
        let fields = [contact.givenName, contact.middleName, contact.familyName, contact.nickname, contact.organization,
                      contact.namePrefix, contact.nameSuffix, contact.department]
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if !words.isEmpty, words.allSatisfy({ word in fields.contains { $0.matches(word) } }) { return true }
        if contact.emails.contains(where: { $0.value.matches(query) }) { return true }
        let digits = query.filter(\.isASCIIDigit)
        if digits.count >= 3, digits.count * 2 >= query.filter({ !$0.isWhitespace }).count {
            return contact.phones.contains { $0.value.filter(\.isASCIIDigit).contains(digits) }
        }
        return false
    }

    static func sorted(_ contacts: [Contact]) -> [Contact] {
        contacts.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

// MARK: - Output

struct ContactSummaryJSON: Encodable {
    var id: String
    var name: String
    var organization: String?
    var email: String?
    var phone: String?
    var city: String?
    var account: String?

    init(_ contact: Contact, accounts: [String: ContactAccount]) {
        id = contact.id
        name = contact.displayName
        organization = contact.organization?.nonEmpty
        email = contact.emails.first?.value
        phone = contact.phones.first?.value
        city = contact.postalAddresses.lazy.compactMap { $0.city?.nonEmpty }.first
        account = accounts[contact.accountID]?.title
    }
}

struct ContactJSON: Encodable {
    var id: String
    var name: String
    var account: String?
    var accountId: String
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
    var phones: [LabeledValue]
    var emails: [LabeledValue]
    var urls: [LabeledValue]
    var postalAddresses: [PostalAddress]

    init(_ contact: Contact, accounts: [String: ContactAccount]) {
        id = contact.id
        name = contact.displayName
        account = accounts[contact.accountID]?.title
        accountId = contact.accountID
        namePrefix = contact.namePrefix?.nonEmpty
        givenName = contact.givenName?.nonEmpty
        middleName = contact.middleName?.nonEmpty
        familyName = contact.familyName?.nonEmpty
        nameSuffix = contact.nameSuffix?.nonEmpty
        nickname = contact.nickname?.nonEmpty
        organization = contact.organization?.nonEmpty
        department = contact.department?.nonEmpty
        jobTitle = contact.jobTitle?.nonEmpty
        birthday = contact.birthday.flatMap(Birthday.format)
        phones = contact.phones
        emails = contact.emails
        urls = contact.urls
        postalAddresses = contact.postalAddresses
    }
}

/// Birthdays with or without a year: `1990-04-12` or `--04-12`.
enum Birthday {
    static func parse(_ raw: String) throws(ToolError) -> DateComponents {
        let invalid = ToolError.invalidArgument("“birthday” must be YYYY-MM-DD, or --MM-DD when the year is unknown.")
        let yearless = raw.hasPrefix("--")
        let parts = (yearless ? String(raw.dropFirst(2)) : raw).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == (yearless ? 2 : 3), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else { throw invalid }
        let numbers = parts.compactMap { Int($0) }
        var components = DateComponents()
        if !yearless { components.year = numbers[0] }
        components.month = numbers[yearless ? 0 : 1]
        components.day = numbers[yearless ? 1 : 2]
        // Validate against a leap year when the year is unknown, so --02-29 is allowed.
        var check = components
        check.year = check.year ?? 2000
        let calendar = Calendar(identifier: .gregorian)
        guard (1...12).contains(components.month ?? 0), check.isValidDate(in: calendar), (check.year ?? 0) >= 1 else { throw invalid }
        return components
    }

    static func format(_ components: DateComponents) -> String? {
        guard let month = components.month, let day = components.day else { return nil }
        if let year = components.year { return String(format: "%04d-%02d-%02d", year, month, day) }
        return String(format: "--%02d-%02d", month, day)
    }
}

// MARK: - Input pieces

enum ContactFields {
    static let labelDescription = "Label: home, work, mobile, iphone, main, other, school, home_fax, work_fax, pager, or custom text."

    struct Entry: Decodable, Sendable {
        var label: String?
        var value: String

        static let schema = Schema.object(nil, [
            "label": .string(labelDescription, maxLength: 100),
            "value": .string("The phone number, email address or URL.", minLength: 1, maxLength: 500),
        ], required: ["value"])
    }

    struct Address: Decodable, Sendable {
        var label: String?
        var street: String?
        var city: String?
        var state: String?
        var postalCode: String?
        var country: String?
        var isoCountryCode: String?

        enum CodingKeys: String, CodingKey {
            case label, street, city, state
            case postalCode = "postal_code"
            case country
            case isoCountryCode = "iso_country_code"
        }

        static var properties: KeyValuePairs<String, Schema> {
            [
                "label": .string(labelDescription, maxLength: 100),
                "street": .string("Street, with line breaks between lines.", maxLength: 500),
                "city": .string("City.", maxLength: 200),
                "state": .string("State or region.", maxLength: 200),
                "postal_code": .string("Postal code.", maxLength: 50),
                "country": .string("Country.", maxLength: 200),
                "iso_country_code": .string("Two-letter ISO country code, such as us.", maxLength: 2),
            ]
        }

        static let schema = Schema.object(nil, properties)

        var address: PostalAddress {
            PostalAddress(label: label?.nonEmpty, street: street?.nonEmpty, city: city?.nonEmpty, state: state?.nonEmpty,
                          postalCode: postalCode?.nonEmpty, country: country?.nonEmpty, isoCountryCode: isoCountryCode?.nonEmpty?.lowercased())
        }
    }

    struct EntryUpdate: Decodable, Sendable {
        var id: String
        var label: Patch<String>
        var value: String?

        static let schema = Schema.object(nil, [
            "id": .string("Entry id from contacts_get."),
            "label": .string(labelDescription + " null removes the label.", maxLength: 100),
            "value": .string("New value.", minLength: 1, maxLength: 500),
        ], required: ["id"])
    }

    struct AddressUpdate: Decodable, Sendable {
        var id: String
        var label: Patch<String>
        var street: Patch<String>
        var city: Patch<String>
        var state: Patch<String>
        var postalCode: Patch<String>
        var country: Patch<String>
        var isoCountryCode: Patch<String>

        enum CodingKeys: String, CodingKey {
            case id, label, street, city, state
            case postalCode = "postal_code"
            case country
            case isoCountryCode = "iso_country_code"
        }

        static let schema: Schema = {
            var properties: [(String, Schema)] = [("id", .string("Entry id from contacts_get."))]
            properties += Address.properties.map { ($0.key, $0.value) }
            return .object(properties: properties, required: ["id"], description: "Fields to change; null clears a field.")
        }()

        func apply(to address: inout PostalAddress) {
            address.label = label.resolved(address.label)?.nonEmpty
            address.street = street.resolved(address.street)?.nonEmpty
            address.city = city.resolved(address.city)?.nonEmpty
            address.state = state.resolved(address.state)?.nonEmpty
            address.postalCode = postalCode.resolved(address.postalCode)?.nonEmpty
            address.country = country.resolved(address.country)?.nonEmpty
            address.isoCountryCode = isoCountryCode.resolved(address.isoCountryCode)?.nonEmpty?.lowercased()
        }
    }

    static func entries(_ description: String) -> Schema {
        .array(of: Entry.schema, description, maxItems: ContactsService.maxEntries)
    }

    static func addresses(_ description: String) -> Schema {
        .array(of: Address.schema, description, maxItems: ContactsService.maxEntries)
    }

    /// Validates new phone, email and URL entries.
    static func validated(_ entries: [Entry], kind: EntryKind) throws(ToolError) -> [LabeledValue] {
        var values: [LabeledValue] = []
        for entry in entries {
            values.append(LabeledValue(label: entry.label?.nonEmpty, value: try kind.validate(entry.value)))
        }
        return values
    }

    enum EntryKind: String {
        case phones, emails, urls

        func validate(_ raw: String) throws(ToolError) -> String {
            guard let value = raw.nonEmpty else { throw .invalidArgument("\(rawValue) entries need a value.") }
            switch self {
            case .phones:
                guard value.contains(where: \.isASCIIDigit) else { throw .invalidArgument("“\(value)” isn't a phone number.") }
            case .emails:
                let parts = value.split(separator: "@")
                guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !value.contains(where: \.isWhitespace) else {
                    throw .invalidArgument("“\(value)” isn't an email address.")
                }
            case .urls:
                _ = try parseURL(value, argument: "urls")
            }
            return value
        }
    }
}
