public import Foundation
import Synchronization

/// What the user chose to share for one integration.
public struct IntegrationGrant: Codable, Equatable, Sendable {
    public var enabled = false
    /// Changes are off by default and allowed separately per integration.
    public var writesEnabled = false
    /// Destructive tools need their own switch, on top of `writesEnabled`.
    public var deletionsEnabled = false
    /// Identifiers of the resources the user shared. The format belongs to the
    /// integration (EventKit calendar IDs, `account:`/`folder:` keys, and so on).
    public var selected: Set<String> = []
    /// Integration-specific opt-ins, such as ``GrantOption/includeLocation`` for Photos.
    public var options: Set<GrantOption> = []

    public init(
        enabled: Bool = false,
        writesEnabled: Bool = false,
        deletionsEnabled: Bool = false,
        selected: Set<String> = [],
        options: Set<GrantOption> = []
    ) {
        self.enabled = enabled
        self.writesEnabled = writesEnabled
        self.deletionsEnabled = deletionsEnabled
        self.selected = selected
        self.options = options
    }

    /// Photos: whether results include where photos were taken.
    public var includesLocation: Bool {
        get { options.contains(.includeLocation) }
        set { if newValue { options.insert(.includeLocation) } else { options.remove(.includeLocation) } }
    }

    public var canRead: Bool { enabled }
    public var canWrite: Bool { enabled && writesEnabled }
    public var canDelete: Bool { canWrite && deletionsEnabled }

    public func allows(_ access: Access) -> Bool {
        switch access {
        case .read: canRead
        case .write: canWrite
        case .delete: canDelete
        }
    }

    // Older settings may lack newer keys; decode leniently so an upgrade never resets sharing.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        writesEnabled = try container.decodeIfPresent(Bool.self, forKey: .writesEnabled) ?? false
        deletionsEnabled = try container.decodeIfPresent(Bool.self, forKey: .deletionsEnabled) ?? false
        selected = try container.decodeIfPresent(Set<String>.self, forKey: .selected) ?? []
        let rawOptions = try container.decodeIfPresent([String].self, forKey: .options) ?? []
        options = Set(rawOptions.compactMap(GrantOption.init(rawValue:)))
    }
}

/// Opt-ins beyond read/write/delete.
public enum GrantOption: String, Codable, Sendable, CaseIterable {
    /// Photos: include GPS coordinates in results.
    case includeLocation = "include_location"
}

/// The grants for every integration. Invariants (such as Mail never being writable)
/// are enforced on every write, so no code path can produce an invalid combination.
public struct Grants: Codable, Equatable, Sendable {
    private var storage: [Integration: IntegrationGrant] = [:]

    public init() {}

    public subscript(_ integration: Integration) -> IntegrationGrant {
        get { storage[integration] ?? IntegrationGrant() }
        set {
            var grant = newValue
            if !integration.supportsWrites { grant.writesEnabled = false }
            if !integration.supportsDeletions || !grant.writesEnabled { grant.deletionsEnabled = false }
            // Store defaults as absent so equality (and change detection) ignores no-op writes.
            storage[integration] = grant == IntegrationGrant() ? nil : grant
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode([String: IntegrationGrant].self)
        for (key, grant) in raw {
            if let integration = Integration(rawValue: key) {
                self[integration] = grant
            }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        let raw = Dictionary(uniqueKeysWithValues: storage.map { ($0.key.rawValue, $0.value) })
        try container.encode(raw)
    }
}

/// Where grants are saved between launches.
public protocol GrantPersistence: Sendable {
    func load() -> Grants?
    func save(_ grants: Grants)
}

/// Keeps grants in memory only. Used by tests and previews.
public final class InMemoryGrantPersistence: GrantPersistence {
    private let stored: Mutex<Grants?>

    public init(_ grants: Grants? = nil) {
        stored = Mutex(grants)
    }

    public func load() -> Grants? { stored.withLock { $0 } }
    public func save(_ grants: Grants) { stored.withLock { $0 = grants } }
}

/// Saves grants as JSON in a `UserDefaults` suite.
public final class UserDefaultsGrantPersistence: GrantPersistence {
    // UserDefaults is documented as thread-safe but is not annotated Sendable.
    private nonisolated(unsafe) let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults, key: String = "grants.v2") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> Grants? {
        if let data = defaults.data(forKey: key) {
            return try? JSONDecoder().decode(Grants.self, from: data)
        }
        // Keep version 1 in place so an older build still finds its settings.
        guard let migrated = Self.migrateLegacy(defaults.data(forKey: "grants.v1")) else { return nil }
        save(migrated)
        return migrated
    }

    /// Version 1 (the previous implementation) wrapped the map in `storage` and
    /// stored the deletion switch as option strings. Selection keys are unchanged.
    static func migrateLegacy(_ data: Data?) -> Grants? {
        struct LegacyGrant: Decodable {
            var enabled: Bool?
            var writesEnabled: Bool?
            var selected: Set<String>?
            var options: Set<String>?
        }
        struct Wrapped: Decodable { var storage: [String: LegacyGrant] }
        guard let data else { return nil }
        let decoder = JSONDecoder()
        guard let legacy = (try? decoder.decode(Wrapped.self, from: data).storage)
            ?? (try? decoder.decode([String: LegacyGrant].self, from: data)) else {
            return nil
        }
        var grants = Grants()
        for (key, old) in legacy {
            guard let integration = Integration(rawValue: key) else { continue }
            let options = old.options ?? []
            grants[integration] = IntegrationGrant(
                enabled: old.enabled ?? false,
                writesEnabled: old.writesEnabled ?? false,
                // "delete_created_only" limited deleting to items MacBridge made. That
                // limit no longer exists, so don't widen it to deleting anything.
                deletionsEnabled: options.contains("deletions") && !options.contains("delete_created_only"),
                selected: old.selected ?? [],
                options: Set(options.compactMap(GrantOption.init(rawValue:)))
            )
        }
        return grants
    }

    public func save(_ grants: Grants) {
        guard let data = try? JSONEncoder().encode(grants) else { return }
        defaults.set(data, forKey: key)
    }
}

/// The single source of truth for what the user has shared.
///
/// Every tool call reads the current value, so a change in Settings applies to
/// sessions that are already connected. Observers receive each new value in order.
public final class GrantStore: Sendable {
    private struct State {
        var grants: Grants
        var continuations: [UUID: AsyncStream<Grants>.Continuation] = [:]
    }

    private let state: Mutex<State>
    private let persistence: any GrantPersistence

    public init(persistence: any GrantPersistence) {
        self.persistence = persistence
        state = Mutex(State(grants: persistence.load() ?? Grants()))
    }

    /// A store that starts from `grants` and keeps changes in memory.
    public convenience init(grants: Grants = Grants()) {
        self.init(persistence: InMemoryGrantPersistence(grants))
    }

    public var grants: Grants {
        state.withLock(\.grants)
    }

    public func grant(for integration: Integration) -> IntegrationGrant {
        grants[integration]
    }

    /// Applies `body` atomically, persists the result, and notifies observers if anything changed.
    public func update(_ body: (inout Grants) -> Void) {
        state.withLock { state in
            let before = state.grants
            body(&state.grants)
            guard state.grants != before else { return }
            // Persist and yield under the lock so observers and storage see changes in order.
            persistence.save(state.grants)
            for continuation in state.continuations.values {
                continuation.yield(state.grants)
            }
        }
    }

    public func update(_ integration: Integration, _ body: (inout IntegrationGrant) -> Void) {
        update { grants in
            var grant = grants[integration]
            body(&grant)
            grants[integration] = grant
        }
    }

    /// Emits the current grants immediately, then every change.
    public func changes() -> AsyncStream<Grants> {
        let (stream, continuation) = AsyncStream.makeStream(of: Grants.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        state.withLock { state in
            state.continuations[id] = continuation
            continuation.yield(state.grants)
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) }
        }
        return stream
    }
}
