// swift-tools-version: 6.2
//
// MacBridgeKit holds everything in MacBridgeMCP that can be built and tested
// without the app bundle. The test targets only link modules that have no
// access to real Apple data: integration logic talks to backend protocols,
// and only `MacBridgeLive` (which no test target links, except for its
// pure parsing helpers) imports EventKit, Contacts, Photos, or MusicKit.

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "MacBridgeKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MacBridgeCore", targets: ["MacBridgeCore"]),
        .library(name: "MacBridgeIntegrations", targets: ["MacBridgeIntegrations"]),
        .library(name: "MacBridgeIPC", targets: ["MacBridgeIPC"]),
        .library(name: "MCPStdio", targets: ["MCPStdio"]),
        .library(name: "MacBridgeHelperKit", targets: ["MacBridgeHelperKit"]),
        .library(name: "MacBridgeLive", targets: ["MacBridgeLive"]),
    ],
    targets: [
        // Tool model, grants, idempotency, paging, dates. Foundation only.
        .target(name: "MacBridgeCore", swiftSettings: strictSettings),

        // Every MCP tool, written against backend protocols. No Apple data frameworks.
        .target(
            name: "MacBridgeIntegrations",
            dependencies: ["MacBridgeCore"],
            swiftSettings: strictSettings
        ),

        // Wire protocol between macbridge-mcp and the app, plus XPC transport.
        .target(
            name: "MacBridgeIPC",
            dependencies: ["MacBridgeCore"],
            swiftSettings: strictSettings
        ),

        // A small, dependency-free MCP server over stdio (JSON-RPC 2.0).
        .target(
            name: "MCPStdio",
            dependencies: ["MacBridgeCore"],
            swiftSettings: strictSettings
        ),

        // The macbridge-mcp executable's logic: MCP on one side, XPC on the other.
        .target(
            name: "MacBridgeHelperKit",
            dependencies: ["MacBridgeCore", "MacBridgeIPC", "MCPStdio"],
            swiftSettings: strictSettings
        ),

        // Real backends: EventKit, Contacts, MusicKit, PhotoKit, Vision, Apple Events, SQLite.
        .target(
            name: "MacBridgeLive",
            dependencies: ["MacBridgeCore", "MacBridgeIntegrations"],
            swiftSettings: strictSettings,
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        .testTarget(name: "MacBridgeCoreTests", dependencies: ["MacBridgeCore"], swiftSettings: strictSettings),
        .testTarget(
            name: "MacBridgeIntegrationsTests",
            dependencies: ["MacBridgeCore", "MacBridgeIntegrations"],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "MacBridgeIPCTests",
            dependencies: ["MacBridgeCore", "MacBridgeIPC"],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "MCPStdioTests",
            dependencies: ["MacBridgeCore", "MCPStdio"],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "MacBridgeHelperKitTests",
            dependencies: ["MacBridgeCore", "MacBridgeIPC", "MCPStdio", "MacBridgeHelperKit"],
            swiftSettings: strictSettings
        ),
        // Only exercises pure helpers in MacBridgeLive (SQLite fixtures, script output
        // parsing). See Tests/MacBridgeLiveTests/README.md for the rules.
        .testTarget(
            name: "MacBridgeLiveTests",
            dependencies: ["MacBridgeCore", "MacBridgeIntegrations", "MacBridgeLive"],
            swiftSettings: strictSettings
        ),
    ]
)
