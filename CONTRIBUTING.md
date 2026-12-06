# Contributing to MacBridgeMCP

Thank you for contributing! MacBridgeMCP handles sensitive personal macOS data, so reliability, Swift 6 concurrency safety, and isolated testing are mandatory for every change.

## Requirements

- macOS 14.0+ (Sonoma or newer)
- Xcode with Swift 6 support

## Architecture & Testing Rules

- **Swift 6 strict concurrency** is enabled across all targets (`MacBridgeMCP`, `macbridge-mcp`, `MacBridgeMCPTests`). Do not suppress data races with unsynchronized `@unchecked Sendable` or `nonisolated(unsafe)`.
- **Never touch real user data in tests:** Every integration provider (`CalendarProvider`, `RemindersProvider`, `ContactsProvider`, `MusicProvider`, `NotesProvider`, `MailProvider`, `PhotosProvider`, `MessagesProvider`) accepts a `Sendable` backend protocol (`CalendarBackend`, `RemindersBackend`, `ContactsBackend`, `MusicBackend`, `AppleScriptRunning`, `PhotosBackend`, or a temporary SQLite `MessagesStore`).
- **Use `TestHarness.makeContext(...)`** for all tool tests — it injects an in-memory `GrantStore` (`defaults: nil`) and in-memory `IdempotencyStore` (`fileURL: nil`) so tests never mutate `UserDefaults` or `~/Library/Application Support/MacBridgeMCP`.
- **Every bug fix or new tool must include Swift Testing (`@Test`) coverage**, including negative grant/isolation tests (verifying unshared calendars, lists, folders, mailboxes, albums, accounts, and conversations are rejected).

## Running Tests Locally

In Xcode: open `MacBridgeMCP.xcodeproj`, select the `MacBridgeMCP` scheme, and press **⌘U**.

From the command line (no code signing required for unit tests):

```bash
xcodebuild -project MacBridgeMCP.xcodeproj \
  -scheme MacBridgeMCP \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  DEVELOPMENT_TEAM="" \
  test
```

## Debugging the App in Xcode

When launched normally from Finder, `MacBridgeMCP.app` runs in Launcher mode (registers its `SMAppService` LaunchAgent, hands off via XPC, and exits). To run the service directly inside Xcode's debugger, pass `--service` or set `MACBRIDGE_RUN_SERVICE=1` in your Run scheme environment variables.
