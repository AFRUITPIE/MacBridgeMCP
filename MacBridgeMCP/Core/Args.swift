import Foundation

/// Typed access to tool arguments with actionable validation errors.
struct Args: Sendable {
    let raw: [String: JSONValue]

    init(_ value: JSONValue) {
        self.raw = value.objectValue ?? [:]
    }

    init(_ dict: [String: JSONValue]) {
        self.raw = dict
    }

    func has(_ key: String) -> Bool {
        guard let value = raw[key] else { return false }
        return !value.isNull
    }

    /// True when the key is present, including an explicit `null` (used to clear fields).
    func isPresent(_ key: String) -> Bool {
        raw[key] != nil
    }

    func string(_ key: String) throws -> String? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let string = value.stringValue else {
            throw ToolError.invalid("“\(key)” must be a string.")
        }
        return string
    }

    func requiredString(_ key: String) throws -> String {
        guard let string = try string(key),
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError.invalid("“\(key)” is required.")
        }
        return string
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let bool = value.boolValue else {
            throw ToolError.invalid("“\(key)” must be true or false.")
        }
        return bool
    }

    func requiredBool(_ key: String) throws -> Bool {
        guard let bool = try bool(key) else {
            throw ToolError.invalid("“\(key)” is required and must be true or false.")
        }
        return bool
    }

    func int(_ key: String, min: Int? = nil, max: Int? = nil) throws -> Int? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let number = value.intValue else {
            throw ToolError.invalid("“\(key)” must be an integer.")
        }
        if let min, number < min {
            throw ToolError.invalid("“\(key)” must be at least \(min).")
        }
        if let max, number > max {
            throw ToolError.invalid("“\(key)” must be at most \(max).")
        }
        return number
    }

    func requiredInt(_ key: String, min: Int? = nil, max: Int? = nil) throws -> Int {
        guard let number = try int(key, min: min, max: max) else {
            throw ToolError.invalid("“\(key)” is required.")
        }
        return number
    }

    func double(_ key: String, min: Double? = nil, max: Double? = nil) throws -> Double? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let number = value.doubleValue, number.isFinite else {
            throw ToolError.invalid("“\(key)” must be a finite number.")
        }
        if let min, number < min {
            throw ToolError.invalid("“\(key)” must be at least \(min).")
        }
        if let max, number > max {
            throw ToolError.invalid("“\(key)” must be at most \(max).")
        }
        return number
    }

    func requiredDouble(_ key: String, min: Double? = nil, max: Double? = nil) throws -> Double {
        guard let number = try double(key, min: min, max: max) else {
            throw ToolError.invalid("“\(key)” is required.")
        }
        return number
    }

    func stringArray(_ key: String) throws -> [String]? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let array = value.arrayValue else {
            throw ToolError.invalid("“\(key)” must be an array of strings.")
        }
        return try array.map { element in
            guard let string = element.stringValue else {
                throw ToolError.invalid("“\(key)” must contain only strings.")
            }
            return string
        }
    }

    func intArray(_ key: String, min: Int? = nil, max: Int? = nil) throws -> [Int]? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let array = value.arrayValue else {
            throw ToolError.invalid("“\(key)” must be an array of integers.")
        }
        return try array.map { element in
            guard let number = element.intValue else {
                throw ToolError.invalid("“\(key)” must contain only integers.")
            }
            if let min, number < min {
                throw ToolError.invalid("Values in “\(key)” must be at least \(min).")
            }
            if let max, number > max {
                throw ToolError.invalid("Values in “\(key)” must be at most \(max).")
            }
            return number
        }
    }

    func objectArray(_ key: String) throws -> [Args]? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let array = value.arrayValue else {
            throw ToolError.invalid("“\(key)” must be an array of objects.")
        }
        return try array.map { element in
            guard let object = element.objectValue else {
                throw ToolError.invalid("“\(key)” must contain only objects.")
            }
            return Args(object)
        }
    }

    func object(_ key: String) throws -> Args? {
        guard let value = raw[key], !value.isNull else { return nil }
        guard let object = value.objectValue else {
            throw ToolError.invalid("“\(key)” must be an object.")
        }
        return Args(object)
    }

    func oneOf(_ key: String, _ allowed: [String]) throws -> String? {
        guard let string = try string(key) else { return nil }
        guard allowed.contains(string) else {
            throw ToolError.invalid("“\(key)” must be one of: \(allowed.joined(separator: ", ")).")
        }
        return string
    }

    var idempotencyKey: String? {
        get throws {
            guard let key = try string("idempotency_key") else { return nil }
            guard (1...200).contains(key.count) else {
                throw ToolError.invalid("“idempotency_key” must be 1–200 characters.")
            }
            return key
        }
    }

    /// Standard page size handling: default 20, max 100 unless overridden.
    func limit(default defaultValue: Int = 20, max: Int = 100) throws -> Int {
        try int("limit", min: 1, max: max) ?? defaultValue
    }
}
