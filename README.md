# MacBridgeMCP

MacBridgeMCP is a macOS menu bar app that lets **Claude Desktop** and **Gemini CLI** work with your Calendar, Reminders, Contacts, Apple Music, Notes, Mail, Photos, and Messages, limited to exactly what you choose to share.

- **Minimum macOS:** 14.0 (Sonoma)
- **Transport:** local stdio only. Each assistant launches the bundled `macbridge-mcp` executable.
- **Default access:** nothing is shared until you turn it on. Everything you share starts read-only, and you allow changes separately for each integration. Mail and Messages are always read-only.

## Privacy, in plain language

MacBridgeMCP reads the Apple data you select, on your Mac. When an assistant calls one of its tools, the assistant receives the result, and it may send that result to its cloud model (Anthropic for Claude, Google for Gemini). Share only what you're comfortable sending to the assistants you use.

What you share in MacBridgeMCP applies to **every** assistant connected on this Mac. There are no per-assistant grants.

Data minimization:

- Search tools return compact results (titles, dates, senders). Full content, such as a message body, a note's text or a contact's fields, is returned only when an assistant asks for that specific item.
- Free/busy lookups compute availability on the Mac and never return event titles.
- Photos returns metadata by default. The photo itself is returned only when an assistant asks for it with `include_image` (1568 px by default, any size up to full resolution on request). Location is included only if you turn it on.
- MacBridgeMCP keeps no logs of your data. Diagnostics go to Apple's unified system log (`os.Logger`) and stderr and contain no personal content. Outcomes of idempotent write requests (`idempotency_key`) are cached locally for 24 hours in `~/Library/Application Support/MacBridgeMCP/idempotency.json` (`0600` permissions) so retries don't duplicate items.

## How it works

```
Claude Desktop ─┐  stdio (MCP)                 XPC (code-signing checked)
Gemini CLI ─────┼──> macbridge-mcp (helper) ─────────────> MacBridgeMCP.app ──> EventKit, Contacts,
(one helper per │    inside the app bundle                  (LaunchAgent,        MusicKit, PhotoKit,
 client session)                                             started on demand)   Apple Events → Notes, Mail
                                                                                 SQLite → Messages
```

- Every Apple framework call and Apple Event runs inside the signed app, so macOS permission prompts name **MacBridgeMCP**, not your terminal or Claude.
- The app registers a LaunchAgent (`SMAppService`) with a Mach service. launchd starts the app the first time a helper connects. If the app has never been opened, the helper opens it once to register the agent.
- Both sides of the XPC connection require the peer to be signed with the same Apple Team ID and the expected identifier (`com.haydenhong.MacBridgeMCP` or `com.haydenhong.MacBridgeMCP.cli`).
- Each helper process is its own session, and responses always go back to the request that made them. Changes in Settings apply to running sessions immediately, and the tool list updates through `notifications/tools/list_changed`.

## Build and install

Requirements: Xcode 27 or later, and an Apple Developer team (needed for signing; MusicKit also needs the App ID setup below).

1. Open `MacBridgeMCP.xcodeproj`. Under **Signing & Capabilities** for both targets, choose your team (or copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and customize your team/bundle ID). If you change the bundle ID, `Shared/IPC.swift` derives its Mach service and helper identifiers from `Bundle.main.bundleIdentifier` automatically; update `Config/com.haydenhong.MacBridgeMCP.agent.plist` to match. To debug the service directly in Xcode without LaunchAgent handoff, pass `--service` or set `MACBRIDGE_RUN_SERVICE=1` in the scheme's Run arguments/environment.
2. Select the **MacBridgeMCP** scheme and choose **Product › Archive**. Then use **Distribute App › Copy App** (or Developer ID for other Macs). A command-line alternative:
   ```bash
   xcodebuild -project MacBridgeMCP.xcodeproj -scheme MacBridgeMCP -configuration Release -derivedDataPath build/release build
   ```
   ```bash
   ditto build/release/Build/Products/Release/MacBridgeMCP.app /Applications/MacBridgeMCP.app
   ```
3. Open **/Applications/MacBridgeMCP.app** once. Its icon appears in the menu bar and Settings opens.
4. If macOS shows "Background Items Added" or Settings reports that approval is needed, allow MacBridgeMCP in **System Settings › General › Login Items & Extensions**. This lets assistants start it automatically. It does not open at login on its own.

The build embeds the signed helper at `MacBridgeMCP.app/Contents/MacOS/macbridge-mcp` and the LaunchAgent at `Contents/Library/LaunchAgents/`.

### Tests

Open the `MacBridgeMCP` scheme in Xcode and choose **Product › Test** (⌘U). The suite also runs from the command line without requiring signing certificates (the same command runs in GitHub Actions CI):

```bash
xcodebuild -project MacBridgeMCP.xcodeproj -scheme MacBridgeMCP -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM="" test
```

The test suite uses **Swift Testing** + `XCTest` and is **100% isolated from your real Apple data**: every integration provider uses an in-memory mock backend protocol (or a temporary SQLite fixture for Messages), an in-memory `GrantStore`, and an in-memory `IdempotencyStore`. It covers Core utilities (`Args`, `DateCodec` DST/leap years, `Paging`, `OpaqueRef`, `GrantStore`, `IdempotencyStore`, `ToolRegistry`, `StatusTool`, `InitializeSanitizer`), all 8 integrations (grant isolation, write/delete gates, idempotent batch resume, DST sorting, `NSMutableString` iMessage decoding, Vision clustering), and `SettingsView` UI behavior.

### MusicKit developer setup

The Music tools need MusicKit's automatic developer token, which only works if the App ID has the MusicKit service enabled:

1. In [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list), open the identifier **com.haydenhong.MacBridgeMCP** (Xcode creates it on first signed build).
2. Under **App Services**, enable **MusicKit** and save.
3. Rebuild. If Music calls return "Apple Music rejected MacBridgeMCP's developer token", this step is missing or hasn't propagated yet (it can take a few minutes).

Using Music also requires:
- Searching the catalog: authorization only.
- Reading the library: Sync Library turned on in the Music app.
- Creating playlists or adding to your library: an active Apple Music subscription and Sync Library. On macOS, MusicKit's `MusicLibrary` write APIs aren't available, so these go through the Apple Music API with MusicKit's tokens. Apple only allows adding tracks to playlists you created.

## Connect an assistant

Print a ready-to-paste config with the real path of your installed copy:

```bash
/Applications/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp --print-config claude
```

### Claude Desktop

Edit `~/Library/Application Support/Claude/claude_desktop_config.json` (Claude › Settings › Developer › Edit Config), merge in the following, then quit and reopen Claude Desktop:

```json
{
  "mcpServers": {
    "macbridge": {
      "command": "/Applications/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp",
      "args": []
    }
  }
}
```

### Gemini CLI

Edit `~/.gemini/settings.json` (user-wide) or `.gemini/settings.json` in a project, merge in the following, then restart `gemini`:

```json
{
  "mcpServers": {
    "macbridge": {
      "command": "/Applications/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp",
      "args": [],
      "trust": false
    }
  }
}
```

`"trust": false` keeps Gemini CLI asking before each tool call. Running `/mcp` in Gemini CLI lists the tools it sees.

### A different install location

The command must be the absolute path to the helper inside the app bundle: `<where the app is>/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp`. For example, with the app in `~/Applications`:

```json
"command": "/Users/you/Applications/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp"
```

Don't use `~`, because clients don't expand it. Running `--print-config` from the copy you installed prints the right path. If you move the app, open it once from its new location (this re-registers the background service), then update the configs.

## Grant access

Open **MacBridgeMCP › Settings…** from the menu bar and pick an integration in the sidebar. For each integration:

1. Turn on the switch at the top right of the window. macOS prompts for supported integrations. Messages uses the manual grant below.
   | Integration | macOS prompt | Where it lives in System Settings › Privacy & Security |
   |---|---|---|
   | Calendar | Full calendar access | Calendars |
   | Reminders | Full reminders access (separate from Calendar) | Reminders |
   | Contacts | Contacts access | Contacts |
   | Apple Music | Media & Apple Music | Media & Apple Music |
   | Notes | Automation: "control Notes" | Automation › MacBridgeMCP › Notes |
   | Mail | Automation: "control Mail" (separate from Notes) | Automation › MacBridgeMCP › Mail |
   | Photos | Photos library access | Photos |
   | Messages | Manual grant for the local Messages store | Full Disk Access |
2. Choose what to share: calendars, reminder lists, contact accounts, Notes accounts or folders, Mail accounts or mailboxes, Photos albums (or "Entire Photo Library"), or individual iMessage conversations. Account names are shown so calendars or folders with the same name can be told apart.
   - Selecting a Notes or Mail **account** shares everything in it, including folders added later. Selecting a **folder or mailbox** also shares what's inside it.
   - Lists, Notes folders, and albums created through MacBridgeMCP are shared automatically.
3. Optionally turn on **Allow changes** (available for the writable integrations). For Photos, **Include photo locations** is a separate opt-in.
4. Deleting is a separate switch, off by default and only available with Allow changes: **Allow deleting lists** (Reminders), **Allow deleting contacts**, **Allow deleting notes and folders**, and **Allow deleting photos and albums** (Photos; deleted photos go to Recently Deleted for 30 days). Deleted reminder lists and contacts can't be recovered. Deleted notes stay in Notes' Recently Deleted for 30 days. Deleting an album keeps its photos.

If a permission was denied, use **Open Privacy Settings…** on that tab, allow MacBridgeMCP, then toggle the integration off and on.

For Messages, open **System Settings › Privacy & Security › Full Disk Access** and allow the installed **MacBridgeMCP.app**. If macOS offers folder-specific access, select `~/Library/Messages`. Reopen MacBridgeMCP and turn on **Messages** in its Settings. Use the **Shared** checkbox on **All Conversations** to share or clear the currently loaded conversations, or use the individual conversation checkboxes below it. While filtering, the **Matching Conversations** row applies to the matches. Use **Refresh** to load new conversations. Settings shows saved chat names and uses Contacts names for unnamed chats when macOS allows access to Contacts. The macOS grant can be broader than the conversation selection, which MacBridgeMCP checks on each call.

Assistants can call `macbridge_status` at any time to see what's shared, the effective read/write access, and problems you can fix.

## Revoke access

You can do any of these at any time. They take effect on the next tool call, including in sessions that are already connected:

- **Stop sharing something:** uncheck it in Settings, turn off **Allow changes**, or turn the integration off. Tools that are no longer allowed disappear from connected assistants.
- **Revoke macOS permission:** System Settings › Privacy & Security › the category from the table above › turn MacBridgeMCP off. For Notes and Mail use Automation › MacBridgeMCP. To reset every prompt:
  ```bash
  tccutil reset All com.haydenhong.MacBridgeMCP
  ```
- **Stop assistants from starting MacBridgeMCP:** turn it off in System Settings › General › Login Items & Extensions, and remove the `macbridge` entry from the client configs.
- **Uninstall:** quit MacBridgeMCP, remove the client config entries, delete the app, and optionally delete `~/Library/Application Support/MacBridgeMCP` (idempotency records) and its preferences:
  ```bash
  defaults delete com.haydenhong.MacBridgeMCP
  ```

## Tools

| Integration | Tools |
|---|---|
| Status | `macbridge_status` |
| Calendar | `calendar_list_calendars`, `calendar_search_events`, `calendar_get_event`, `calendar_find_free_time`, `calendar_create_event`\*, `calendar_update_event`\*, `calendar_delete_event`\* |
| Reminders | `reminders_list_lists`, `reminders_create_list`\*, `reminders_search`, `reminders_get`, `reminders_create`\*, `reminders_update`\*, `reminders_set_completed`\*, `reminders_delete`\*, `reminders_delete_list`† |
| Contacts | `contacts_search`, `contacts_get`, `contacts_list_groups`, `contacts_list_group_members`, `contacts_create`\*, `contacts_update`\*, `contacts_delete`† |
| Apple Music | `music_search`, `music_get_item`, `music_list_playlist_tracks`, `music_create_playlist`\*, `music_add_to_playlist`\*, `music_add_to_library`\* |
| Notes | `notes_list_folders`, `notes_create_folder`\*, `notes_search`, `notes_get`, `notes_create`\*, `notes_append`\*, `notes_move`\*, `notes_delete`†, `notes_delete_folder`† |
| Mail | `mail_list_mailboxes`, `mail_search_messages`, `mail_get_message` |
| Messages | `messages_list_conversations`, `messages_search`, `messages_get` |
| Photos | `photos_list_albums`, `photos_search`, `photos_get`, `photos_analyze`, `photos_find_similar`, `photos_create_album`\*, `photos_add_to_album`\*, `photos_set_favorite`\*, `photos_delete`†, `photos_delete_album`† |

\* Listed only when **Allow changes** is on for that integration.
† Listed only when that integration's deletion switch is also on. Deleting a list or folder requires the assistant to state how many reminders or notes it contains, and the call is refused if the count is wrong. Playlists can't be deleted through MacBridgeMCP.

Behavior worth knowing:

- **Grants are checked on every call,** including lookups by ID and both the source and destination of a move.
- **Pagination:** list and search tools return at most 20 items by default (max 100) plus a `next_cursor`.
- **Errors** include a `code`, a `message`, and a `remedy`. Codes: `permission_denied`, `not_shared`, `read_only`, `stale_reference`, `ambiguous`, `unsupported`, `locked`, `subscription_required`, and others.
- **Idempotency:** tools that create content (`*_create*`, `notes_append`, `music_add_to_playlist`, `photos_add_to_album`, and others) accept `idempotency_key`. A retry with the same key and arguments replays the original result. A partially completed batch resumes, skipping items that already succeeded. Keys are kept for 24 hours.
- **Calendar:** searches need a start and end (at most 366 days). Every occurrence of a recurring event gets its own `occurrence_id`. Changing or deleting a recurring event requires `scope` (`this_occurrence`, `this_and_future`, `all_occurrences`). All-day events use dates, with an inclusive end date. Times accept IANA time zones and are DST-safe.
- **Reminders:** `due_date` alone means "that day"; `due_date` + `due_time` means "that day at that time". `reminders_set_completed` takes an explicit boolean, so repeating it can't accidentally reopen a reminder.
- **Contacts:** `contacts_update` can add, change or remove one labeled value (phone, email, URL or address) and leaves the rest untouched.
- **Notes:** Pass `format: "markdown"` to `notes_create` or `notes_append` for formatted headings, lists, quotes, code, emphasis, and links. Plain text is the default. `notes_append` refuses, leaving the note unchanged, when the note contains attachments, tables, lists or checklists, or other formatting that Notes' scripting interface can't round-trip. Locked notes are reported as `locked`.
- **Mail:** bodies are fetched only by `mail_get_message`, which re-checks the message's current mailbox and restores its read/unread state.

## iMessage history

Messages reads the local history available on this Mac, including iMessages synced by Messages in iCloud. Settings and the conversation list show the most recent readable iMessage date for each conversation and sort by that date. Search requires one shared conversation and can filter by text, date range, or direction. Search returns references and metadata. Use `messages_get` to read one message's plain-text body. The tools cover iMessage text, including supported archived text. SMS, MMS, RCS, attachments, reactions, and message changes are outside this integration's scope. The private database format can vary across macOS versions, and unsupported message bodies are reported as unavailable.

## Photo analysis

`photos_analyze` and `photos_find_similar` run Apple's Vision framework on the Mac, live, when an assistant calls them. Nothing is analyzed in the background and nothing is cached.

- **`photos_analyze`** runs the Vision requests the assistant chooses over specific photos or a whole album or date range: quality (score from -1 to 1, plus a utility flag for receipts, documents, and screenshots; macOS 15 and later), labels, faces, text, barcodes, saliency, horizon, animals, humans, and document detection. Analysis always runs at full resolution on the photo as it appears in Photos (including edits), with accurate text recognition. It can set text languages and label confidence, and filter or sort results so the output stays small.
- **`photos_find_similar`** fingerprints photos with Vision and groups near-duplicates. The assistant sets the distance threshold (default 0.4), and, for an album or date range, the time window: photos taken within 5 to 30 seconds of each other, in 5-second steps (default 10). Specific photo IDs are compared as every pair. Each group lists its photos in time order with their quality and face scores, favorite status, and size; the assistant decides which to keep.

Large scopes take minutes; for example, comparing a 9,700-photo library took several minutes. Calls report progress and have no MacBridge timeout, so they finish as long as the client waits. Claude Code and Claude Desktop wait. Codex cuts MCP calls off after `tool_timeout_sec`, so raise it in `~/.codex/config.toml`:

```toml
[mcp_servers.macbridge]
tool_timeout_sec = 3600
```

A typical cleanup: `photos_find_similar` → look at each group with `photos_get` (`include_image`) → collect rejects in an album with `photos_add_to_album` → review them in Photos → `photos_delete`, which macOS asks you to confirm.

## Troubleshooting

- **"MacBridgeMCP is not running and could not be started":** open the app from Applications and allow it under Login Items.
- **Tools missing in the assistant:** the integration is off, nothing is selected, or writes aren't allowed. Ask the assistant to run `macbridge_status`.
- **Notes or Mail errors about Automation:** System Settings › Privacy & Security › Automation › MacBridgeMCP. Make sure Notes or Mail is checked.
- **Unsigned builds** (for example with `CODE_SIGNING_ALLOWED=NO`) refuse all connections by design, because the peer can't be verified.
