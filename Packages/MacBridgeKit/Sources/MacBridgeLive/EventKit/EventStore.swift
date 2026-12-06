import EventKit
import Foundation
import MacBridgeCore
import MacBridgeIntegrations
import os

/// The one `EKEventStore` shared by Calendar and Reminders.
///
/// `EKEventStore` isn't `Sendable`, so every use goes through `perform`, which runs on
/// one serial queue. Blocking EventKit fetches therefore never stall Swift's cooperative pool.
final class EventStore: @unchecked Sendable {
    static let shared = EventStore()

    private let store = EKEventStore()
    private let queue = BlockingQueue(label: "com.haydenhong.MacBridgeMCP.eventkit")

    func perform<T: Sendable>(_ body: @escaping @Sendable (EKEventStore) throws -> T) async throws -> T {
        try await queue.run { try body(self.store) }
    }

    /// Fetches reminders, converting each on EventKit's callback queue before it escapes.
    func reminders<T: Sendable>(matching predicate: @escaping @Sendable (EKEventStore) -> NSPredicate, map: @escaping @Sendable (EKReminder) -> T) async throws -> [T] {
        await withCheckedContinuation { continuation in
            queue.submit {
                self.store.fetchReminders(matching: predicate(self.store)) { reminders in
                    continuation.resume(returning: (reminders ?? []).map(map))
                }
            }
        }
    }

    static func permission(_ type: EKEntityType) -> PermissionState {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: .authorized
        case .writeOnly: .writeOnly
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    func requestPermission(_ type: EKEntityType) async -> PermissionState {
        do {
            _ = try await type == .event ? store.requestFullAccessToEvents() : store.requestFullAccessToReminders()
        } catch {
            Logger(subsystem: "com.haydenhong.MacBridgeMCP", category: "eventkit").error("Access request failed: \(error.localizedDescription, privacy: .public)")
        }
        _ = try? await perform { $0.refreshSourcesIfNecessary() }
        return Self.permission(type)
    }

    static func account(_ calendar: EKCalendar) -> String {
        guard let source = calendar.source else { return String(localized: "Other") }
        if source.sourceType == .local, source.title.isEmpty { return String(localized: "On My Mac") }
        return source.title
    }

    static func color(_ calendar: EKCalendar) -> String? {
        guard let color = calendar.cgColor?.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let parts = color.components, parts.count >= 3
        else { return nil }
        let hex = parts.prefix(3).map { String(format: "%02X", Int(($0 * 255).rounded().clamped(to: 0...255))) }.joined()
        return "#" + hex
    }

    /// Maps EventKit errors to tool errors the assistant can act on.
    static func toolError(_ error: any Error) -> any Error {
        let error = error as NSError
        guard error.domain == EKErrorDomain, let code = EKError.Code(rawValue: error.code) else { return error }
        switch code {
        case .calendarReadOnly, .calendarDoesNotAllowEvents, .calendarDoesNotAllowReminders, .sourceDoesNotAllowCalendarAddDelete,
             .sourceDoesNotAllowReminders, .calendarIsImmutable:
            return ToolError(.readOnly, "That calendar or list doesn't accept changes.", remedy: "Choose one whose account allows edits.")
        case .datesInverted, .noStartDate, .noEndDate, .durationGreaterThanRecurrence, .startDateTooFarInFuture, .startDateCollidesWithOtherOccurrence:
            return ToolError.invalidArgument(error.localizedDescription)
        case .eventNotMutable, .invalidSpan, .recurringReminderRequiresDueDate, .structuredLocationsNotSupported:
            return ToolError(.unsupported, error.localizedDescription)
        case .eventStoreNotAuthorized, .reminderLocationsNotSupported:
            return ToolError(.permissionDenied, error.localizedDescription, remedy: "Ask the user to check Privacy & Security in System Settings.")
        default:
            return error
        }
    }

    /// Runs a write, translating EventKit errors.
    func write<T: Sendable>(_ body: @escaping @Sendable (EKEventStore) throws -> T) async throws -> T {
        do {
            return try await perform(body)
        } catch {
            throw Self.toolError(error)
        }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
