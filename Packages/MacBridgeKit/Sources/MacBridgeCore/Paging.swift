import CryptoKit
public import Foundation

/// A page of results with an opaque cursor for the next one.
public struct Page<Element> {
    public var items: [Element]
    public var nextCursor: String?
    public var total: Int
}

extension Page: Sendable where Element: Sendable {}

/// Offset pagination with cursors bound to the query that produced them, so a
/// cursor can't silently be reused with different filters.
public enum Paging {
    public static let defaultLimit = 20

    public static func page<Element>(_ items: [Element], cursor: String?, limit: Int?, context: ToolContext) throws(ToolError) -> Page<Element> {
        let fingerprint = fingerprint(context.arguments)
        let offset = try offset(from: cursor, fingerprint: fingerprint)
        let size = limit ?? defaultLimit
        guard offset < items.count else { return Page(items: [], nextCursor: nil, total: items.count) }
        let end = min(items.count, offset + size)
        let next = end < items.count ? encode(offset: end, fingerprint: fingerprint) : nil
        return Page(items: Array(items[offset..<end]), nextCursor: next, total: items.count)
    }

    static func fingerprint(_ arguments: [String: JSONValue]) -> String {
        let relevant = arguments.filter { $0.key != "cursor" && $0.key != "limit" && $0.value != .null }
        return SHA256.hash(data: JSONValue.object(relevant).data()).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func encode(offset: Int, fingerprint: String) -> String {
        Data("v2:\(offset):\(fingerprint)".utf8).base64URLEncodedString()
    }

    static func offset(from cursor: String?, fingerprint: String) throws(ToolError) -> Int {
        guard let cursor else { return 0 }
        let invalid = ToolError.invalidArgument("The cursor is invalid or expired.", remedy: "Omit “cursor” to start from the first page.")
        guard let data = Data(base64URLEncoded: cursor), let text = String(data: data, encoding: .utf8) else { throw invalid }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v2", let offset = Int(parts[1]), offset >= 0 else { throw invalid }
        guard parts[2] == fingerprint else {
            throw .invalidArgument(
                "This cursor belongs to a different query.",
                remedy: "Repeat the original request with the same filters, or omit “cursor” to start over."
            )
        }
        return offset
    }
}

/// Opaque references that pack several fields (Mail messages, calendar occurrences).
/// They aren't secrets: grants are re-checked whenever one is used.
public enum OpaqueReference {
    public static func encode(_ prefix: String, _ fields: [String: JSONValue]) -> String {
        prefix + "_" + JSONValue.object(fields).data().base64URLEncodedString()
    }

    public static func decode(_ prefix: String, _ reference: String, argument: String) throws(ToolError) -> [String: JSONValue] {
        guard reference.hasPrefix(prefix + "_"),
            let data = Data(base64URLEncoded: String(reference.dropFirst(prefix.count + 1))),
            let fields = (try? JSONValue(data: data))?.objectValue
        else {
            throw .invalidArgument("“\(argument)” is not a valid reference.", remedy: "Pass a reference exactly as a search or list tool returned it.")
        }
        return fields
    }
}

extension Data {
    public init?(base64URLEncoded string: String) {
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64.append(String(repeating: "=", count: (4 - base64.count % 4) % 4))
        self.init(base64Encoded: base64)
    }

    public func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
