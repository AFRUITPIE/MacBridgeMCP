/// Matches Messages handles (phone numbers and email addresses) to contact names.
///
/// Phone numbers match on their last 10 digits, so formatting and a leading country
/// code don't matter: "+1 (650) 555-0100", "650-555-0100" and "+16505550100" are one
/// number. Emails match without regard to case. The first contact to claim a handle wins.
struct HandleIndex {
    private var phones: [String: String] = [:]
    private var emails: [String: String] = [:]

    mutating func add(name: String, phones: [String], emails: [String]) {
        for phone in phones {
            if let key = Self.phoneKey(phone), self.phones[key] == nil { self.phones[key] = name }
        }
        for email in emails {
            let key = email.lowercased()
            if self.emails[key] == nil { self.emails[key] = name }
        }
    }

    func names(for handles: Set<String>) -> [String: String] {
        var names: [String: String] = [:]
        for handle in handles {
            let name = handle.contains("@") ? emails[handle.lowercased()] : Self.phoneKey(handle).flatMap { phones[$0] }
            if let name { names[handle] = name }
        }
        return names
    }

    /// The number's last 10 digits, or nil for short codes and text without enough digits.
    static func phoneKey(_ phone: String) -> String? {
        let digits = phone.filter { $0.isASCII && $0.isNumber }
        return digits.count >= 7 ? String(digits.suffix(10)) : nil
    }
}
