# Contributing to MacBridgeMCP

MacBridgeMCP handles personal data, so changes need tests, and tests must never touch real data.

## Layout

- `Packages/MacBridgeKit`: everything testable.
  - `MacBridgeCore`: the tool model, grants, idempotency, paging and dates.
  - `MacBridgeIntegrations`: every tool, written against backend protocols. No Apple data frameworks.
  - `MacBridgeLive`: the real backends (EventKit, Contacts, MusicKit with the Apple Music API, PhotoKit and Vision, Apple Events, SQLite).
  - `MacBridgeIPC`, `MCPStdio` and `MacBridgeHelperKit`: XPC, the MCP stdio server, and the helper's logic.
- `MacBridgeMCP/`: the SwiftUI app shell (Dock and menu bar, Settings, launch agent, tool host).
- `macbridge-mcp/main.swift`: the helper executable.

## Rules

- Swift 6 language mode with strict concurrency. `@unchecked Sendable` needs a comment saying what guarantees safety, such as a serial queue.
- New tool behavior gets a test in `MacBridgeIntegrationsTests` against a fake backend. The tests include negative cases, so unshared calendars, lists, folders, mailboxes, albums, accounts and conversations are rejected, and a forged reference to one is too.
- `MacBridgeLiveTests` only test pure helpers: SQL against generated fixtures, response parsing, script compilation, and Vision on generated images. Nothing may read or change the user's data.
- Tool schemas must match their input `CodingKeys`. `CatalogTests` checks this.
- After changing a tool, regenerate the docs with `UPDATE_DOCS=1 swift test --filter DocsTests`.

## Running

```bash
cd Packages/MacBridgeKit && swift test
```

To try the app, build and copy it to Applications as the README describes, then open it. Copies started by Xcode aren't started by launchd, so they hand off to the registered copy and quit. To debug the service, use **Debug › Attach to Process by PID or Name…** with "MacBridgeMCP", then make an assistant call a tool.
