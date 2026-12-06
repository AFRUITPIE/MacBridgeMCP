import EventKit
import Foundation

/// One EKEventStore shared by Calendar and Reminders. The two use separate macOS
/// authorizations (events vs. reminders), requested independently.
///
/// Blocking EventKit fetches run on a dedicated queue so they never stall Swift's
/// cooperative thread pool.
final class SharedEventStore: @unchecked Sendable {
    static let shared = SharedEventStore()
    let store = EKEventStore()
    private let queue = DispatchQueue(
        label: "\(MacBridgeIPC.appBundleIdentifier).eventkit",
        qos: .userInitiated,
        attributes: .concurrent
    )

    func perform<T: Sendable>(_ body: @escaping @Sendable (EKEventStore) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try body(self.store))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func state(_ type: EKEntityType) -> PermissionState {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return .authorized
        case .writeOnly: return .writeOnly
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    func request(_ type: EKEntityType) async -> PermissionState {
        do {
            if type == .event {
                _ = try await store.requestFullAccessToEvents()
            } else {
                _ = try await store.requestFullAccessToReminders()
            }
        } catch {
            Log.error("EventKit access request failed")
        }
        store.refreshSourcesIfNecessary()
        return Self.state(type)
    }

    static func sourceName(_ calendar: EKCalendar) -> String {
        guard let source = calendar.source else { return "Other" }
        switch source.sourceType {
        case .local: return source.title.isEmpty ? "On My Mac" : source.title
        default: return source.title
        }
    }

    static func error(_ error: Error, action: String) -> ToolError {
        if let toolError = error as? ToolError { return toolError }
        let nsError = error as NSError
        if nsError.domain == EKErrorDomain {
            switch EKError.Code(rawValue: nsError.code) {
            case .calendarReadOnly, .calendarDoesNotAllowEvents, .calendarDoesNotAllowReminders:
                return ToolError(
                    .readOnly,
                    "That calendar or list does not allow changes.",
                    remedy: "Choose a calendar or list whose account allows edits."
                )
            case .datesInverted, .noStartDate, .noEndDate, .durationGreaterThanRecurrence, .startDateTooFarInFuture:
                return ToolError(.invalidArgument, nsError.localizedDescription)
            case .objectBelongsToDifferentStore, .invalidSpan, .recurringReminderRequiresDueDate:
                return ToolError(.unsupported, nsError.localizedDescription)
            default:
                break
            }
        }
        return ToolError(.internal, "Could not \(action): \(nsError.localizedDescription)")
    }
}
