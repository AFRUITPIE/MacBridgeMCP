# Audit of the previous implementation and what the rewrite changed

This reviews the code in commit `fe1aeb3`, the snapshot before the rewrite. It checks it against the Swift 6 language guide and API Design Guidelines, Apple's framework documentation, and the macOS Human Interface Guidelines. The `rewrite` branch replaces that code; the old code is still in git history.

## Summary

The old app mostly worked, but it was hard to change safely:

- **Tests weren't isolated.** The tests ran inside the real app process. That meant they shared its preferences domain, its privacy permissions and its singletons. Whether a test touched real data depended on each test remembering to inject fakes.
- **Coverage was thin.** There were 32 tests for about 14,000 lines.
- **Concurrency and correctness bugs** existed in Calendar, the Core date output and EventKit access.

The rewrite moves everything except a small SwiftUI shell into a Swift package, `Packages/MacBridgeKit`, whose test targets can't reach Apple data:

- Integration logic talks to backend protocols.
- Only `MacBridgeLive` imports EventKit, Contacts, Photos, MusicKit or Vision.

There are now 209 tests. Every one uses a fake, a fixture or a generated input.

## Findings

### Testing and project

| Finding | Severity | Resolution |
| --- | --- | --- |
| Tests ran inside the real app (`TEST_HOST`), so they shared its `UserDefaults`, privacy permissions and singletons. | High | Tests are package tests with no app host. Integration tests use in-memory grants, a fixed clock and fake backends. Live-backend tests use generated fixtures only. |
| 32 tests for about 14k lines. Calendar, Contacts, Photos and Music logic was mostly untested. | High | 209 tests. Every tool is covered, including negative tests showing that unshared items are rejected. Catalog-wide checks cover schemas, names, read-only integrations and annotations. |
| Tool schemas were declared separately from hand-written argument parsing (`Args`), so they could drift. Misspelled arguments were silently ignored. | High | Each tool decodes a typed `Decodable` input. A test checks that each schema matches its `CodingKeys`, and unknown arguments are rejected. |
| About 12 compiler warnings: Sendable captures, a deprecated MCP API, unused results. | Medium | The package and app build with zero warnings in Swift 6 mode, with ExistentialAny, MemberImportVisibility and InternalImportsByDefault. |
| Singletons for the registry, grant store, idempotency store, providers and XPC server created hidden global state. | Medium | Dependencies are passed in: `ToolRunner(registry:grantStore:idempotency:environment:)`, and services take backends. The app builds them once in `AppModel`. |
| Very large files: `SettingsView` was 1,043 lines, and the Photos, Contacts and Calendar providers were 1,000–1,300 lines each. | Medium | Each integration is split into backend, service and tools files. The Settings UI is five small views. |
| CI ran on `macos-latest` with an unpinned Xcode, and claimed "100% mocked" without enforcing it. | Medium | CI pins the runner and the Xcode major version. Mocking is enforced by package structure. `DocsTests` fails if the tool docs drift. |
| The MCP swift-sdk 0.12.1 decoded `capabilities.experimental` as `[String: String]`, which the spec doesn't allow. That needed a byte-level JSON patch. It also pulled in NIO, swift-log and other packages for a stdio server. | Medium | A small dependency-free MCP stdio server (`MCPStdio`) with its own tests. |

### Core

| Finding | Severity | Resolution |
| --- | --- | --- |
| Time offsets were written as `-0800`, but RFC 3339 requires `-08:00`. | Medium | `DateOutput` writes RFC 3339, with `Z` for UTC. |
| `JSONValue` conformed to `ExpressibleByNilLiteral`, so `cond ? value : nil` silently became `.null`. | Medium | Removed. Optional and null are now distinct. |
| The deletion permission was a stringly-typed option. | Low | `Access` has `read`, `write` and `delete`. The rules (Mail and Messages never writable, deleting needs changes allowed) are enforced in `Grants`, so no code path can store an invalid combination. |

### Integrations

| Finding | Severity | Resolution |
| --- | --- | --- |
| Calendar: the inclusive end of all-day events used a dead ternary (`isMidnight ? max(a,b) : max(a,b)`), giving the wrong day when EventKit returns a midnight end. | High | `EventMapping.exclusiveEnd` normalizes EventKit's end. Output converts it to an inclusive date in the Mac's time zone. Covered by tests. |
| Calendar: the EventKit queue was `.concurrent` while sharing one `EKEventStore`, which isn't thread-safe for mutation. | High | All `EKEventStore` use goes through one serial queue. |
| Calendar: the range check allowed `maxDays * 86400 + 7200` seconds, a DST fudge. | Low | Ranges are measured in calendar days in the requested time zone. |
| Music: playlist edits used MusicKit's local library IDs, which the Apple Music API can't write to. This needed an ID-translation step that could fail. | Medium | Music uses the Apple Music API for reads and writes, so IDs are always the API's own. Responses are tested against canned fixtures. |
| Photos: analysis decoded every photo at full resolution. | Low | Vision gets 1,024 px images, or 2,048 px for text and barcodes. Requests use the Swift Vision API, and a failing request leaves out its field instead of failing the photo. |

### Interface (Human Interface Guidelines)

- **Settings now matches System Settings.** It's a sidebar of integrations with a grouped `Form` for the selected one. Each switch has a one-line explanation. Deleting is disabled until changes are allowed.
- **The menu bar window is short.** It shows connected assistants, what's shared, Settings… (⌘,) and Quit (⌘Q). Before, much of that was in a long settings page.
- **Permission problems are actionable.** Each one shows what's wrong and a button that opens the relevant Privacy & Security pane.
- **Copy uses sentence case and plain language.** Every user-facing string goes through `String(localized:)` or `LocalizedStringKey`, so it's ready for localization.

## Not verified

These need a person at the Mac:

- **Live runs of each backend against real data.** The parsing and SQL are tested, but EventKit, Contacts, PhotoKit, MusicKit and Apple Events behavior was only checked against documentation.
- **Launch agent registration and hand-off** with a signed copy in `/Applications`.
- **Notes' "Recently Deleted" folder.** It is detected by its English name, so other languages may show it as a shareable folder.
- **The Settings window opening from the second-launch hand-off.** It opens Settings from the menu bar icon's view, because SwiftUI only offers `openSettings` inside views.
