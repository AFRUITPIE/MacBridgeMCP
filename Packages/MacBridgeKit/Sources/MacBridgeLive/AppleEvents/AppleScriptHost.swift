import AppKit
import Carbon
import Foundation
import MacBridgeCore
import MacBridgeIntegrations
import os

/// Runs handlers of a compiled AppleScript inside the signed app.
///
/// User values arrive as Apple Event parameters to a handler and are never placed in
/// script source, so they can't change what the script does. Calls run one at a time
/// on a serial queue (`NSAppleScript` isn't thread-safe).
final class AppleScriptHost: @unchecked Sendable {
    let bundleID: String
    let appName: String
    private let source: String
    private let queue: DispatchQueue
    /// Only touched on `queue`.
    private var compiled: NSAppleScript?

    init(bundleID: String, appName: String, source: String) {
        self.bundleID = bundleID
        self.appName = appName
        self.source = source
        queue = DispatchQueue(label: "com.haydenhong.MacBridgeMCP.applescript.\(appName)", qos: .userInitiated)
    }

    /// Calls `handler` with positional arguments, launching the app (hidden) if needed.
    func call(_ handler: String, _ arguments: [NSAppleEventDescriptor] = []) async throws -> NSAppleEventDescriptor {
        try await launchIfNeeded()
        let request = UncheckedBox((handler, arguments))
        let result: UncheckedBox<NSAppleEventDescriptor> = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { UncheckedBox(try self.execute(request.value.0, request.value.1)) })
            }
        }
        return result.value
    }

    private func execute(_ handler: String, _ arguments: [NSAppleEventDescriptor]) throws -> NSAppleEventDescriptor {
        let script = try compiledScript()
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setDescriptor(NSAppleEventDescriptor(string: handler.lowercased()), forKeyword: AEKeyword(keyASSubroutineName))
        event.setParam(.list(arguments), forKeyword: keyDirectObject)
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if let error {
            throw Self.error(number: error[NSAppleScript.errorNumber] as? Int ?? 0, message: error[NSAppleScript.errorMessage] as? String ?? "", appName: appName)
        }
        return result
    }

    private func compiledScript() throws -> NSAppleScript {
        if let compiled { return compiled }
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source), script.compileAndReturnError(&error) else {
            Logger(subsystem: "com.haydenhong.MacBridgeMCP", category: "applescript")
                .fault("\(self.appName, privacy: .public) script failed to compile: \(String(describing: error), privacy: .public)")
            throw ToolError(.internalError, "The \(appName) script failed to compile.")
        }
        compiled = script
        return script
    }

    /// Maps AppleScript and Apple Event errors to tool errors. Scripts raise 1001–1003 themselves.
    static func error(number: Int, message: String, appName: String) -> ToolError {
        switch number {
        case -1743, -10004:
            ToolError(.permissionDenied, "MacBridgeMCP isn't allowed to control \(appName).",
                      remedy: "Ask the user to allow it in System Settings › Privacy & Security › Automation › MacBridgeMCP › \(appName).")
        case -1744:
            ToolError(.permissionNotDetermined, "macOS hasn't asked yet whether MacBridgeMCP may control \(appName).",
                      remedy: "Ask the user to turn \(appName) off and on in MacBridgeMCP Settings to show the prompt.")
        case -600, -609:
            ToolError(.appNotAvailable, "\(appName) isn't running or quit during the request.", remedy: "Retry.")
        case -1712:
            ToolError(.automationFailed, "\(appName) took too long to respond.", remedy: "Retry with a narrower request.")
        case -1728, -1719:
            ToolError.stale("That \(appName) item")
        case 1001:
            ToolError(.notFound, message)
        case 1002:
            ToolError(.locked, message, remedy: "The user can unlock it in \(appName).")
        case 1003:
            ToolError(.conflict, message, remedy: "Fetch it again and retry.")
        default:
            ToolError(.automationFailed, "\(appName) reported error \(number)\(message.isEmpty ? "" : ": \(message)").",
                      remedy: "Retry; if it keeps failing, open \(appName) and check that it responds.")
        }
    }

    private var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

    private func launchIfNeeded() async throws {
        if isRunning { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw ToolError(.appNotAvailable, "\(appName) isn't installed.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        for _ in 0..<30 {
            try Task.checkCancellation()
            if isRunning {
                // Give it a moment to start accepting Apple Events.
                try await Task.sleep(for: .milliseconds(500))
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw ToolError(.appNotAvailable, "\(appName) didn't start.", remedy: "Open \(appName) and retry.")
    }

    /// Automation permission. Can only be checked while the app runs; `prompt` launches it and asks.
    func permission(prompt: Bool) async -> PermissionState {
        if prompt { try? await launchIfNeeded() }
        let bundleID = bundleID
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
        guard isRunning else { return installed ? .appNotRunning : .unavailable }
        return await withCheckedContinuation { continuation in
            // AEDeterminePermissionToAutomateTarget blocks while the prompt is up.
            DispatchQueue.global(qos: .userInitiated).async {
                let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
                let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, prompt)
                let state: PermissionState = switch status {
                case noErr: .authorized
                case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
                case OSStatus(procNotFound): .appNotRunning
                default: .denied
                }
                continuation.resume(returning: state)
            }
        }
    }
}

/// Moves a non-`Sendable` value across an isolation boundary when the code guarantees
/// only one side uses it at a time.
struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

extension NSAppleEventDescriptor {
    static func list(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (index, item) in items.enumerated() { list.insert(item, at: index + 1) }
        return list
    }

    static func text(_ value: String) -> NSAppleEventDescriptor { NSAppleEventDescriptor(string: value) }
    static func texts(_ values: [String]) -> NSAppleEventDescriptor { .list(values.map(text)) }
    static func integer(_ value: Int) -> NSAppleEventDescriptor { NSAppleEventDescriptor(int32: Int32(clamping: value)) }
    static func integers(_ values: [Int]) -> NSAppleEventDescriptor { .list(values.map(integer)) }
    static func flag(_ value: Bool) -> NSAppleEventDescriptor { NSAppleEventDescriptor(boolean: value) }
    static func date(_ value: Date) -> NSAppleEventDescriptor { NSAppleEventDescriptor(date: value) }

    var isMissing: Bool {
        descriptorType == typeNull || (descriptorType == typeType && typeCodeValue == OSType(cMissingValue))
    }

    var elements: [NSAppleEventDescriptor] {
        guard descriptorType == typeAEList, numberOfItems > 0 else { return [] }
        return (1...numberOfItems).compactMap(atIndex)
    }

    subscript(_ index: Int) -> NSAppleEventDescriptor? {
        index < numberOfItems ? atIndex(index + 1) : nil
    }

    var string: String? { isMissing ? nil : stringValue }
    var integer: Int? { isMissing ? nil : Int(int32Value) }
    var bool: Bool { !isMissing && booleanValue }
    var date: Date? { isMissing ? nil : dateValue }
    var strings: [String] { elements.compactMap(\.string) }
}
