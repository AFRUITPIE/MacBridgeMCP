# MacBridgeMCP

MacBridgeMCP is a macOS menu bar app that lets AI assistants that run local MCP servers (Claude, Gemini CLI, Codex) work with your Calendar, Reminders, Contacts, Apple Music, Notes, Mail, Photos and Messages. They only see what you choose to share.

- **Requires:** macOS 26 or later. Building requires Xcode 27 or later.
- **Transport:** local stdio only. Each assistant launches the bundled `macbridge-mcp` helper.
- **Default access:** nothing is shared until you turn it on. What you share starts read-only. You allow changes, and separately deleting, per integration. Mail and Messages are always read-only.

## Privacy, in plain language

MacBridgeMCP reads the Apple data you select, on your Mac. When an assistant calls a tool, the assistant receives the result and may send it to its cloud model. Share only what you're comfortable sending to the assistants you use. Sharing applies to every assistant connected on this Mac.

- Search tools return compact results such as titles, dates and senders. Full content, such as a message body, a note's text or a contact card, is returned only when an assistant asks for that item.
- Free/busy lookups compute availability on the Mac and never return event titles.
- Photos returns metadata unless an assistant asks for the image. Locations are included only if you turn them on, rounded to about 100 m.
- MacBridgeMCP keeps no logs of your data. Diagnostics go to the unified system log without personal content. Results of write requests that pass an `idempotency_key` are kept for 24 hours in `~/Library/Application Support/MacBridgeMCP/idempotency.json`, so retries don't duplicate items.

## How it works

```
Assistant ── stdio (MCP) ──> macbridge-mcp ── XPC (same-team code signing) ──> MacBridgeMCP.app
(one helper per session)     (inside the app)                                   EventKit, Contacts, MusicKit,
                                                                               PhotoKit + Vision, Apple Events
                                                                               (Notes, Mail), SQLite (Messages)
```

- Every Apple framework call runs inside the signed app, so permission prompts name MacBridgeMCP.
- The app registers a launch agent (`SMAppService`) with a Mach service, and launchd starts it when a helper connects. If you open the app from Finder, that copy registers the agent, asks the running copy to show Settings, and quits.
- XPC accepts only peers signed by the same team with the expected identifier (`com.haydenhong.MacBridgeMCP` or `.cli`).
- Grants are checked on every call. Settings changes apply to connected sessions immediately and update their tool lists.

## Build and install

1. Open `MacBridgeMCP.xcodeproj` and choose your team under **Signing & Capabilities** for both targets. Or copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`. If you change the bundle ID, update `Config/com.haydenhong.MacBridgeMCP.agent.plist` to match.
2. Build a Release copy and put it in Applications:
   ```bash
   xcodebuild -project MacBridgeMCP.xcodeproj -scheme MacBridgeMCP -configuration Release -derivedDataPath build/release build
   ```
   ```bash
   ditto build/release/Build/Products/Release/MacBridgeMCP.app /Applications/MacBridgeMCP.app
   ```
3. Open `/Applications/MacBridgeMCP.app` once. If macOS asks, allow it in **System Settings › General › Login Items & Extensions**. This lets assistants start it. It doesn't open at login on its own.

### MusicKit setup

The Music tools need the MusicKit service on the App ID. In [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list), open **com.haydenhong.MacBridgeMCP**, turn on **MusicKit** under App Services, and rebuild. Reading your library needs Sync Library. Adding to your library or playlists also needs an Apple Music subscription.

## Tests

```bash
cd Packages/MacBridgeKit && swift test
```

Everything except the thin app shell lives in the `MacBridgeKit` package, and its tests never touch your data:

- Integration tools run against in-memory fake backends, with in-memory grants and a fixed clock and time zone.
- Messages queries run against a generated `chat.db` in a temporary folder.
- Apple Music requests are replayed from canned responses.
- Notes and Mail scripts are compiled, but no Apple Events are sent.
- Vision runs on generated images.

CI (`.github/workflows/ci.yml`) runs the package tests and an unsigned app build on every pull request. `DocsTests` fails when `docs/tools.json` or `docs/TOOLS.md` drift from the code. Regenerate them with `UPDATE_DOCS=1 swift test --filter DocsTests`.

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

## Share data

Open **Settings…** from the menu bar icon and choose an integration in the sidebar:

1. Turn on **Share … with assistants**. macOS asks for permission:
   | Integration | Where it lives in System Settings › Privacy & Security |
   |---|---|
   | Calendar, Reminders, Contacts, Photos | The category of the same name |
   | Apple Music | Media & Apple Music |
   | Notes, Mail | Automation › MacBridgeMCP |
   | Messages | Full Disk Access (grant it there; macOS has no prompt) |
2. Check what to share: calendars, lists, contact accounts, Notes accounts or folders, mailboxes, albums (or the entire library), or iMessage conversations. Sharing a Notes or Mail account or folder also shares everything inside it. Lists, folders and albums that assistants create are shared automatically.
3. Turn on **Allow changes** and **Allow deleting** if you want them.

Assistants can call `macbridge_status` to see what's shared and what needs fixing.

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

See [docs/TOOLS.md](docs/TOOLS.md) for every tool's description and [docs/tools.json](docs/tools.json) for the schemas.

## Troubleshooting

- **Tools are missing:** the integration is off, nothing is selected, or changes aren't allowed. Ask the assistant to call `macbridge_status`.
- **The assistant can't reach MacBridgeMCP:** open the app from Applications and allow it under Login Items.
- **Notes or Mail permission errors:** System Settings › Privacy & Security › Automation › MacBridgeMCP.
- **Unsigned builds** refuse all connections by design, because the peer can't be verified.
