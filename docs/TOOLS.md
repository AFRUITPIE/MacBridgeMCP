# MacBridgeMCP tools

Generated from the code by `DocsTests`. Don't edit by hand.

## Apple Music

| Tool | Access | Description |
| --- | --- | --- |
| `music_add_to_library` | changes | Adds Apple Music catalog songs, albums or playlists to the user's library. Needs an Apple Music subscription and Sync Library. Returns an outcome per item. |
| `music_add_to_playlist` | changes | Appends songs to the end of a library playlist, in the given order. Apple Music only allows this for playlists the user created. Pass idempotency_key to avoid duplicates on retry. |
| `music_create_playlist` | changes | Creates a library playlist, optionally with tracks in the given order. Pass idempotency_key so a retry doesn't create a second playlist or duplicate tracks. |
| `music_get_item` | read | Returns details for one song, album (with its tracks), artist (with albums and top songs) or playlist from the library or catalog. |
| `music_list_playlist_tracks` | read | Lists a playlist's tracks in order (paginated). Accepts library playlist ids from music_search and catalog playlist ids (starting with “pl.”). |
| `music_search` | read | Searches the user's music library or the Apple Music catalog. Results include artist, album and id so different recordings can be told apart. |

## Calendar

| Tool | Access | Description |
| --- | --- | --- |
| `calendar_create_event` | changes | Creates an event in a shared, writable calendar. Supports all-day events, time zones, alerts and simple recurrence. Pass idempotency_key so a retry can't create a duplicate. |
| `calendar_delete_event` | changes (destructive) | Deletes an event. For recurring events, “scope” is required: this_occurrence, this_and_future, or all_occurrences. Confirm with the user before deleting. |
| `calendar_find_free_time` | read | Finds free slots across shared calendars within working hours. Event titles are never returned. Events marked free, canceled or declined don't block time. |
| `calendar_get_event` | read | Returns full details of one event occurrence: notes, attendees, recurrence and alerts. Pass occurrence_id or event_id. |
| `calendar_list_calendars` | read | Lists the calendars the user shared, with account names to tell apart calendars with the same name and whether each accepts changes. |
| `calendar_search_events` | read | Finds event occurrences in shared calendars within a date range (at most 366 days). Recurring events appear once per occurrence. Returns compact results; use calendar_get_event for notes, attendees and alerts. |
| `calendar_update_event` | changes | Changes fields of an event. For recurring events, “scope” is required. Moving to another calendar requires both calendars to be shared and writable. Pass null to clear location, notes or url. |

## Contacts

| Tool | Access | Description |
| --- | --- | --- |
| `contacts_create` | changes | Creates a contact in a shared account. Pass idempotency_key so a retry can't create a duplicate. |
| `contacts_delete` | delete | Permanently deletes a contact from a shared account. It can't be recovered from MacBridgeMCP. Confirm with the user first. |
| `contacts_get` | read | Returns all supported fields of one contact. Each phone, email, URL and address has an id for targeted edits with contacts_update. |
| `contacts_list_group_members` | read | Lists the contacts in a group (compact form, paginated). |
| `contacts_list_groups` | read | Lists contact groups in shared accounts. |
| `contacts_search` | read | Finds contacts in shared accounts by name, organization, email or phone. Returns compact matches (name, organization, one email, one phone, city, account) so people with the same name can be told apart. Use contacts_get for all fields. |
| `contacts_update` | changes | Makes targeted edits to a contact. Name fields replace only that field (null clears). add_* appends entries and keeps existing ones, such as adding a work phone without touching the mobile. update_* and remove_* use entry ids from contacts_get. |

## MacBridge

| Tool | Access | Description |
| --- | --- | --- |
| `macbridge_status` | read | Reports which Apple integrations the user shared through MacBridgeMCP, whether each allows changes and deleting, and problems the user can fix. Call this if a tool you expect is missing or failing. |

## Mail

| Tool | Access | Description |
| --- | --- | --- |
| `mail_get_message` | read | Returns one message's headers and plain-text body. Checks that the message is still in a shared mailbox. Doesn't change its read/unread state. |
| `mail_list_mailboxes` | read | Lists the Mail mailboxes the user shared, with account names and full paths. |
| `mail_search_messages` | read | Searches shared mailboxes by sender, subject and date range. Returns compact results (reference, account, mailbox, sender, subject, date), newest first, without bodies. Use mail_get_message to read one. |

## Messages

| Tool | Access | Description |
| --- | --- | --- |
| `messages_get` | read | Returns the metadata and plain text of one iMessage in a shared conversation. The result says when the text isn't available. |
| `messages_list_conversations` | read | Lists shared iMessage conversations, newest activity first, with names, participant handles and last message dates. |
| `messages_search` | read | Finds messages in one shared iMessage conversation, newest first. Returns references and metadata without message text. Use messages_get to read one. |

## Notes

| Tool | Access | Description |
| --- | --- | --- |
| `notes_append` | changes | Appends plain text or Markdown to a note. To protect formatting, it refuses when the note has attachments, tables, lists, checklists or other formatting the scripting interface can't preserve. Pass idempotency_key so a retry doesn't append twice. |
| `notes_create` | changes | Creates a note in a shared folder from plain text or Markdown. The title becomes the note's first line. |
| `notes_create_folder` | changes | Creates a folder inside a shared folder, or at the top level of an account whose folders are all shared. Pass parent_folder_id or account_name. |
| `notes_delete` | delete | Deletes a note in a shared folder. Notes moves it to Recently Deleted, where the user can recover it for 30 days. |
| `notes_delete_folder` | delete | Deletes a shared folder with its subfolders and notes (Notes keeps the notes in Recently Deleted for 30 days). Confirm with the user, and pass expected_note_count so the call is refused if the folder changed. |
| `notes_get` | read | Returns a note's content as plain text (or Notes HTML). Locked notes return a “locked” error. |
| `notes_list_folders` | read | Lists shared Notes folders with their account and full path, so folders with the same name can be told apart. |
| `notes_move` | changes | Moves a note to another folder. Both folders must be shared. Moving between accounts gives the note a new note_id. |
| `notes_search` | read | Finds notes in shared folders by title (and optionally text). Results include the folder and modification date so notes with the same title can be told apart, plus a short preview. Newest first. |

## Photos

| Tool | Access | Description |
| --- | --- | --- |
| `photos_add_to_album` | changes | Adds shared photos to a shared album the user owns, in the given order. Photos already in the album are skipped. Pass idempotency_key to resume a partial batch. |
| `photos_analyze` | read | Runs Apple Vision on the Mac, live and at full resolution, over the given photos (photo_ids) or every photo in a scope (album and/or date range): quality (score -1 to 1 and a utility flag for receipts, documents and screenshots), labels, faces, text (OCR), barcodes, saliency, horizon, animals, humans and documents. Filters and sorting keep the output small. Large scopes take time; progress is reported. |
| `photos_create_album` | changes | Creates an album in Photos and shares it with MacBridgeMCP. Pass idempotency_key to avoid duplicates. |
| `photos_delete` | delete | Moves shared photos to Recently Deleted in Photos, where the user can recover them for 30 days. macOS asks the user to confirm. |
| `photos_delete_album` | delete | Deletes one of the user's own albums. The photos in it stay in the library. macOS may ask the user to confirm. |
| `photos_find_similar` | read | Groups near-duplicate photos using Apple Vision image fingerprints, computed live on the Mac. Scope with photo_ids (compares every pair) or an album/date range (compares photos taken within time_window_seconds of each other). Distances run from 0 (identical) to about 1.4; unrelated photos are rarely under 0.7. Each group lists its photos oldest first with quality and face scores, favorite status and dimensions. Progress is reported. |
| `photos_get` | read | Returns a photo's metadata and, if include_image is true, the photo as a JPEG. image_size sets the longest edge; a value at or above the photo's dimensions returns full resolution. |
| `photos_list_albums` | read | Lists the photo albums the user shared (or every album if the whole library is shared), and whether each accepts changes. |
| `photos_search` | read | Finds photos and videos by date, album, media type, favorites, screenshots or location (if allowed). Returns metadata only, newest first. Use photos_analyze to judge content or quality. |
| `photos_set_favorite` | changes | Sets a shared photo's favorite flag to the value given. Repeating the call has no further effect. |

## Reminders

| Tool | Access | Description |
| --- | --- | --- |
| `reminders_create` | changes | Adds one or more reminders to one shared list. Returns an outcome per item. With idempotency_key, a retry skips items that already succeeded. |
| `reminders_create_list` | changes | Creates a reminder list and shares it with MacBridgeMCP. By default it's created in the same account as the user's default list. |
| `reminders_delete` | changes (destructive) | Deletes a reminder from a shared list. Confirm with the user first. |
| `reminders_delete_list` | delete | Permanently deletes a shared reminder list and every reminder in it; it can't be recovered. Confirm with the user first, and pass expected_reminder_count so the call is refused if the list changed. |
| `reminders_get` | read | Returns full details of one reminder, including notes. |
| `reminders_list_lists` | read | Lists the reminder lists the user shared, with account names and whether each accepts changes. |
| `reminders_search` | read | Finds reminders in shared lists. Filter by status, overdue, undated, due range or text. Returns compact results sorted by due date; use reminders_get for notes. |
| `reminders_set_completed` | changes | Sets a reminder's completion to the value given. Repeating the call has no further effect. Completing a repeating reminder advances it to its next occurrence. |
| `reminders_update` | changes | Changes fields of a reminder. Pass due_date: null to remove the due date. Moving to another list requires both lists to be shared and writable. Use reminders_set_completed to complete. |
