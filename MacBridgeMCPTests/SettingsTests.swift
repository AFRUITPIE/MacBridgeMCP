import AppKit
import SwiftUI
import XCTest
@testable import MacBridgeMCP

private final class FixtureLibrary: IntegrationProvider {
    let integration: Integration
    let privacySettingsURL = URL(fileURLWithPath: "/")
    let tools: [ToolSpec] = []
    let permissionState: PermissionState

    init(integration: Integration, permissionState: PermissionState = .authorized) {
        self.integration = integration
        self.permissionState = permissionState
    }

    func permission() async -> PermissionState { permissionState }
    func requestPermission() async -> PermissionState { permissionState }

    func resources() async throws -> [ResourceItem] {
        if integration == .photos {
            return [ResourceItem(id: "library", title: "Entire Photo Library", group: "Library")]
                + (0..<100).map { index in
                    ResourceItem(id: "album:\(index)", title: "Album \(index)",
                                 group: index < 50 ? "My Albums" : "Smart Albums")
                }
        }
        return (0..<100).map {
            ResourceItem(id: "iMessage;+;\($0)", title: "Conversation \($0)", group: "iMessage")
        }
    }
}

final class SettingsTests: XCTestCase {
    @MainActor
    func testDeniedIntegrationRendersWithoutBlockingOrCrashing() async throws {
        // Verifies IntegrationSettingsView loads a denied provider cleanly with an in-memory GrantStore
        // without touching real TCC permissions or UserDefaults.
        let provider = FixtureLibrary(integration: .calendar, permissionState: .denied)
        let store = GrantStore(initial: Grants())
        let view = IntegrationSettingsView(
            integration: .calendar,
            grantStore: store,
            providerFor: { $0 == .calendar ? provider : nil }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 520, height: 540),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: view.environment(AppModel()))
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(store.grant(.calendar).enabled)
        let state = await provider.permission()
        XCTAssertEqual(state, .denied)
    }
    @MainActor
    func testSwitchingFromMessagesToPhotosShowsScrollableAlbums() async throws {
        var grants = Grants()
        for integration in [Integration.messages, .photos] {
            grants[integration].enabled = true
        }
        let providers = Dictionary(uniqueKeysWithValues: [Integration.messages, .photos, .contacts].map {
            ($0, FixtureLibrary(integration: $0))
        })
        let settings = SettingsView(grantStore: GrantStore(initial: grants), providerFor: { providers[$0] })

        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 720, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: settings.environment(AppModel()))
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        let sidebar = try await waitForTable(in: host) { $0.numberOfRows == Integration.allCases.count + 2 }
        sidebar.selectRowIndexes(IndexSet(integer: sidebar.numberOfRows - 1), byExtendingSelection: false)
        let conversations = try await waitForTable(in: host) { $0.numberOfRows == 101 }
        try await assertScrollable(conversations, pane: "Messages")

        sidebar.selectRowIndexes(IndexSet(integer: sidebar.numberOfRows - 2), byExtendingSelection: false)
        let albums = try await waitForTable(in: host) { $0.numberOfRows == 103 }
        try await assertScrollable(albums, pane: "Photos")

        sidebar.selectRowIndexes(IndexSet(integer: sidebar.numberOfRows - 1), byExtendingSelection: false)
        _ = try await waitForTable(in: host) { $0.numberOfRows == 101 }
    }

    @MainActor
    private func waitForTable(in view: NSView, matching predicate: (NSTableView) -> Bool) async throws -> NSTableView {
        for _ in 0..<80 {
            if let table = tables(in: view).first(where: predicate) { return table }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(nil as NSTableView?, "Expected table did not appear. Visible row counts: \(tables(in: view).map(\.numberOfRows))")
    }

    @MainActor
    private func tables(in view: NSView) -> [NSTableView] {
        if let table = view as? NSTableView { return [table] }
        return view.subviews.flatMap { tables(in: $0) }
    }

    @MainActor
    private func assertScrollable(_ table: NSTableView, pane: String) async throws {
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        for _ in 0..<20 {
            if document.bounds.height > scroll.contentView.bounds.height { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(scroll.superview?.enclosingScrollView)
        XCTAssertGreaterThan(scroll.contentView.bounds.height, 100)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height,
                             "\(pane) window: \(String(describing: table.window?.frame)), scroll: \(scroll.frame)")
        table.scrollRowToVisible(table.numberOfRows - 1)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
    }
}
