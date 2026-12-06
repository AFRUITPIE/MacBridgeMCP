# MacBridgeLiveTests

These tests cover the pure parts of the live backends:

- SQL against a generated `chat.db`.
- Apple Music API parsing with canned responses.
- AppleScript compilation and result parsing.
- Vision on generated images.

They must never read or change the user's Calendar, Reminders, Contacts, Music, Notes, Mail, Photos or Messages. Don't call a live backend's methods here.
