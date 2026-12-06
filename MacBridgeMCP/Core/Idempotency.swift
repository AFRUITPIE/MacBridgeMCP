import CryptoKit
import Foundation

/// Persists outcomes of duplicating operations keyed by `(tool, idempotency_key)`.
///
/// - A completed call replays its original result.
/// - A batch records each successful item as it finishes, so a retry after a
///   partial failure skips items that already succeeded.
/// - Reusing a key with different arguments is rejected.
/// - Failed calls that recorded zero progress are evicted so the caller can fix
///   arguments and retry with the same key.
actor IdempotencyStore {
    static let shared = IdempotencyStore(fileURL: defaultFileURL())

    struct Record: Codable, Sendable {
        var argsHash: String
        var createdAt: Date
        var result: JSONValue?
        var items: [String: JSONValue] = [:]
    }

    private var records: [String: Record] = [:]
    private var inFlight: Set<String> = []
    private let ttl: TimeInterval
    private let maxRecords: Int
    private let fileURL: URL?
    private let now: @Sendable () -> Date

    static func defaultFileURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("MacBridgeMCP", isDirectory: true)
            .appendingPathComponent("idempotency.json")
    }

    /// Pass `fileURL: nil` for a purely in-memory store (used in unit tests).
    init(
        fileURL: URL? = nil,
        ttl: TimeInterval = 24 * 3600,
        maxRecords: Int = 1000,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.ttl = ttl
        self.maxRecords = maxRecords
        self.now = now

        if let fileURL {
            let directory = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
                self.records = decoded
            }
        }
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-ttl)
        records = records.filter { $0.value.createdAt > cutoff }
        if records.count > maxRecords {
            let keep = records.sorted { $0.value.createdAt > $1.value.createdAt }.prefix(maxRecords)
            records = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    private func persist() {
        prune()
        guard let fileURL, let data = try? JSONEncoder().encode(records) else { return }
        do {
            try data.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.error("Failed to persist idempotency store: \(error.localizedDescription)")
        }
    }

    static func hash(_ args: Args) -> String {
        let filtered = args.raw.filter { $0.key != "idempotency_key" }
        return SHA256.hash(data: JSONValue.object(filtered).encoded())
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func begin(tool: String, key: String, argsHash: String) throws -> Record {
        let id = "\(tool)\u{1F}\(key)"
        if inFlight.contains(id) {
            throw ToolError(
                .conflict,
                "A request with this idempotency key is still running.",
                remedy: "Wait for it to finish, then retry."
            )
        }
        let cutoff = now().addingTimeInterval(-ttl)
        if let existing = records[id], existing.createdAt > cutoff {
            guard existing.argsHash == argsHash else {
                throw ToolError(
                    .conflict,
                    "This idempotency key was already used with different arguments.",
                    remedy: "Use a new idempotency key for a different request."
                )
            }
            if existing.result == nil || existing.result?.isNull == true {
                inFlight.insert(id)
            }
            return existing
        }
        let fresh = Record(argsHash: argsHash, createdAt: now())
        records[id] = fresh
        inFlight.insert(id)
        return fresh
    }

    func recordItem(tool: String, key: String, item: String, outcome: JSONValue) {
        let id = "\(tool)\u{1F}\(key)"
        records[id]?.items[item] = outcome
        persist()
    }

    func finish(tool: String, key: String, result: JSONValue?) {
        let id = "\(tool)\u{1F}\(key)"
        inFlight.remove(id)
        if let result {
            records[id]?.result = result
        } else if records[id]?.items.isEmpty == true {
            // Nothing succeeded; drop the empty record so the caller can fix args and retry.
            records.removeValue(forKey: id)
        }
        persist()
    }

    func clearAll() {
        records.removeAll()
        inFlight.removeAll()
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

/// Handle given to a handler running under an idempotency key.
struct IdempotencyJournal: Sendable {
    let tool: String
    let key: String?
    let previousItems: [String: JSONValue]
    let store: IdempotencyStore

    /// Returns the stored outcome if this item already succeeded on an earlier attempt.
    func completed(_ item: String) -> JSONValue? {
        previousItems[item]
    }

    func record(_ item: String, _ outcome: JSONValue) async {
        guard let key else { return }
        await store.recordItem(tool: tool, key: key, item: item, outcome: outcome)
    }
}

enum Idempotent {
    /// Runs `body` under the request's idempotency key (if any). Completed results
    /// replay with `"replayed": true`.
    static func run(
        tool: String,
        args: Args,
        context: ToolContext,
        _ body: (IdempotencyJournal) async throws -> ToolOutput
    ) async throws -> ToolOutput {
        let store = context.idempotencyStore
        guard let key = try args.idempotencyKey else {
            return try await body(IdempotencyJournal(tool: tool, key: nil, previousItems: [:], store: store))
        }
        let record = try await store.begin(tool: tool, key: key, argsHash: IdempotencyStore.hash(args))
        if let result = record.result, !result.isNull {
            var replay = result.objectValue ?? ["result": result]
            replay["replayed"] = true
            return ToolOutput(
                .object(replay),
                summary: "Replayed the result of an earlier request with this idempotency key."
            )
        }
        do {
            let output = try await body(
                IdempotencyJournal(tool: tool, key: key, previousItems: record.items, store: store)
            )
            // Only fully successful outcomes are final; batches with failures stay resumable.
            // Use explicit Optional<JSONValue>.none so JSONValue: ExpressibleByNilLiteral does not produce .some(.null).
            let complete = (output.structured["failed_count"]?.intValue ?? 0) == 0
            let finalResult: JSONValue? = complete ? output.structured : .none
            await store.finish(tool: tool, key: key, result: finalResult)
            return output
        } catch {
            await store.finish(tool: tool, key: key, result: .none)
            throw error
        }
    }
}
