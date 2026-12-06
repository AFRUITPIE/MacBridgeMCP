import AppKit
import Carbon
import Foundation

/// Abstraction over AppleScript execution so Notes and Mail providers can be unit-tested
/// with mock descriptors without launching Mail.app or Notes.app.
protocol AppleScriptRunning: Sendable {
    func call(_ handler: String, _ args: [NSAppleEventDescriptor]) async throws -> NSAppleEventDescriptor
    func automationStatus(prompt: Bool) async -> AppleScriptHost.AutomationStatus
}

extension AppleScriptRunning {
    func call(_ handler: String) async throws -> NSAppleEventDescriptor {
        try await call(handler, [])
    }
}

/// Runs compiled AppleScript handlers inside the signed app.
///
/// User-provided values are passed as Apple Event parameters to a handler; they
/// are never interpolated into script source, so they cannot change the script.
final class AppleScriptHost: AppleScriptRunning, @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "\(MacBridgeIPC.appBundleIdentifier).applescript",
        qos: .userInitiated
    )
    private var compiled: NSAppleScript?
    let targetBundleID: String
    let appName: String
    private let source: String

    init(targetBundleID: String, appName: String, source: String) {
        self.targetBundleID = targetBundleID
        self.appName = appName
        self.source = source
    }

    /// Calls `handler` (lowercase name) with positional `args`.
    func call(_ handler: String, _ args: [NSAppleEventDescriptor] = []) async throws -> NSAppleEventDescriptor {
        try await ensureRunning()
        let argsBox = SendableBox(args)
        let resultBox: SendableBox<NSAppleEventDescriptor> = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: SendableBox(try self.callSync(handler, argsBox.value)))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return resultBox.value
    }

    private func script() throws -> NSAppleScript {
        if let compiled { return compiled }
        guard let script = NSAppleScript(source: source) else {
            throw ToolError(.internal, "Could not load the \(appName) script.")
        }
        var err: NSDictionary?
        guard script.compileAndReturnError(&err) else {
            Log.error("AppleScript compile failed for \(appName): \(err?[NSAppleScript.errorNumber] ?? "?")")
            throw ToolError(.internal, "The \(appName) scripting bridge failed to compile.")
        }
        compiled = script
        return script
    }

    private func callSync(_ handler: String, _ args: [NSAppleEventDescriptor]) throws -> NSAppleEventDescriptor {
        let script = try script()
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setDescriptor(
            NSAppleEventDescriptor(string: handler.lowercased()),
            forKeyword: AEKeyword(keyASSubroutineName)
        )
        let list = NSAppleEventDescriptor.list()
        for (index, arg) in args.enumerated() {
            list.insert(arg, at: index + 1)
        }
        event.setParam(list, forKeyword: keyDirectObject)
        var err: NSDictionary?
        let result = script.executeAppleEvent(event, error: &err)
        if let err {
            throw Self.mapError(err, appName: appName)
        }
        return result
    }

    static func mapError(_ err: NSDictionary, appName: String) -> ToolError {
        let num = (err[NSAppleScript.errorNumber] as? Int) ?? 0
        let msg = (err[NSAppleScript.errorMessage] as? String) ?? ""
        switch num {
        case -1743, -10004:
            return ToolError(
                .permissionDenied,
                "MacBridgeMCP is not allowed to control \(appName).",
                remedy: "Ask the user to allow it in System Settings › Privacy & Security › Automation › MacBridgeMCP › \(appName)."
            )
        case -1744:
            return ToolError(
                .permissionNotDetermined,
                "macOS has not yet asked whether MacBridgeMCP may control \(appName).",
                remedy: "Ask the user to turn \(appName) off and on again in MacBridgeMCP Settings to show the permission prompt."
            )
        case -600, -609:
            return ToolError(
                .appNotAvailable,
                "\(appName) is not running or quit during the request.",
                remedy: "Retry the request."
            )
        case -1712:
            return ToolError(
                .automationFailed,
                "\(appName) took too long to respond.",
                remedy: "Retry with a narrower search or smaller limit."
            )
        case -1728, -1719:
            return ToolError.stale("The requested \(appName) item")
        case 1001:
            return ToolError(.notFound, msg)
        case 1002:
            return ToolError(.locked, msg)
        case 1003:
            return ToolError(.conflict, msg, remedy: "Fetch the note again and retry.")
        case 1000...1999:
            return ToolError(.automationFailed, msg)
        default:
            Log.error("\(appName) Apple Event error \(num)")
            return ToolError(
                .automationFailed,
                "\(appName) reported error \(num).",
                remedy: "Retry; if it persists, open \(appName) and check it is responding."
            )
        }
    }

    private func ensureRunning() async throws {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).isEmpty {
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: targetBundleID) else {
            throw ToolError(.appNotAvailable, "\(appName) is not installed.")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
        // Give the target app a moment to start accepting Apple Events without blocking any OS thread.
        for _ in 0..<30 {
            try Task.checkCancellation()
            if !NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).isEmpty {
                try await Task.sleep(for: .milliseconds(500))
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw ToolError(.appNotAvailable, "\(appName) did not start.", remedy: "Open \(appName) manually and retry.")
    }

    // MARK: Permission

    enum AutomationStatus: String, Sendable {
        case authorized
        case denied
        case notDetermined = "not_determined"
        case appNotRunning = "unknown_app_not_running"
        case unavailable

        var permissionState: PermissionState {
            switch self {
            case .authorized: .authorized
            case .denied: .denied
            case .notDetermined: .notDetermined
            case .appNotRunning: .appNotRunning
            case .unavailable: .unavailable
            }
        }
    }

    /// Checks (and if `prompt`, requests) Automation permission. Launches the target when prompting.
    func automationStatus(prompt: Bool) async -> AutomationStatus {
        if prompt {
            try? await ensureRunning()
        }
        return await withCheckedContinuation { continuation in
            queue.async {
                guard !NSRunningApplication.runningApplications(withBundleIdentifier: self.targetBundleID).isEmpty else {
                    let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: self.targetBundleID) != nil
                    continuation.resume(returning: installed ? .appNotRunning : .unavailable)
                    return
                }
                let target = NSAppleEventDescriptor(bundleIdentifier: self.targetBundleID)
                let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, prompt)
                switch status {
                case noErr: continuation.resume(returning: .authorized)
                case OSStatus(errAEEventNotPermitted): continuation.resume(returning: .denied)
                case OSStatus(errAEEventWouldRequireUserConsent): continuation.resume(returning: .notDetermined)
                case OSStatus(procNotFound): continuation.resume(returning: .appNotRunning)
                default: continuation.resume(returning: .denied)
                }
            }
        }
    }
}

// MARK: - Descriptor helpers

extension NSAppleEventDescriptor {
    static func str(_ s: String) -> NSAppleEventDescriptor { NSAppleEventDescriptor(string: s) }
    static func int(_ i: Int) -> NSAppleEventDescriptor { NSAppleEventDescriptor(int32: Int32(clamping: i)) }
    static func bool(_ b: Bool) -> NSAppleEventDescriptor { NSAppleEventDescriptor(boolean: b) }
    static func date(_ d: Date) -> NSAppleEventDescriptor { NSAppleEventDescriptor(date: d) }

    static func strList(_ values: [String]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (index, value) in values.enumerated() {
            list.insert(.str(value), at: index + 1)
        }
        return list
    }

    static func intList(_ values: [Int]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (index, value) in values.enumerated() {
            list.insert(.int(value), at: index + 1)
        }
        return list
    }

    static func list(_ descriptors: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (index, descriptor) in descriptors.enumerated() {
            list.insert(descriptor, at: index + 1)
        }
        return list
    }

    var isMissingValue: Bool {
        (descriptorType == typeType && typeCodeValue == OSType(cMissingValue))
            || descriptorType == typeNull
    }

    var items: [NSAppleEventDescriptor] {
        guard descriptorType == typeAEList, numberOfItems > 0 else { return [] }
        return (1...numberOfItems).compactMap { atIndex($0) }
    }

    var text: String? { isMissingValue ? nil : stringValue }
    var flag: Bool { booleanValue }
    var number: Int? { isMissingValue ? nil : Int(int32Value) }
    var dateValueOrNil: Date? { isMissingValue ? nil : dateValue }
}
