import Foundation
import MacBridgeCore
import os

extension IntegrationGrant {
    /// The resources a call may touch: the requested IDs if every one is shared,
    /// otherwise every shared resource. Throws if a requested ID isn't shared.
    func scope(_ requested: [String]?, noun: String, in integration: Integration) throws(ToolError) -> Set<String> {
        guard let requested, !requested.isEmpty else { return selected }
        for id in requested where !selected.contains(id) {
            throw .notShared("The \(noun) “\(id)”", in: integration)
        }
        return Set(requested)
    }
}

/// Text longer than `limit` characters is cut, so a huge note can't flood the assistant's context.
struct TruncatedText: Encodable, Equatable {
    var text: String
    var truncated: Bool

    init?(_ text: String?, limit: Int) {
        guard let text, !text.isEmpty else { return nil }
        if text.count > limit {
            self.text = String(text.prefix(limit))
            truncated = true
        } else {
            self.text = text
            truncated = false
        }
    }
}

extension String {
    /// Whitespace-trimmed, or `nil` when empty.
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Case- and diacritic-insensitive containment, as search fields expect.
    func matches(_ query: String) -> Bool {
        range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}

extension Optional<String> {
    func matches(_ query: String) -> Bool { self?.matches(query) ?? false }
}

/// `s` when `count` isn't 1, for summaries.
func plural(_ count: Int, _ noun: String, _ plural: String? = nil) -> String {
    "\(count) \(count == 1 ? noun : plural ?? noun + "s")"
}

extension ToolResult {
    /// Encodes `output` with snake_case keys and nil fields omitted.
    static func encoding(_ output: some Encodable, summary: String? = nil, images: [ToolImage] = []) throws -> ToolResult {
        ToolResult(structured: try JSONValue(encodingSnakeCase: output), summary: summary, images: images)
    }
}

extension JSONValue {
    /// Encodes with snake_case keys, like ``ToolResult/encoding(_:summary:images:)``.
    init(encodingSnakeCase value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        self = try JSONValue(data: encoder.encode(value))
    }
}


/// Validates an absolute URL string an assistant passed.
func parseURL(_ raw: String, argument: String) throws(ToolError) -> URL {
    guard let url = URL(string: raw), let scheme = url.scheme, !scheme.isEmpty else {
        throw .invalidArgument("“\(argument)” must be an absolute URL, such as https://example.com.")
    }
    return url
}

/// Converts errors from a backend into tool errors. Backends throw `ToolError`
/// for problems they understand; anything else is reported without details.
func backendCall<T>(_ what: String, _ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch let error as ToolError {
        throw error
    } catch is CancellationError {
        throw ToolError.cancelled
    } catch {
        Log.integrations.error("\(what, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        throw ToolError(.internalError, "\(what) failed: \(error.localizedDescription)")
    }
}

/// Runs a batch item by item. Each item's outcome is recorded in the journal, so a
/// retry with the same idempotency key skips items that already succeeded.
/// Failed items don't stop the batch; cancellation does.
struct Batch {
    var outcomes: [JSONValue] = []
    var failedCount = 0
    var succeededCount: Int { outcomes.count - failedCount }

    static func run<Item: Sendable>(
        _ items: [Item],
        journal: IdempotencyJournal,
        context: ToolContext,
        _ body: (Int, Item) async throws -> JSONValue
    ) async throws -> Batch {
        var batch = Batch()
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let key = String(index)
            if let earlier = journal.outcome(of: key) {
                batch.outcomes.append(earlier)
            } else {
                do {
                    var outcome = try await body(index, item).objectValue ?? [:]
                    outcome["index"] = .int(index)
                    outcome["ok"] = true
                    await journal.record(key, .object(outcome))
                    batch.outcomes.append(.object(outcome))
                } catch let error as ToolError {
                    batch.failedCount += 1
                    batch.outcomes.append(["index": .int(index), "ok": false, "error": error.json])
                } catch is CancellationError {
                    throw ToolError.cancelled
                } catch {
                    batch.failedCount += 1
                    batch.outcomes.append(["index": .int(index), "ok": false, "error": ToolError(.internalError, error.localizedDescription).json])
                }
            }
            context.progress(index + 1, items.count, nil)
        }
        return batch
    }

    /// `results`, `succeeded_count` and `failed_count`. A non-zero `failed_count`
    /// keeps the idempotency record open so the batch can be retried.
    func structured(extra: [String: JSONValue] = [:]) -> JSONValue {
        var object = extra
        object["results"] = .array(outcomes)
        object["succeeded_count"] = .int(succeededCount)
        object["failed_count"] = .int(failedCount)
        return .object(object)
    }
}
