# MacBridgeMCP tool reference

Every tool MacBridgeMCP can offer. Assistants only see the tools allowed by the current settings: read tools when an integration is on, write tools with Allow changes, and delete tools with that integration's deletion switch. Deleting calendar events and reminders is part of Allow changes and doesn't need the deletion switch. Generated with `MacBridgeMCP --dump-tools`; the raw schemas are in [tools.json](tools.json).

| Tool | Access | Purpose |
|---|---|---|
| [`macbridge_status`](#macbridge_status) | read | Reports which Apple integrations the user has shared through MacBridgeMCP, the effective read/write access for each, and permission problems the user can fix. |
| [`calendar_list_calendars`](#calendar_list_calendars) | read | Lists the calendars the user shared, with account names to tell apart calendars with the same name and whether each accepts changes. |
| [`calendar_search_events`](#calendar_search_events) | read | Finds event occurrences in shared calendars within a bounded date range (max 366 days). |
| [`calendar_get_event`](#calendar_get_event) | read | Returns full details of one event occurrence: notes, attendees, recurrence, alerts. |
| [`calendar_find_free_time`](#calendar_find_free_time) | read | Computes free time on the Mac across shared calendars and returns candidate slots. |
| [`calendar_create_event`](#calendar_create_event) | write | Creates an event in a shared, writable calendar. |
| [`calendar_update_event`](#calendar_update_event) | write | Changes fields of an event. |
| [`calendar_delete_event`](#calendar_delete_event) | write, destructive | Deletes an event. |
| [`reminders_list_lists`](#reminders_list_lists) | read | Lists the reminder lists the user shared, with account names. |
| [`reminders_create_list`](#reminders_create_list) | write | Creates a reminder list. |
| [`reminders_search`](#reminders_search) | read | Finds reminders in shared lists. |
| [`reminders_get`](#reminders_get) | read | Returns full details of one reminder. |
| [`reminders_create`](#reminders_create) | write | Adds one or more reminders (each separately checkable) to one shared list. |
| [`reminders_update`](#reminders_update) | write | Changes fields of a reminder. |
| [`reminders_set_completed`](#reminders_set_completed) | write | Sets a reminder's completion to the explicit value given. |
| [`reminders_delete_list`](#reminders_delete_list) | write, destructive | Permanently deletes a shared reminder list and every reminder in it. |
| [`reminders_delete`](#reminders_delete) | write, destructive | Deletes a reminder from a shared list. |
| [`contacts_search`](#contacts_search) | read | Finds contacts in shared accounts by name, organization, email, or phone. |
| [`contacts_get`](#contacts_get) | read | Returns all supported fields of one contact. |
| [`contacts_list_groups`](#contacts_list_groups) | read | Lists contact groups in shared accounts. |
| [`contacts_list_group_members`](#contacts_list_group_members) | read | Lists contacts in a group (compact form, paginated). |
| [`contacts_create`](#contacts_create) | write | Creates a contact in a shared account. |
| [`contacts_delete`](#contacts_delete) | write, destructive | Permanently deletes a contact from a shared account. |
| [`contacts_update`](#contacts_update) | write | Makes targeted edits to a contact. |
| [`music_search`](#music_search) | read | Searches the user's music library or the Apple Music catalog. |
| [`music_get_item`](#music_get_item) | read | Returns details for one song, album (with its tracks), artist, or playlist from the library or catalog. |
| [`music_list_playlist_tracks`](#music_list_playlist_tracks) | read | Lists a playlist's tracks in order (paginated). |
| [`music_create_playlist`](#music_create_playlist) | write | Creates a library playlist, optionally with tracks in the given order. |
| [`music_add_to_playlist`](#music_add_to_playlist) | write | Appends songs to the end of a library playlist, preserving the given order. |
| [`music_add_to_library`](#music_add_to_library) | write | Adds Apple Music catalog songs, albums, or playlists to the user's library. |
| [`notes_list_folders`](#notes_list_folders) | read | Lists shared Notes folders with their account and full path, so identically named folders can be told apart. |
| [`notes_create_folder`](#notes_create_folder) | write | Creates a folder inside a shared folder, or at the top level of an account whose folders are all shared. |
| [`notes_search`](#notes_search) | read | Finds notes in shared folders by title (and optionally body text). |
| [`notes_get`](#notes_get) | read | Returns a note's full content as plain text (or Notes HTML). |
| [`notes_create`](#notes_create) | write | Creates a note in a shared folder from plain text or Markdown. |
| [`notes_append`](#notes_append) | write | Appends plain text or Markdown. |
| [`notes_delete`](#notes_delete) | write, destructive | Deletes a note in a shared folder. |
| [`notes_delete_folder`](#notes_delete_folder) | write, destructive | Deletes a shared folder with its subfolders and notes (Notes keeps the notes in Recently Deleted for 30 days). |
| [`notes_move`](#notes_move) | write | Moves a note to another folder. |
| [`mail_list_mailboxes`](#mail_list_mailboxes) | read | Lists the Mail mailboxes the user shared, with account names and full paths. |
| [`mail_search_messages`](#mail_search_messages) | read | Searches shared mailboxes by sender, subject, and date range. |
| [`mail_get_message`](#mail_get_message) | read | Returns one message's headers and plain-text body. |
| [`photos_list_albums`](#photos_list_albums) | read | Lists the photo albums the user shared (or all albums if the whole library is shared). |
| [`photos_search`](#photos_search) | read | Finds photos and videos by date, album, media type, favorites, screenshots, or location (if allowed). |
| [`photos_get`](#photos_get) | read | Returns a photo's metadata and, if include_image is true, the photo as a JPEG. |
| [`photos_analyze`](#photos_analyze) | read | Runs Apple Vision on the Mac, live, over the given photos (photo_ids) or every photo in a scope (album and/or date range), with the requests and options you choose: quality (score -1 to 1 and utility flag for receipts/documents/screenshots), labels, faces (capture quality), text (OCR), barcodes, saliency, horizon, animals, humans, document. |
| [`photos_find_similar`](#photos_find_similar) | read | Groups near-duplicate photos using Apple Vision image fingerprints, computed live on the Mac. |
| [`photos_delete`](#photos_delete) | write, destructive | Moves shared photos to Recently Deleted in Photos, where the user can recover them for 30 days. |
| [`photos_create_album`](#photos_create_album) | write | Creates an album in Photos. |
| [`photos_add_to_album`](#photos_add_to_album) | write | Adds shared photos to a shared album you can edit, in the given order. |
| [`photos_delete_album`](#photos_delete_album) | write, destructive | Deletes one of the user's own albums. |
| [`photos_set_favorite`](#photos_set_favorite) | write | Sets a shared photo's favorite flag to the explicit value given. |
| [`messages_list_conversations`](#messages_list_conversations) | read | Lists shared iMessage conversations and their last message dates. |
| [`messages_search`](#messages_search) | read | Finds messages in one shared iMessage conversation and returns metadata. |
| [`messages_get`](#messages_get) | read | Returns the plain-text body and metadata of one iMessage. |

## Macbridge

### macbridge_status

Reports which Apple integrations the user has shared through MacBridgeMCP, the effective read/write access for each, and permission problems the user can fix. Call this first if a tool you expect is missing or failing.

*read*

No inputs.

**Returns:** `app_version`, `connected_sessions`, `integrations`


## Calendar

### calendar_list_calendars

Lists the calendars the user shared, with account names to tell apart calendars with the same name and whether each accepts changes.

*read*

No inputs.

**Returns:** `calendars`

### calendar_search_events

Finds event occurrences in shared calendars within a bounded date range (max 366 days). Recurring events appear once per occurrence. Returns compact results; use calendar_get_event for details.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `calendar_ids` | array of string |  | Optional subset of shared calendar IDs |
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `end` | string | yes | Range end. A date (YYYY-MM-DD) includes that whole day. |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `query` | string |  | Optional text matched against title, location, and notes |
| `start` | string | yes | Range start (date or date-time) |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `events`, `next_cursor`

### calendar_get_event

Returns full details of one event occurrence: notes, attendees, recurrence, alerts.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `event_id` | string |  | Event ID. For recurring events prefer occurrence_id. |
| `occurrence_id` | string |  | Occurrence reference from calendar_search_events. Identifies one occurrence of a recurring event. |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `event`

### calendar_find_free_time

Computes free time on the Mac across shared calendars and returns candidate slots. Event titles are never returned. Events marked free, canceled, or declined do not block time.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `all_day_events_block` | boolean |  | Treat busy all-day events as blocking (default false) |
| `calendar_ids` | array of string |  | Optional subset of shared calendars to treat as busy |
| `duration_minutes` | integer (5–1440) | yes | Required slot length |
| `end` | string | yes | Range end; a date includes that whole day. Max 62 days. |
| `limit` | integer (1–100) |  | Maximum slots (default 20) |
| `start` | string | yes | Range start (date or date-time) |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |
| `working_days` | array of string: `mon` \| `tue` \| `wed` \| `thu` \| `fri` \| `sat` \| `sun` |  | Days to consider (default mon–fri) |
| `working_hours_end` | string |  | Daily end, HH:mm (default 17:00; 24:00 allowed) |
| `working_hours_start` | string |  | Daily start, HH:mm (default 09:00) |

**Returns:** `slots`, `time_zone`, `truncated`

### calendar_create_event

Creates an event in a shared, writable calendar. Supports all-day events, time zones, alerts, and simple recurrence. Use idempotency_key to avoid duplicates on retry.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `alerts_minutes_before` | array of integer (≤5 items) |  | Alerts, in minutes before start |
| `all_day` | boolean |  | All-day event |
| `calendar_id` | string |  | Target calendar. Optional if only one shared calendar is writable. |
| `end` | string | yes | End, same format as start. For all-day events, the last day (inclusive). |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `location` | string |  | Location |
| `notes` | string |  | Notes |
| `recurrence` | object |  | Optional simple recurrence Fields: `count`, `frequency`*, `interval`, `until` |
| `start` | string | yes | Start: 2026-11-27T09:00 (in time_zone) or with offset. For all-day events, a date (2026-11-27). |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |
| `title` | string | yes | Event title |
| `url` | string |  | URL |

**Returns:** `event`

### calendar_update_event

Changes fields of an event. For recurring events, “scope” is required. Moving to another calendar requires both calendars to be shared and writable. Pass null to clear location, notes, or url.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `alerts_minutes_before` | array of integer (≤5 items) |  | Alerts, in minutes before start |
| `all_day` | boolean |  | All-day event |
| `calendar_id` | string |  | Move to this shared calendar |
| `end` | string |  | End, same format as start. For all-day events, the last day (inclusive). |
| `event_id` | string |  | Event ID. For recurring events prefer occurrence_id. |
| `location` | string |  | Location |
| `notes` | string |  | Notes |
| `occurrence_id` | string |  | Occurrence reference from calendar_search_events. Identifies one occurrence of a recurring event. |
| `scope` | string: `this_occurrence` \| `this_and_future` \| `all_occurrences` |  | Required for recurring events: which occurrences to change. |
| `start` | string |  | Start: 2026-11-27T09:00 (in time_zone) or with offset. For all-day events, a date (2026-11-27). |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |
| `title` | string |  | Event title |
| `url` | string |  | URL |

**Returns:** `event`

### calendar_delete_event

Deletes an event. For recurring events, “scope” is required: this_occurrence, this_and_future, or all_occurrences.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `event_id` | string |  | Event ID. For recurring events prefer occurrence_id. |
| `occurrence_id` | string |  | Occurrence reference from calendar_search_events. Identifies one occurrence of a recurring event. |
| `scope` | string: `this_occurrence` \| `this_and_future` \| `all_occurrences` |  | Required for recurring events: which occurrences to change. |

**Returns:** `deleted`, `scope`


## Reminders

### reminders_list_lists

Lists the reminder lists the user shared, with account names.

*read*

No inputs.

**Returns:** `lists`

### reminders_create_list

Creates a reminder list. It is shared automatically. By default it is created in the same account as the user's default list.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `name` | string | yes | List name |
| `same_account_as_list_id` | string |  | Optional shared list ID whose account to use |

**Returns:** `list`

### reminders_search

Finds reminders in shared lists. Filter by status, overdue, undated, due range, or text. Returns compact results.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `due` | string: `any` \| `overdue` \| `undated` \| `dated` |  | Due filter |
| `due_after` | string |  | Only reminders due on/after this date (YYYY-MM-DD) |
| `due_before` | string |  | Only reminders due on/before this date (YYYY-MM-DD) |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `list_ids` | array of string |  | Optional subset of shared list IDs |
| `query` | string |  | Text matched against title and notes |
| `status` | string: `incomplete` \| `completed` \| `all` |  | Default incomplete |

**Returns:** `next_cursor`, `reminders`

### reminders_get

Returns full details of one reminder.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `id` | string | yes | Reminder ID |

**Returns:** `reminder`

### reminders_create

Adds one or more reminders (each separately checkable) to one shared list. Returns an outcome per item. With idempotency_key, a retry skips items that already succeeded.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `items` | array of object (≤100 items) | yes | Reminders to add, in order Fields: `alert_at_due_time`, `due_date`, `due_time`, `notes`, `priority`, `time_zone`, `title`*, `url` |
| `list_id` | string | yes | Target shared list ID |

**Returns:** `created_count`, `failed_count`, `results`

### reminders_update

Changes fields of a reminder. Pass due_date: null to remove the due date. Moving to another list requires both lists to be shared and writable. Use reminders_set_completed to complete.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `alert_at_due_time` | boolean |  | Add an alert at the due time (default true when due_time is set) |
| `due_date` | string |  | Due date, YYYY-MM-DD. Without due_time the reminder is due that day with no specific time. |
| `due_time` | string |  | Optional due time HH:mm (e.g. “09:00”). Only set when the user named a time. |
| `id` | string | yes | Reminder ID |
| `list_id` | string |  | Move to this shared list |
| `notes` | string |  | Notes |
| `priority` | string: `none` \| `low` \| `medium` \| `high` |  | Priority |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |
| `title` | string |  | Reminder title |
| `url` | string |  | URL |

**Returns:** `reminder`

### reminders_set_completed

Sets a reminder's completion to the explicit value given. Repeating the call with the same value has no further effect.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `completed` | boolean | yes | true to mark complete, false to reopen |
| `id` | string | yes | Reminder ID |

**Returns:** `changed`, `reminder`

### reminders_delete_list

Permanently deletes a shared reminder list and every reminder in it. Pass expected_reminder_count (from reminders_search with status all) to confirm how many reminders will be removed; the call is refused if the count differs.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `expected_reminder_count` | integer (0–) | yes | Number of reminders (complete and incomplete) you expect the list to contain |
| `list_id` | string | yes | Shared list ID |

**Returns:** `deleted`, `reminders_deleted`

### reminders_delete

Deletes a reminder from a shared list.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `id` | string | yes | Reminder ID |

**Returns:** `deleted`


## Contacts

### contacts_search

Finds contacts in shared accounts by name, organization, email, or phone. Returns compact matches (name, organization, one email, one phone, city, account) so people with the same name can be told apart. Use contacts_get for all fields.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `query` | string | yes | Name, organization, email address, or phone number |

**Returns:** `contacts`, `next_cursor`

### contacts_get

Returns all supported fields of one contact. Each phone, email, URL, and address has an id for targeted edits with contacts_update.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `id` | string | yes | Contact ID |

**Returns:** `contact`

### contacts_list_groups

Lists contact groups in shared accounts.

*read*

No inputs.

**Returns:** `groups`

### contacts_list_group_members

Lists contacts in a group (compact form, paginated).

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `group_id` | string | yes | Group ID |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |

**Returns:** `contacts`, `next_cursor`

### contacts_create

Creates a contact in a shared account. Use idempotency_key to avoid duplicates on retry.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `account_id` | string |  | Shared contact account (container) ID. Optional if only one is shared. |
| `birthday` | string |  | Birthday YYYY-MM-DD |
| `department` | string |  | Department |
| `emails` | array of object |  | Email addresses Fields: `label`, `value` |
| `family_name` | string |  | Family Name |
| `given_name` | string |  | Given Name |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `job_title` | string |  | Job Title |
| `middle_name` | string |  | Middle Name |
| `name_prefix` | string |  | Name Prefix |
| `name_suffix` | string |  | Name Suffix |
| `nickname` | string |  | Nickname |
| `organization` | string |  | Organization |
| `phones` | array of object |  | Phone numbers Fields: `label`, `value` |
| `postal_addresses` | array of object |  | Addresses Fields: `city`, `country`, `iso_country_code`, `label`, `postal_code`, `state`, `street` |
| `urls` | array of object |  | URLs Fields: `label`, `value` |

**Returns:** `contact`

### contacts_delete

Permanently deletes a contact from a shared account. This cannot be undone from MacBridgeMCP.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `id` | string | yes | Contact ID |

**Returns:** `deleted`, `name`

### contacts_update

Makes targeted edits to a contact. Scalar fields replace only that field (null clears). add_* appends entries and keeps existing ones, e.g. add a work phone without touching the mobile. update_*/remove_* use entry ids from contacts_get.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `add_emails` | array of object |  | New emails entries to add (existing entries are kept) Fields: `label`, `value` |
| `add_phones` | array of object |  | New phones entries to add (existing entries are kept) Fields: `label`, `value` |
| `add_postal_addresses` | array of object |  | New postal_addresses entries to add (existing entries are kept) Fields: `city`, `country`, `iso_country_code`, `label`, `postal_code`, `state`, `street` |
| `add_urls` | array of object |  | New urls entries to add (existing entries are kept) Fields: `label`, `value` |
| `birthday` | string |  | Birthday YYYY-MM-DD |
| `department` | string |  | Department |
| `family_name` | string |  | Family Name |
| `given_name` | string |  | Given Name |
| `id` | string | yes | Contact ID |
| `job_title` | string |  | Job Title |
| `middle_name` | string |  | Middle Name |
| `name_prefix` | string |  | Name Prefix |
| `name_suffix` | string |  | Name Suffix |
| `nickname` | string |  | Nickname |
| `organization` | string |  | Organization |
| `remove_emails` | array of string |  | Ids of emails entries to remove |
| `remove_phones` | array of string |  | Ids of phones entries to remove |
| `remove_postal_addresses` | array of string |  | Ids of postal_addresses entries to remove |
| `remove_urls` | array of string |  | Ids of urls entries to remove |
| `update_emails` | array of object |  | Existing emails entries to change, by id Fields: `id`*, `label`, `value` |
| `update_phones` | array of object |  | Existing phones entries to change, by id Fields: `id`*, `label`, `value` |
| `update_postal_addresses` | array of object |  | Existing postal_addresses entries to change, by id Fields: `city`, `country`, `id`*, `iso_country_code`, `label`, `postal_code`, `state`, `street` |
| `update_urls` | array of object |  | Existing urls entries to change, by id Fields: `id`*, `label`, `value` |

**Returns:** `contact`


## Music

### music_search

Searches the user's music library or the Apple Music catalog. Results include artist, album, and id so different recordings can be told apart.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `limit` | integer (1–25) |  | Results per type (default 10, max 25) |
| `query` | string | yes | Search text |
| `scope` | string: `library` \| `catalog` | yes | Where to search: the user's library or the Apple Music catalog. |
| `types` | array of string: `songs` \| `albums` \| `artists` \| `playlists` |  | Item types (default: songs) |

**Returns:** `next_cursor`, `results`

### music_get_item

Returns details for one song, album (with its tracks), artist, or playlist from the library or catalog.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `id` | string | yes | Item id from music_search |
| `scope` | string: `library` \| `catalog` | yes | Where to search: the user's library or the Apple Music catalog. |
| `type` | string: `song` \| `album` \| `artist` \| `playlist` | yes | Item type |

**Returns:** `item`

### music_list_playlist_tracks

Lists a playlist's tracks in order (paginated). Accepts library playlist ids from music_search and catalog playlist ids (starting with “pl.”).

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `playlist_id` | string | yes | Playlist id |

**Returns:** `next_cursor`, `tracks`

### music_create_playlist

Creates a library playlist, optionally with tracks in the given order. Use idempotency_key so a retry does not create a second playlist or duplicate tracks.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `description` | string |  | Optional description |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `name` | string | yes | Playlist name |
| `track_ids` | array of string (≤1000 items) |  | Song ids in order (catalog or library ids from music_search) |

**Returns:** `added_count`, `failed_count`, `playlist_id`

### music_add_to_playlist

Appends songs to the end of a library playlist, preserving the given order. Apple Music only allows this for playlists the user created. Use idempotency_key to avoid duplicates on retry.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `playlist_id` | string | yes | Library playlist id (starts with “p.”) |
| `track_ids` | array of string (≤1000 items) | yes | Song ids in order |

**Returns:** `added_count`, `failed_count`

### music_add_to_library

Adds Apple Music catalog songs, albums, or playlists to the user's library. Requires an Apple Music subscription and Sync Library.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `items` | array of object (≤100 items) | yes | Catalog items to add Fields: `id`*, `type`* |

**Returns:** `added_count`


## Notes

### notes_list_folders

Lists shared Notes folders with their account and full path, so identically named folders can be told apart.

*read*

No inputs.

**Returns:** `folders`

### notes_create_folder

Creates a folder inside a shared folder, or at the top level of an account whose folders are all shared.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `account_name` | string |  | Or: account to create a top-level folder in (whole account must be shared) |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `name` | string | yes | Folder name |
| `parent_folder_id` | string |  | Shared folder to create it in |

**Returns:** `folder`

### notes_search

Finds notes in shared folders by title (and optionally body text). Results include folder and modification date so notes with the same title can be told apart, plus a short preview. Sorted newest first.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `folder_id` | string |  | Limit to one shared folder (includes its subfolders) |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `query` | string |  | Text to find. Omit to list recent notes. |
| `search_body` | boolean |  | Also search note text (slower; default false) |

**Returns:** `next_cursor`, `notes`

### notes_get

Returns a note's full content as plain text (or Notes HTML). Locked notes return a “locked” error.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `format` | string: `text` \| `html` |  | Default text |
| `max_chars` | integer (100–200000) |  | Truncate content (default 20000) |
| `note_id` | string | yes | note_id from notes_search |

**Returns:** `content`, `note`, `truncated`

### notes_create

Creates a note in a shared folder from plain text or Markdown. The title becomes the note's first line.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `folder_id` | string | yes | Shared folder ID |
| `format` | string: `text` \| `markdown` |  | Body format (default text) |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `text` | string |  | Note body in the selected format |
| `title` | string | yes | Note title |

**Returns:** `note`

### notes_append

Appends plain text or Markdown. To protect formatting, it refuses when the existing note has attachments, tables, lists, checklists, or other formatting the scripting interface cannot preserve. Use idempotency_key so a retry doesn't append twice.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `format` | string: `text` \| `markdown` |  | Body format (default text) |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `note_id` | string | yes | note_id from notes_search |
| `text` | string | yes | Content to append |

**Returns:** `appended`, `note`

### notes_delete

Deletes a note in a shared folder. Notes moves it to Recently Deleted, where the user can recover it for 30 days.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `note_id` | string | yes | note_id |

**Returns:** `deleted`, `recoverable`

### notes_delete_folder

Deletes a shared folder with its subfolders and notes (Notes keeps the notes in Recently Deleted for 30 days). Pass expected_note_count to confirm how many notes will be removed; the call is refused if the count differs.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `expected_note_count` | integer (0–) | yes | Notes you expect in the folder, including subfolders |
| `folder_id` | string | yes | Shared folder ID |

**Returns:** `deleted`, `notes_deleted`

### notes_move

Moves a note to another folder. Both the current and destination folders must be shared. Moving between accounts gives the note a new note_id.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `folder_id` | string | yes | Destination shared folder |
| `note_id` | string | yes | note_id |

**Returns:** `moved`, `note`, `note_id_changed`


## Mail

### mail_list_mailboxes

Lists the Mail mailboxes the user shared, with account names and full paths.

*read*

No inputs.

**Returns:** `mailboxes`

### mail_search_messages

Searches shared mailboxes by sender, subject, and date range. Returns compact results (reference, account, mailbox, sender, subject, date), newest first, without bodies. Use mail_get_message to read one.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `mailbox_ids` | array of string (≤20 items) |  | Shared mailbox ids to search (default: Inbox mailboxes among those shared) |
| `received_after` | string |  | Date or date-time (inclusive) |
| `received_before` | string |  | Date or date-time; a date includes that whole day |
| `sender` | string |  | Text contained in the sender name or address |
| `subject` | string |  | Text contained in the subject |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `messages`, `next_cursor`

### mail_get_message

Returns one message's headers and plain-text body. Checks that the message is currently in a shared mailbox. Does not change its read/unread state.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `max_chars` | integer (200–200000) |  | Truncate the body (default 20000) |
| `ref` | string | yes | Message reference from mail_search_messages |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `message`


## Photos

### photos_list_albums

Lists the photo albums the user shared (or all albums if the whole library is shared).

*read*

No inputs.

**Returns:** `albums`

### photos_search

Finds photos and videos by date, album, media type, favorites, screenshots, or location (if allowed). Returns metadata only, newest first. Use photos_analyze to judge content or quality.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `album_id` | string |  | Limit to one shared album |
| `created_after` | string |  | Date or date-time |
| `created_before` | string |  | Date or date-time; a date includes that day |
| `cursor` | string |  | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `favorites_only` | boolean |  | Only favorites |
| `limit` | integer (1–100) |  | Maximum results to return (default 20). |
| `media_type` | string: `any` \| `photo` \| `video` |  | Default any |
| `near_latitude` | number |  | Latitude for a location filter |
| `near_longitude` | number |  | Longitude |
| `radius_km` | number |  | Radius for the location filter (default 1) |
| `screenshots` | string: `any` \| `only` \| `exclude` |  | Screenshot filter (default any) |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `next_cursor`, `photos`

### photos_get

Returns a photo's metadata and, if include_image is true, the photo as a JPEG. image_size sets the longest edge; a value at or above the photo's dimensions returns full resolution.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `image_size` | integer (64–) |  | Longest edge in pixels (default 1568) |
| `include_image` | boolean |  | Return the photo as a JPEG (default false) |
| `photo_id` | string | yes | photo_id from photos_search |

**Returns:** `photo`

### photos_analyze

Runs Apple Vision on the Mac, live and at full resolution, over the given photos (photo_ids) or every photo in a scope (album and/or date range), with the requests and options you choose: quality (score -1 to 1 and utility flag for receipts/documents/screenshots), labels, faces (capture quality), text (OCR), barcodes, saliency, horizon, animals, humans, document. Optional filters and sorting keep the output small. Takes time on large scopes; progress is reported.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `album_id` | string |  | Or: every photo in this shared album |
| `created_after` | string |  | Date or date-time (with album_id or alone: the whole shared library) |
| `created_before` | string |  | Date or date-time; a date includes that day |
| `label` | string |  | Only return photos with a label containing this text |
| `label_min_confidence` | number |  | Minimum label confidence, 0–1 (default 0.3) |
| `limit` | integer (1–) |  | Results to return after filtering (default 100) |
| `max_labels` | integer (1–) |  | Labels per photo (default 8) |
| `max_quality` | number |  | Only return photos with quality at most this (-1 to 1) |
| `min_faces` | integer (0–) |  | Only return photos with at least this many faces |
| `min_quality` | number |  | Only return photos with quality at least this (-1 to 1) |
| `min_text_height` | number |  | Ignore text smaller than this fraction of image height (0–1) |
| `photo_ids` | array of string |  | Specific photos to use |
| `requests` | array of string: `quality` \| `labels` \| `faces` \| `text` \| `barcodes` \| `saliency` \| `horizon` \| `animals` \| `humans` \| `document` |  | Requests to run (default quality and labels) |
| `sort` | string: `newest` \| `oldest` \| `quality_low` \| `quality_high` |  | Default newest |
| `text_contains` | string |  | Only return photos whose recognized text contains this |
| `text_languages` | array of string |  | Languages for text recognition, e.g. ["en-US", "ko-KR"]; default auto-detect |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |
| `utility` | string: `any` \| `only` \| `exclude` |  | Utility shot filter (default any) |

**Returns:** `analyzed_count`, `failed_count`, `matched_count`, `not_found`, `not_images`, `results`

### photos_find_similar

Groups near-duplicate photos using Apple Vision image fingerprints, computed live on the Mac. Scope with photo_ids (compares every pair in the set) or an album/date range (compares photos taken within time_window_seconds of each other). Distances run 0 (identical) to about 1.4; unrelated photos are rarely under 0.7. Each group lists its photos oldest first, with quality and face scores, favorite status, and dimensions, for you to choose from. Progress is reported.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `album_id` | string |  | Or: every photo in this shared album |
| `created_after` | string |  | Date or date-time (with album_id or alone: the whole shared library) |
| `created_before` | string |  | Date or date-time; a date includes that day |
| `include_distances` | boolean |  | Also return each grouped pair's distance (default false) |
| `include_screenshots` | boolean |  | Include screenshots (default true) |
| `limit` | integer (1–) |  | Groups to return, newest first (default 50) |
| `photo_ids` | array of string |  | Specific photos to use |
| `threshold` | number |  | Group photos closer than this distance (default 0.4; ~0.25 near-identical, ~0.55 same subject) |
| `time_window_seconds` | integer (5–) |  | For album/date scopes, compare photos taken within this many seconds: 5, 10, 15, 20, 25, or 30 (default 10) |
| `time_zone` | string |  | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `analyzed_count`, `failed_count`, `groups`, `not_found`, `not_images`, `total_groups`

### photos_delete

Moves shared photos to Recently Deleted in Photos, where the user can recover them for 30 days. macOS asks the user to confirm each deletion.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `photo_ids` | array of string (≤500 items) | yes | photo_ids to delete |

**Returns:** `deleted_count`, `not_found`

### photos_create_album

Creates an album in Photos. It is shared automatically. Use idempotency_key to avoid duplicates.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `name` | string | yes | Album name |

**Returns:** `album`

### photos_add_to_album

Adds shared photos to a shared album you can edit, in the given order. Photos already in the album are skipped. Use idempotency_key to resume a partial batch.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `album_id` | string | yes | Shared, editable album id |
| `idempotency_key` | string |  | Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped. |
| `photo_ids` | array of string (≤500 items) | yes | photo_ids in order |

**Returns:** `added_count`, `failed_count`, `skipped_count`

### photos_delete_album

Deletes one of the user's own albums. The photos in it stay in the library. macOS may ask the user to confirm.

*write, destructive*

| Input | Type | Req | Description |
|---|---|---|---|
| `album_id` | string | yes | Shared album id |

**Returns:** `deleted`, `photos_kept`

### photos_set_favorite

Sets a shared photo's favorite flag to the explicit value given. Repeating the call has no further effect.

*write*

| Input | Type | Req | Description |
|---|---|---|---|
| `favorite` | boolean | yes | true to favorite, false to unfavorite |
| `photo_id` | string | yes | photo_id |

**Returns:** `changed`, `photo`

### messages_list_conversations

Lists shared iMessage conversations, newest activity first, with names, participant handles, and last message dates when available.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `cursor` | string |   | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `limit` | integer (1–100) |   | Maximum results to return (default 20). |

**Returns:** `conversations`, `next_cursor`

### messages_search

Finds messages in one shared iMessage conversation, newest first. Returns references and metadata without message bodies. Use messages_get to read one.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `after` | string |   | Start date or date-time, inclusive. |
| `before` | string |   | End date or date-time, exclusive for a timestamp. A date includes the whole day. |
| `conversation_id` | string | yes | Shared conversation id from messages_list_conversations. |
| `cursor` | string |   | Opaque cursor from a previous response's next_cursor, to fetch the next page. |
| `from_me` | boolean |   | True for sent messages, false for received messages. Omit for both. |
| `limit` | integer (1–100) |   | Maximum results to return (default 20). |
| `query` | string |   | Optional text contained in the message body. |
| `time_zone` | string |   | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `messages`, `next_cursor`

### messages_get

Returns metadata and the plain-text body of one iMessage in a shared conversation. The result indicates when body text is unavailable.

*read*

| Input | Type | Req | Description |
|---|---|---|---|
| `max_chars` | integer (1–200000) |   | Maximum body characters (default 20000). |
| `ref` | string | yes | Message reference from messages_search. |
| `time_zone` | string |   | IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone. |

**Returns:** `message`
