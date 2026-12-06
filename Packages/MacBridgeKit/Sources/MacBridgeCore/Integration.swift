/// An Apple data source MacBridgeMCP can share.
public enum Integration: String, CaseIterable, Codable, Sendable, Identifiable {
    case calendar, reminders, contacts, music, notes, mail, photos, messages

    public var id: String { rawValue }

    public var displayName: String {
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

    /// SF Symbol shown in Settings.
    public var symbolName: String {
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

    /// Mail and Messages are always read-only.
    public var supportsWrites: Bool {
        self != .mail && self != .messages
    }

    /// Integrations whose destructive tools sit behind a separate deletion switch.
    /// (Calendar events and reminders are ordinary edits under "Allow changes".)
    public var supportsDeletions: Bool {
        [.reminders, .contacts, .notes, .photos].contains(self)
    }

    /// Music shares the whole library; every other integration shares chosen resources.
    public var usesResourceSelection: Bool {
        self != .music
    }

    /// Plural noun for the resources the user picks, used in messages.
    public var resourceNoun: String {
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

/// The level of access a tool needs.
public enum Access: String, Sendable, Codable, Comparable {
    case read, write, delete

    private var rank: Int {
        switch self {
        case .read: 0
        case .write: 1
        case .delete: 2
        }
    }

    public static func < (lhs: Access, rhs: Access) -> Bool {
        lhs.rank < rhs.rank
    }
}
