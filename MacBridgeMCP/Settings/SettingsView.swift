import ServiceManagement
import SwiftUI

// The fixed sidebar and grouped controls follow System Settings. Resource tables
// own their scroll area so their permission and filter controls stay in place.

struct SettingsView: View {
    enum Pane: Hashable {
        case general
        case integration(Integration)
    }

    var grantStore = GrantStore.shared
    var providerFor: (Integration) -> (any IntegrationProvider)? = { Providers.provider(for: $0) }
    @State private var selection: Pane? = .general

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label {
                    Text("General")
                } icon: {
                    IconTile(symbol: "gearshape.fill", tint: .gray)
                }
                .tag(Pane.general)

                Section("Integrations") {
                    ForEach(Integration.allCases) { integration in
                        Label {
                            Text(integration.displayName)
                        } icon: {
                            IconTile(symbol: integration.symbolName, tint: integration.tint)
                        }
                        .tag(Pane.integration(integration))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 215, max: 250)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            switch selection ?? .general {
            case .general:
                GeneralSettingsView()
                    .navigationTitle("General")
            case .integration(let integration):
                // .id resets per-integration state (permission, resources) when switching panes.
                IntegrationSettingsView(
                    integration: integration,
                    grantStore: grantStore,
                    providerFor: providerFor
                )
                .id(integration)
                .navigationTitle(integration.displayName)
            }
        }
        .frame(minWidth: 720, idealWidth: 760, minHeight: 540, idealHeight: 600)
        .background(WindowConfigurator { window in
            // Settings windows default to the centered preference toolbar, which puts
            // toolbar items on their own row. Use the unified style so the master switch
            // sits on the title row, like System Settings.
            if window.toolbarStyle != .unified {
                window.toolbarStyle = .unified
            }
            if window.titleVisibility != .visible {
                window.titleVisibility = .visible
            }
        })
        // A menu bar app has no Dock icon, so a permission prompt or another app could
        // bury this window. While Settings is open, show in the Dock and Cmd-Tab.
        .onAppear { AppUI.settingsDidOpen() }
        .onDisappear { AppUI.settingsDidClose() }
    }
}

/// Configures the hosting `NSWindow` once when the view enters a window hierarchy.
private struct WindowConfigurator: NSViewRepresentable {
    let configure: @MainActor (NSWindow) -> Void

    final class ObserverView: NSView {
        var configure: (@MainActor (NSWindow) -> Void)?
        private var configuredWindowNumber: Int?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, configuredWindowNumber != window.windowNumber else { return }
            configuredWindowNumber = window.windowNumber
            configure?(window)
        }
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.configure = configure
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.configure = configure
    }
}

extension Integration {
    var tint: Color {
        switch self {
        case .calendar: .red
        case .reminders: .orange
        case .contacts: .brown
        case .music: .pink
        case .notes: .yellow
        case .mail: .blue
        case .photos: .purple
        case .messages: .green
        }
    }
}

/// System Settings-style rounded icon tile.
struct IconTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 20

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
            .fill(tint.gradient)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.55, weight: .medium))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
            )
            .accessibilityHidden(true)
    }
}

/// Top row of a pane, like Wi-Fi or Bluetooth in System Settings.
private struct PaneHeaderRow<Accessory: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            IconTile(symbol: symbol, tint: tint, size: 40)
            Text(title).font(.headline)
            Spacer()
            accessory
        }
        .padding(.vertical, 4)
    }
}

// MARK: - General

private struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false

    /// The bundled helper inside this copy of the app, wherever it is installed.
    static var helperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macbridge-mcp").path
    }

    /// Paste into an agent (Claude Code, Codex, Gemini CLI, Antigravity…) to have it add MacBridge itself.
    static var setupPrompt: String {
        "Add a local stdio MCP server named \"macbridge\" with the command \(helperPath) and no arguments, at user scope, using your own MCP add command if you have one or your MCP config file if not, then tell me to restart you and call macbridge_status afterward to confirm it works. If your client limits how long a tool call can run (for example Codex's tool_timeout_sec), set it to at least 3600 seconds for this server, since photo analysis can take several minutes."
    }

    var body: some View {
        Form {
            Section {
                PaneHeaderRow(symbol: "point.3.connected.trianglepath.dotted", tint: .indigo, title: "MacBridgeMCP") {
                    EmptyView()
                }
                Text(
                    "MacBridgeMCP lets AI assistants on this Mac use the calendars, reminders, contacts, music, notes, mail, photos, and messages you share here. Sharing applies to every connected assistant."
                )
                LabeledContent(
                    "Version",
                    value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
                )
            }

            Section("Status") {
                if let problem = model.serviceProblem {
                    LabeledContent("Background Service") {
                        HStack(spacing: 8) {
                            Label(problem, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            if model.loginItemNeedsApproval {
                                Button("Open Login Items…") {
                                    SMAppService.openSystemSettingsLoginItems()
                                }
                            }
                        }
                    }
                } else {
                    LabeledContent("Background Service") {
                        Label("Ready", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }

                let count = model.sessions.count
                LabeledContent("Connected Assistants") {
                    if count == 0 {
                        Text("None").foregroundStyle(.secondary)
                    } else {
                        Text(model.sessions.map(\.clientName).joined(separator: ", "))
                    }
                }
            }

            Section("Connect an Assistant") {
                Text(Self.setupPrompt)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Spacer()
                    if copied {
                        Text("Copied").foregroundStyle(.secondary)
                    }
                    Button("Copy Prompt") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.setupPrompt, forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            // Invisible stand-in for the integration panes' master switch, so the title bar
            // keeps the same height and the layout doesn't jump when switching panes.
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) { placeholderSwitch }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { placeholderSwitch }
            }
        }
    }
}

private var placeholderSwitch: some View {
    Toggle("", isOn: .constant(false))
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .hidden()
        .accessibilityHidden(true)
}

// MARK: - Resource outline

struct ResourceNode: Identifiable, Sendable {
    let id: String
    let title: String
    var detail: String?
    /// False for synthetic group rows that aren't a grant key themselves.
    let selectable: Bool
    var children: [ResourceNode]?

    /// Every grant key in this subtree (self if selectable, plus descendants).
    var keys: [String] { (selectable ? [id] : []) + (children ?? []).flatMap(\.keys) }
}

enum ResourceTree {
    /// Turns the provider's flat, ordered list (group + depth) into an outline.
    /// Account rows (`account:`) become their group's parent; other groups get a
    /// synthetic parent whose checkbox selects every child. "Entire Photo Library"
    /// becomes the parent of all album groups.
    static func build(_ items: [ResourceItem]) -> [ResourceNode] {
        var order: [String] = []
        var groups: [String: [ResourceItem]] = [:]
        for item in items {
            if groups[item.group] == nil { order.append(item.group) }
            groups[item.group, default: []].append(item)
        }
        var nodes: [ResourceNode] = []
        var library: ResourceItem?
        for name in order {
            guard var members = groups[name], !members.isEmpty else { continue }
            if members.count == 1, members[0].id == "library" {
                library = members[0]
                continue
            }
            if let first = members.first, first.id.hasPrefix("account:") {
                members.removeFirst()
                nodes.append(ResourceNode(
                    id: first.id,
                    title: name,
                    detail: first.detail.map { $0.prefix(1).uppercased() + $0.dropFirst() },
                    selectable: true,
                    children: nest(members)
                ))
            } else {
                nodes.append(ResourceNode(
                    id: "group:\(name)",
                    title: name,
                    selectable: false,
                    children: nest(members)
                ))
            }
        }
        if let library {
            return [ResourceNode(
                id: library.id,
                title: library.title,
                detail: library.detail,
                selectable: true,
                children: nodes
            )]
        }
        return nodes
    }

    /// Nests by each item's parentID; items whose parent isn't in the list are top level.
    private static func nest(_ items: [ResourceItem]) -> [ResourceNode]? {
        guard !items.isEmpty else { return nil }
        let ids = Set(items.map(\.id))
        var byParent: [String: [ResourceItem]] = [:]
        var roots: [ResourceItem] = []
        for item in items {
            if let parent = item.parentID, ids.contains(parent) {
                byParent[parent, default: []].append(item)
            } else {
                roots.append(item)
            }
        }
        func makeNode(_ item: ResourceItem, _ seen: Set<String>) -> ResourceNode {
            let kids = seen.contains(item.id)
                ? []
                : (byParent[item.id] ?? []).map { makeNode($0, seen.union([item.id])) }
            return ResourceNode(
                id: item.id,
                title: item.title,
                detail: item.detail,
                selectable: true,
                children: kids.isEmpty ? nil : kids
            )
        }
        return roots.map { makeNode($0, []) }
    }

    /// Filters a resource tree by query, preserving any ancestor whose subtree contains a match.
    static func filter(_ nodes: [ResourceNode], query: String) -> [ResourceNode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nodes }
        return nodes.compactMap { node in
            let selfMatches = node.title.localizedStandardContains(trimmed)
                || (node.detail?.localizedStandardContains(trimmed) ?? false)
            if selfMatches { return node }
            guard let children = node.children else { return nil }
            let matchedChildren = filter(children, query: trimmed)
            guard !matchedChildren.isEmpty else { return nil }
            return ResourceNode(
                id: node.id,
                title: node.title,
                detail: node.detail,
                selectable: node.selectable,
                children: matchedChildren
            )
        }
    }

    static func count(_ nodes: [ResourceNode]) -> Int {
        nodes.reduce(0) { $0 + 1 + count($1.children ?? []) }
    }
}

enum CheckState: Sendable { case on, off, mixed }

/// Selection logic for the outline. A row is shared if its own key is selected or an
/// ancestor's is (accounts and folders cover everything inside them).
struct ResourceSelection: Sendable {
    let selected: Set<String>

    func covered(_ node: ResourceNode, ancestors: [ResourceNode]) -> Bool {
        (node.selectable && selected.contains(node.id))
            || ancestors.contains { $0.selectable && selected.contains($0.id) }
    }

    func state(_ node: ResourceNode, ancestors: [ResourceNode]) -> CheckState {
        if covered(node, ancestors: ancestors) { return .on }
        guard let children = node.children, !children.isEmpty else { return .off }
        let states = children.map { state($0, ancestors: ancestors + [node]) }
        if states.allSatisfy({ $0 == .on }) { return .on }
        if states.allSatisfy({ $0 == .off }) { return .off }
        return .mixed
    }

    /// Returns the new selection after checking or unchecking `node`.
    static func apply(_ selected: Set<String>, node: ResourceNode, ancestors: [ResourceNode], on: Bool) -> Set<String> {
        var result = selected
        let subtree = Set(node.keys)
        if on {
            result.subtract(subtree)
            if node.selectable {
                result.insert(node.id)
            } else {
                result.formUnion((node.children ?? []).flatMap(\.keys))
            }
            return result
        }
        result.subtract(subtree)
        // An ancestor that covered this node is replaced by explicit selections of
        // everything else under it, so only this subtree drops out.
        for (index, ancestor) in ancestors.enumerated() where ancestor.selectable && result.contains(ancestor.id) {
            result.remove(ancestor.id)
            let path = Array(ancestors[(index + 1)...]) + [node]
            func expand(_ current: ResourceNode, depth: Int) {
                for child in current.children ?? [] {
                    if depth < path.count, child.id == path[depth].id {
                        if child.id != node.id {
                            expand(child, depth: depth + 1)
                        }
                    } else {
                        result.formUnion(child.selectable ? [child.id] : child.keys)
                    }
                }
            }
            expand(ancestor, depth: 0)
            break
        }
        return result
    }
}

/// Index of each node's ancestors, so table cells can compute inherited state.
private func ancestorIndex(
    _ nodes: [ResourceNode],
    _ path: [ResourceNode] = [],
    into map: inout [String: [ResourceNode]]
) {
    for node in nodes {
        map[node.id] = path
        ancestorIndex(node.children ?? [], path + [node], into: &map)
    }
}

/// "Shared" cell: a native checkbox; rows with children use Toggle(sources:) so they
/// show the mixed state when only some of what's inside is shared.
private struct SharedCheckbox: View {
    let node: ResourceNode
    let ancestors: [ResourceNode]
    let selection: ResourceSelection
    let apply: (ResourceNode, [ResourceNode], Bool) -> Void

    var body: some View {
        let set: (Bool) -> Void = { apply(node, ancestors, $0) }
        Group {
            if let children = node.children, !children.isEmpty {
                let state = selection.state(node, ancestors: ancestors)
                let sources = [
                    Binding(get: { state != .off }, set: set),
                    Binding(get: { state == .on }, set: set),
                ]
                Toggle(sources: sources, isOn: \.self) { Text("Share \(node.title)") }
            } else {
                Toggle("Share \(node.title)", isOn: Binding(
                    get: { selection.covered(node, ancestors: ancestors) },
                    set: set
                ))
            }
        }
        .accessibilityLabel("Share \(node.title)")
    }
}

// MARK: - Integration

struct IntegrationSettingsView: View {
    let integration: Integration
    let grantStore: GrantStore
    let providerFor: (Integration) -> (any IntegrationProvider)?

    @Environment(AppModel.self) private var model
    @State private var localGrantsRevision = 0
    @State private var observerID: UUID?
    @State private var permission: PermissionState?
    @State private var resources: [ResourceItem] = []
    @State private var loadError: String?
    @State private var loading = false
    @State private var working = false
    @State private var showDeniedAlert = false
    @State private var filterText = ""
    @State private var conversationsExpanded = true
    @State private var collapsedPhotoGroups: Set<String> = []
    @State private var contactsPermission: PermissionState?
    @State private var activeTask: Task<Void, Never>?

    private var provider: (any IntegrationProvider)? { providerFor(integration) }

    private var grant: IntegrationGrant {
        _ = model.grantsRevision
        _ = localGrantsRevision
        return grantStore.grant(integration)
    }

    var body: some View {
        let currentGrant = grant
        VStack(alignment: .leading, spacing: 12) {
            // Permission card stays interactive even when the integration is off, so
            // "Open Privacy Settings…" is always clickable when macOS permission is denied.
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    PaneHeaderRow(symbol: integration.symbolName, tint: integration.tint, title: integration.displayName) {
                        EmptyView()
                    }
                    Divider()
                    HStack(spacing: 8) {
                        Text("macOS Permission")
                        Spacer()
                        Text(permission?.label ?? "Checking…")
                            .foregroundStyle(.secondary)
                        if let permission,
                           !permission.isUsable,
                           permission != .notDetermined,
                           permission != .appNotRunning,
                           let provider {
                            Button("Open Privacy Settings…") {
                                NSWorkspace.shared.open(provider.privacySettingsURL)
                            }
                            .accessibilityIdentifier("open-privacy-settings")
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                GroupBox("Permissions") {
                    VStack(alignment: .leading, spacing: 10) {
                        if integration.supportsWrites {
                            permissionToggleRow(
                                title: "Allow changes",
                                subtitle: changesSubtitle,
                                isOn: Binding(
                                    get: { currentGrant.writesEnabled },
                                    set: { enabled in
                                        grantStore.update(integration) { $0.writesEnabled = enabled }
                                    }
                                )
                            )
                        } else {
                            HStack(alignment: .center, spacing: 12) {
                                Text("Access")
                                Spacer(minLength: 12)
                                Label("Always read-only", systemImage: "lock.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if integration == .messages,
                           let contacts = providerFor(.contacts),
                           let contactsPermission,
                           !contactsPermission.isUsable {
                            HStack(alignment: .center, spacing: 12) {
                                Text("Conversation names")
                                Spacer(minLength: 12)
                                if contactsPermission == .notDetermined {
                                    Button("Use Contacts Names") {
                                        runTask {
                                            _ = await contacts.requestPermission()
                                            await reload()
                                        }
                                    }
                                } else {
                                    Button("Open Contacts Privacy Settings…") {
                                        NSWorkspace.shared.open(contacts.privacySettingsURL)
                                    }
                                }
                            }
                        }

                        if integration.supportsDeletions {
                            permissionToggleRow(
                                title: deleteLabel,
                                subtitle: deleteSubtitle,
                                isOn: Binding(
                                    get: { currentGrant.has(GrantOption.deletions) },
                                    set: { setOption(GrantOption.deletions, $0) }
                                )
                            )
                            .disabled(!currentGrant.writesEnabled)
                        }

                        if integration == .photos {
                            permissionToggleRow(
                                title: "Include photo locations",
                                subtitle: "Share each photo's approximate location and allow searching by place.",
                                isOn: Binding(
                                    get: { currentGrant.has(PhotosProvider.includeLocationOption) },
                                    set: { setOption(PhotosProvider.includeLocationOption, $0) }
                                )
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)

                if integration.usesResourceSelection {
                    resourceSection(currentGrant)
                } else {
                    Spacer(minLength: 0)
                }
            }
            .disabled(!currentGrant.enabled)
            .opacity(currentGrant.enabled ? 1 : 0.5)
            .animation(.easeInOut(duration: 0.15), value: currentGrant.enabled)
        }
        .padding(20)
        .alert("\(integration.displayName) access is turned off in macOS", isPresented: $showDeniedAlert) {
            if let provider {
                Button("Open Privacy Settings…") { NSWorkspace.shared.open(provider.privacySettingsURL) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let permission, integration == .messages, let provider {
                let error = provider.permissionError(permission)
                Text([error.message, error.remedy].compactMap { $0 }.joined(separator: " "))
            } else {
                Text("Allow MacBridgeMCP in System Settings › Privacy & Security, then turn \(integration.displayName) on again.")
            }
        }
        .toolbar {
            // Master switch on the title row, without the Liquid Glass capsule toolbar items get on macOS 26+.
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) { masterSwitch(currentGrant) }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { masterSwitch(currentGrant) }
            }
        }
        .onAppear {
            observerID = grantStore.observe { _ in
                Task { @MainActor in localGrantsRevision += 1 }
            }
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
            if let id = observerID {
                grantStore.removeObserver(id)
                observerID = nil
            }
        }
        .task { await reload() }
    }

    private func runTask(_ operation: @escaping @MainActor () async -> Void) {
        activeTask?.cancel()
        activeTask = Task { @MainActor in
            await operation()
        }
    }

    private func permissionToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            permissionLabel(title, subtitle: subtitle)
            Spacer(minLength: 12)
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }

    private func permissionLabel(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func masterSwitch(_ currentGrant: IntegrationGrant) -> some View {
        HStack(spacing: 6) {
            if working { ProgressView().controlSize(.small) }
            Toggle("Share \(integration.displayName)", isOn: Binding(
                get: { currentGrant.enabled },
                set: { setEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .disabled(working)
            .help(currentGrant.enabled ? "Stop sharing \(integration.displayName)" : "Share \(integration.displayName)")
            .accessibilityLabel("Share \(integration.displayName)")
        }
    }

    @ViewBuilder
    private func resourceSection(_ currentGrant: IntegrationGrant) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let rawNodes = integration == .messages ? conversationNodes : ResourceTree.build(resources)
            let nodes = integration == .messages ? rawNodes : ResourceTree.filter(rawNodes, query: filterText)
            let selection = ResourceSelection(selected: currentGrant.selected)
            let ancestors: [String: [ResourceNode]] = {
                var map: [String: [ResourceNode]] = [:]
                ancestorIndex(nodes, into: &map)
                return map
            }()
            let apply: (ResourceNode, [ResourceNode], Bool) -> Void = { node, anc, on in
                grantStore.update(integration) { state in
                    state.selected = ResourceSelection.apply(state.selected, node: node, ancestors: anc, on: on)
                }
            }

            HStack {
                Text("Shared \(integration.resourceNoun.capitalized.replacingOccurrences(of: " And ", with: " and "))")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    runTask { await reload() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.titleAndIcon)
                }
                .controlSize(.small)
                .disabled(loading)
            }

            if integration == .messages || resources.count > 10 || !filterText.isEmpty {
                TextField("Filter \(integration.resourceNoun)", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: filterText) { _, _ in
                        if integration == .messages { conversationsExpanded = true }
                    }
            }

            GeometryReader { space in
                Table(of: ResourceNode.self) {
                    TableColumn("Name") { node in
                        if integration == .messages, let detail = node.detail {
                            HStack {
                                Text(node.title)
                                    .layoutPriority(1)
                                Text(detail).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .help("\(node.title) — \(detail)")
                        } else {
                            Text(node.title)
                        }
                    }
                    TableColumn("Shared") { node in
                        SharedCheckbox(
                            node: node,
                            ancestors: ancestors[node.id] ?? [],
                            selection: selection,
                            apply: apply
                        )
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(integration == .messages && (loading || loadError != nil))
                    }
                    .width(56)
                    .alignment(.center)
                } rows: {
                    if integration == .messages {
                        if let parent = nodes.first, let conversations = parent.children {
                            DisclosureTableRow(parent, isExpanded: $conversationsExpanded) {
                                ForEach(conversations) { TableRow($0) }
                            }
                        }
                    } else if integration == .photos, let library = nodes.first, let groups = library.children {
                        DisclosureTableRow(library, isExpanded: photoExpansion(library.id)) {
                            ForEach(groups) { group in
                                if let albums = group.children {
                                    DisclosureTableRow(group, isExpanded: photoExpansion(group.id)) {
                                        ForEach(albums) { TableRow($0) }
                                    }
                                } else {
                                    TableRow(group)
                                }
                            }
                        }
                    } else {
                        OutlineGroup(nodes, children: \.children)
                    }
                }
                .alternatingRowBackgrounds()
                // Clamp against the split view's transient full-document height proposal during
                // sidebar transitions, while still growing naturally when the user resizes taller.
                .frame(width: space.size.width, height: min(space.size.height, 900))
            }
            .clipped()
            .overlay {
                if loading && resources.isEmpty {
                    ProgressView()
                } else if nodes.isEmpty && loadError == nil {
                    Text(tablePlaceholder(currentGrant))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }

            if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func tablePlaceholder(_ currentGrant: IntegrationGrant) -> String {
        if let permission, !permission.isUsable {
            return permission == .notDetermined
                ? "Turn on \(integration.displayName) to grant macOS access and choose \(integration.resourceNoun)."
                : "Grant macOS permission above to load \(integration.resourceNoun)."
        }
        if !currentGrant.enabled && resources.isEmpty {
            return "Turn on \(integration.displayName) to choose which \(integration.resourceNoun) to share."
        }
        return emptyMessage
    }

    private var emptyMessage: String {
        if !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No matching \(integration.resourceNoun)."
        }
        if integration == .messages {
            return "No local iMessage conversations found."
        }
        return "No \(integration.resourceNoun) found."
    }

    private func photoExpansion(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !collapsedPhotoGroups.contains(id) },
            set: { expanded in
                if expanded {
                    collapsedPhotoGroups.remove(id)
                } else {
                    collapsedPhotoGroups.insert(id)
                }
            }
        )
    }

    private var conversationNodes: [ResourceNode] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let conversations: [ResourceNode] = resources.compactMap { resource in
            guard query.isEmpty
                || resource.title.localizedStandardContains(query)
                || resource.detail?.localizedStandardContains(query) == true else {
                return nil
            }
            return ResourceNode(id: resource.id, title: resource.title, detail: resource.detail, selectable: true)
        }
        guard !conversations.isEmpty else { return [] }
        let title = query.isEmpty ? "All Conversations" : "Matching Conversations"
        return [ResourceNode(id: "group:iMessage", title: title, selectable: false, children: conversations)]
    }

    // MARK: Copy

    private var changesSubtitle: String {
        switch integration {
        case .calendar: "Create, edit, and delete events in shared calendars."
        case .reminders: "Add, edit, complete, and delete reminders, and create lists."
        case .contacts: "Add contacts and edit their details."
        case .music: "Create playlists and add songs to playlists and your library."
        case .notes: "Create notes and folders, add to notes, and move notes between folders."
        case .photos: "Create albums, add photos to albums, and mark favorites."
        case .mail, .messages: ""
        }
    }

    private var deleteSubtitle: String {
        switch integration {
        case .reminders: "Delete shared lists and their reminders."
        case .contacts: "Delete shared contacts."
        case .notes: "Move shared notes and folders to Recently Deleted."
        case .photos: "Move shared photos to Recently Deleted and delete shared albums."
        default: ""
        }
    }

    private var deleteLabel: String {
        switch integration {
        case .reminders: "Allow deleting lists"
        case .contacts: "Allow deleting contacts"
        case .notes: "Allow deleting notes and folders"
        case .photos: "Allow deleting photos and albums"
        default: "Allow deletions"
        }
    }

    // MARK: Actions

    private func setOption(_ option: String, _ on: Bool) {
        grantStore.update(integration) { grant in
            var options = grant.options ?? []
            if on { options.insert(option) } else { options.remove(option) }
            grant.options = options
        }
    }

    private func setEnabled(_ on: Bool) {
        guard on else {
            activeTask?.cancel()
            grantStore.update(integration) { $0.enabled = false }
            loadError = nil
            return
        }
        guard let provider else { return }
        working = true
        runTask {
            let state = await provider.requestPermission()
            guard !Task.isCancelled else { return }
            permission = state
            working = false
            AppUI.bringSettingsToFront()
            if state.isUsable || state == .appNotRunning {
                grantStore.update(integration) { $0.enabled = true }
                await reload()
            } else if state != .notDetermined {
                showDeniedAlert = true
            }
        }
    }

    private func reload() async {
        guard let provider else { return }
        permission = await provider.permission()
        if integration == .messages {
            contactsPermission = await providerFor(.contacts)?.permission()
        }
        guard !Task.isCancelled, grant.enabled, integration.usesResourceSelection else { return }
        loading = true
        defer { loading = false }
        do {
            let loaded = try await provider.resources()
            guard !Task.isCancelled else { return }
            resources = loaded
            loadError = nil
        } catch is CancellationError {
            return
        } catch let error as ToolError {
            loadError = error.message + (error.remedy.map { " " + $0 } ?? "")
        } catch {
            loadError = error.localizedDescription
        }
    }
}

#if DEBUG
private final class PreviewProvider: IntegrationProvider {
    let integration: Integration
    let state: PermissionState
    let items: [ResourceItem]
    let privacySettingsURL = URL(fileURLWithPath: "/")
    let tools: [ToolSpec] = []

    init(integration: Integration, state: PermissionState, items: [ResourceItem] = []) {
        self.integration = integration
        self.state = state
        self.items = items
    }

    func permission() async -> PermissionState { state }
    func requestPermission() async -> PermissionState { state }
    func resources() async throws -> [ResourceItem] { items }
}

#Preview("General Settings") {
    let model = AppModel()
    model.sessions = [
        XPCServer.SessionInfo(id: UUID(), clientName: "Claude Desktop", connectedAt: Date()),
    ]
    return SettingsView(grantStore: GrantStore(initial: Grants()), providerFor: { _ in nil })
        .environment(model)
}

#Preview("Calendar Denied") {
    let provider = PreviewProvider(integration: .calendar, state: .denied)
    return IntegrationSettingsView(
        integration: .calendar,
        grantStore: GrantStore(initial: Grants()),
        providerFor: { $0 == .calendar ? provider : nil }
    )
    .environment(AppModel())
    .frame(width: 520, height: 540)
}

#Preview("Calendar Enabled") {
    var grants = Grants()
    grants[.calendar].enabled = true
    grants[.calendar].writesEnabled = true
    grants[.calendar].selected = ["cal-work"]
    let provider = PreviewProvider(
        integration: .calendar,
        state: .authorized,
        items: [
            ResourceItem(id: "cal-work", title: "Work", group: "iCloud"),
            ResourceItem(id: "cal-personal", title: "Personal", group: "iCloud"),
            ResourceItem(id: "cal-family", title: "Family", group: "iCloud"),
            ResourceItem(id: "cal-holidays", title: "US Holidays", group: "Subscribed"),
        ]
    )
    return IntegrationSettingsView(
        integration: .calendar,
        grantStore: GrantStore(initial: grants),
        providerFor: { $0 == .calendar ? provider : nil }
    )
    .environment(AppModel())
    .frame(width: 540, height: 560)
}

#Preview("Calendar Dark") {
    var grants = Grants()
    grants[.calendar].enabled = true
    grants[.calendar].writesEnabled = true
    grants[.calendar].selected = ["cal-work"]
    let provider = PreviewProvider(
        integration: .calendar,
        state: .authorized,
        items: [
            ResourceItem(id: "cal-work", title: "Work", group: "iCloud"),
            ResourceItem(id: "cal-personal", title: "Personal", group: "iCloud"),
            ResourceItem(id: "cal-holidays", title: "US Holidays", group: "Subscribed"),
        ]
    )
    return IntegrationSettingsView(
        integration: .calendar,
        grantStore: GrantStore(initial: grants),
        providerFor: { $0 == .calendar ? provider : nil }
    )
    .environment(AppModel())
    .preferredColorScheme(.dark)
    .frame(width: 540, height: 560)
}
#endif
