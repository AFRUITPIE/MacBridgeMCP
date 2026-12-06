import Foundation

/// Sanitizes incoming MCP `initialize` payloads before swift-sdk decodes them.
///
/// swift-sdk (<= 0.12.1) decodes `params.capabilities.experimental` as `[String: String]`,
/// whereas the MCP spec allows arbitrary JSON objects there. Stripping `experimental`
/// prevents clients that send structured experimental capabilities from failing handshake.
enum InitializeSanitizer {
    static func sanitize(_ data: Data) -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return data }
        var changed = false

        func strip(_ value: Any) -> Any {
            guard var message = value as? [String: Any],
                  message["method"] as? String == "initialize",
                  var params = message["params"] as? [String: Any],
                  var capabilities = params["capabilities"] as? [String: Any],
                  capabilities["experimental"] != nil else {
                return value
            }
            capabilities.removeValue(forKey: "experimental")
            params["capabilities"] = capabilities
            message["params"] = params
            changed = true
            return message
        }

        let result: Any = (json as? [Any]).map { $0.map(strip) } ?? strip(json)
        guard changed, let encoded = try? JSONSerialization.data(withJSONObject: result) else {
            return data
        }
        return encoded
    }
}
