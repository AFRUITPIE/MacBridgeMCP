import CryptoKit
public import Foundation
import os

/// Where idempotency records are kept between launches.
public protocol IdempotencyPersistence: Sendable {
    func load() -> [String: IdempotencyStore.Record]
    func save(_ records: [String: IdempotencyStore.Record])
}

/// Saves records as a JSON file readable only by the user (mode 0600).
public struct FileIdempotencyPersistence: IdempotencyPersistence {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> [String: IdempotencyStore.Record] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONDecoder().decode([String: IdempotencyStore.Record].self, from: data)) ?? [:]
    }

    public func save(_ records: [String: IdempotencyStore.Record]) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(records)
            try data.write(to: fileURL, options: [.atomic])
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.core.error("Could not save idempotency records: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Makes retried creates safe.
///
/// Outcomes are keyed by `(tool, idempotency_key)`:
/// - A finished call replays its original result.
/// - A batch records each item as it succeeds, so a retry after a partial failure
///   skips what already worked.
/// - Reusing a key with different arguments is rejected.
/// - A failed call that recorded nothing is forgotten, so the caller can fix the
///   arguments and retry with the same key.
public actor IdempotencyStore {
    public struct Record: Codable, Sendable, Equatable {
        public var argumentsHash: String
        public var createdAt: Date
        public var result: JSONValue?
        public var items: [String: JSONValue] = [:]
    }

    private var records: [String: Record]
    private var inFlight: Set<String> = []
    private let persistence: (any IdempotencyPersistence)?
    private let lifetime: TimeInterval
    private let capacity: Int
    private let now: @Sendable () -> Date

    /// Pass `persistence: nil` for an in-memory store.
    public init(
        persistence: (any IdempotencyPersistence)? = nil,
        lifetime: TimeInterval = 24 * 3600,
        capacity: Int = 1000,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.persistence = persistence
        self.lifetime = lifetime
        self.capacity = capacity
        self.now = now
        self.records = persistence?.load() ?? [:]
    }

    /// Runs `body` under `key`. Without a key, runs it once with an empty journal.
    public func run(
        tool: String,
        key: String?,
        arguments: [String: JSONValue],
        _ body: @Sendable (IdempotencyJournal) async throws -> ToolResult
    ) async throws -> ToolResult {
        guard let key else {
            return try await body(IdempotencyJournal(store: nil, id: "", completed: [:]))
        }
        let id = "\(tool)\u{1F}\(key)"
        let record = try begin(id: id, hash: Self.hash(arguments))
        if let result = record.result {
            var replay = result.objectValue ?? ["result": result]
            replay["replayed"] = true
            return ToolResult(structured: .object(replay), summary: "Replayed the result of an earlier request with this idempotency key.")
        }
        do {
            let output = try await body(IdempotencyJournal(store: self, id: id, completed: record.items))
            // Batches that report failures stay resumable; everything else is final.
            let complete = (output.structured["failed_count"]?.intValue ?? 0) == 0
            finish(id: id, result: complete ? output.structured : nil)
            return output
        } catch {
            finish(id: id, result: nil)
            throw error
        }
    }

    func recordItem(id: String, item: String, outcome: JSONValue) {
        records[id]?.items[item] = outcome
        save()
    }

    private func begin(id: String, hash: String) throws(ToolError) -> Record {
        guard !inFlight.contains(id) else {
            throw ToolError(.conflict, "A request with this idempotency key is still running.", remedy: "Wait for it to finish, then retry.")
        }
        if let existing = records[id], existing.createdAt > now().addingTimeInterval(-lifetime) {
            guard existing.argumentsHash == hash else {
                throw ToolError(
                    .conflict,
                    "This idempotency key was already used with different arguments.",
                    remedy: "Use a new idempotency key for a different request."
                )
            }
            if existing.result == nil { inFlight.insert(id) }
            return existing
        }
        let fresh = Record(argumentsHash: hash, createdAt: now())
        records[id] = fresh
        inFlight.insert(id)
        return fresh
    }

    private func finish(id: String, result: JSONValue?) {
        inFlight.remove(id)
        if let result {
            records[id]?.result = result
        } else if records[id]?.items.isEmpty == true {
            records.removeValue(forKey: id)
        }
        save()
    }

    private func save() {
        let cutoff = now().addingTimeInterval(-lifetime)
        records = records.filter { $0.value.createdAt > cutoff }
        if records.count > capacity {
            let newest = records.sorted { $0.value.createdAt > $1.value.createdAt }.prefix(capacity)
            records = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        persistence?.save(records)
    }

    /// Forgets everything (Settings › Reset).
    public func removeAll() {
        records.removeAll()
        save()
    }

    static func hash(_ arguments: [String: JSONValue]) -> String {
        let relevant = arguments.filter { $0.key != "idempotency_key" }
        return SHA256.hash(data: JSONValue.object(relevant).data()).map { String(format: "%02x", $0) }.joined()
    }
}

/// Lets a batch handler skip items that succeeded on an earlier attempt.
public struct IdempotencyJournal: Sendable {
    let store: IdempotencyStore?
    let id: String
    let completed: [String: JSONValue]

    /// The recorded outcome if `item` already succeeded.
    public func outcome(of item: String) -> JSONValue? {
        completed[item]
    }

    /// Records a successful item so a retry skips it.
    public func record(_ item: String, _ outcome: JSONValue) async {
        await store?.recordItem(id: id, item: item, outcome: outcome)
    }
}

extension ToolContext {
    /// Runs `body` under the call's `idempotency_key`, if it passed one.
    public func idempotent(
        key: String?,
        _ body: @Sendable (IdempotencyJournal) async throws -> ToolResult
    ) async throws -> ToolResult {
        try await idempotency.run(tool: toolName, key: key, arguments: arguments, body)
    }
}
