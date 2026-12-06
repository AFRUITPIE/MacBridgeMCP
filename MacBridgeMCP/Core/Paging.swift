import CryptoKit
import Foundation

/// Offset-based pagination with opaque cursors bound to the query that produced them.
enum Paging {
    static func fingerprint(_ args: Args, excluding: Set<String> = ["cursor", "limit"]) -> String {
        let filtered = args.raw.filter { !excluding.contains($0.key) }
        let digest = SHA256.hash(data: JSONValue.object(filtered).encoded())
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func offset(_ args: Args) throws -> Int {
        guard let cursor = try args.string("cursor") else { return 0 }
        guard let data = Data(base64URL: cursor),
              let text = String(data: data, encoding: .utf8) else { throw invalidCursor }
        let parts = text.split(separator: ":")
        guard parts.count == 3, parts[0] == "v1", let off = Int(parts[1]), off >= 0 else { throw invalidCursor }
        guard String(parts[2]) == fingerprint(args) else {
            throw ToolError(.invalidArgument, "This cursor belongs to a different query.",
                            remedy: "Repeat the original request with the same filters, or omit “cursor” to start over.")
        }
        return off
    }

    static func cursor(offset: Int, args: Args) -> String {
        Data("v1:\(offset):\(fingerprint(args))".utf8).base64URLEncodedString()
    }

    static func page<T>(_ items: [T], args: Args, limit: Int) throws -> (items: ArraySlice<T>, next: String?) {
        let off = try offset(args)
        guard off < items.count else { return ([], nil) }
        let end = min(items.count, off + limit)
        return (items[off..<end], end < items.count ? cursor(offset: end, args: args) : nil)
    }

    private static var invalidCursor: ToolError {
        ToolError(.invalidArgument, "The cursor is invalid or expired.", remedy: "Omit “cursor” to start from the first page.")
    }
}

extension Data {
    init?(base64URL s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b.append("=") }
        self.init(base64Encoded: b)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Opaque references that encode several fields (used for Mail messages and
/// calendar occurrences). They are not secrets; grants are always re-checked.
enum OpaqueRef {
    static func encode(_ prefix: String, _ fields: [String: JSONValue]) -> String {
        prefix + "_" + JSONValue.object(fields).encoded().base64URLEncodedString()
    }

    static func decode(_ prefix: String, _ ref: String, field: String) throws -> [String: JSONValue] {
        guard ref.hasPrefix(prefix + "_"),
              let data = Data(base64URL: String(ref.dropFirst(prefix.count + 1))),
              let obj = try? JSONValue.decode(data).objectValue else {
            throw ToolError(.invalidArgument, "“\(field)” is not a valid reference.",
                            remedy: "Use a reference exactly as returned by a search or list tool.")
        }
        return obj
    }
}
