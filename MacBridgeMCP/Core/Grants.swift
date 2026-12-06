import Foundation
import os

enum Integration: String, CaseIterable, Codable, Sendable, Identifiable {
    case calendar, reminders, contacts, music, notes, mail, photos, messages

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .contacts: "Contacts"
        case .music: "Apple Music"
        case .notes: "Notes"
        case .mail: "Mail"
        case .photos: "Photos"
        case .messages: "Messages"
        }
    }

    var symbolName: String {
        switch self {
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .contacts: "person.crop.circle"
        case .music: "music.note"
        case .notes: "note.text"
        case .mail: "envelope"
        case .photos: "photo.on.rectangle"
        case .messages: "message"
        }
    }

    var supportsWrites: Bool { self != .mail && self != .messages }

    /// Integrations with delete tools gated behind a separate deletion switch.
    /// (Calendar and Reminders item deletes are ordinary edits under "Allow changes".)
    var supportsDeletions: Bool { [.reminders, .contacts, .notes, .photos].contains(self) }

    /// Music shares the whole library; the others share individually chosen resources.
    var usesResourceSelection: Bool { self != .music }

    var resourceNoun: String {
        switch self {
        case .calendar: "calendars"
        case .reminders: "lists"
        case .contacts: "accounts"
        case .music: "library"
        case .notes: "accounts and folders"
        case .mail: "accounts and mailboxes"
        case .photos: "albums"
        case .messages: "conversations"
        }
    }
}

enum Access: String, Sendable {
    case read, write, delete
}

struct IntegrationGrant: Codable, Equatable, Sendable {
    var enabled = false
    /// Writes are off by default and enabled separately per integration.
    var writesEnabled = false
    /// Resource identifiers the user chose to share. Format depends on the integration:
    /// EventKit calendar IDs, CNContainer IDs, or `account:` / `folder:` / `mailbox:` keys.
    var selected: Set<String> = []
    /// Integration-specific opt-ins (for example `include_location` for Photos).
    /// Optional so settings saved by earlier versions still decode.
    var options: Set<String>? = nil

    func has(_ option: String) -> Bool {
        options?.contains(option) ?? false
    }

    var canRead: Bool { enabled }
    var canWrite: Bool { enabled && writesEnabled }
    var canDelete: Bool { canWrite && has(GrantOption.deletions) }
}

struct Grants: Codable, Equatable, Sendable {
    private var storage: [String: IntegrationGrant] = [:]

    subscript(_ integration: Integration) -> IntegrationGrant {
        get { storage[integration.rawValue] ?? IntegrationGrant() }
        set {
            var updated = newValue
            if !integration.supportsWrites {
                updated.writesEnabled = false
                updated.options?.remove(GrantOption.deletions)
            }
            storage[integration.rawValue] = updated
        }
    }
}

/// Thread-safe, persisted source of truth for what the user has shared.
/// Every tool call reads the current snapshot, so edits in Settings apply to
/// existing sessions immediately.
final class GrantStore: Sendable {
    static let shared = GrantStore(defaults: .standard)

    private struct State {
        var grants: Grants
        var observers: [UUID: @Sendable (Grants) -> Void] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>
    private nonisolated(unsafe) let defaults: UserDefaults?
    private let defaultsKey = "grants.v1"
    private let notifyQueue = DispatchQueue(label: "\(MacBridgeIPC.appBundleIdentifier).grants.notify")

    init(initial: Grants = Grants(), defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let loaded: Grants
        if let data = defaults?.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(Grants.self, from: data) {
            loaded = decoded
        } else {
            loaded = initial
        }
        self.state = OSAllocatedUnfairLock(initialState: State(grants: loaded))
    }

    func snapshot() -> Grants {
        state.withLock(\.grants)
    }

    func grant(_ integration: Integration) -> IntegrationGrant {
        snapshot()[integration]
    }

    func update(_ body: (inout Grants) -> Void) {
        let change: (after: Grants, observers: [@Sendable (Grants) -> Void])? = state.withLockUnchecked { state in
            let before = state.grants
            body(&state.grants)
            guard state.grants != before else { return nil }
            let after = state.grants
            // Persist while serialized under the lock so UserDefaults never receives out-of-order writes.
            if let defaults, let data = try? JSONEncoder().encode(after) {
                defaults.set(data, forKey: defaultsKey)
            }
            return (after, Array(state.observers.values))
        }
        guard let change else { return }
        notifyQueue.async {
            for observer in change.observers {
                observer(change.after)
            }
        }
    }

    func update(_ integration: Integration, _ body: (inout IntegrationGrant) -> Void) {
        update { grants in
            var grant = grants[integration]
            body(&grant)
            grants[integration] = grant
        }
    }

    @discardableResult
    func observe(_ handler: @escaping @Sendable (Grants) -> Void) -> UUID {
        state.withLock { state in
            let id = UUID()
            state.observers[id] = handler
            return id
        }
    }

    func removeObserver(_ id: UUID) {
        _ = state.withLock { state in
            state.observers.removeValue(forKey: id)
        }
    }
}

enum GrantOption {
    static let deletions = "deletions"
}
