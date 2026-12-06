# Security Policy

## Security Model

MacBridgeMCP bridges local macOS personal data (EventKit, Contacts, MusicKit, PhotoKit, Apple Events to Notes/Mail, and read-only SQLite access to Messages) to local MCP clients over stdio.

Key security boundaries:

1. **Local-only stdio & signed XPC:** `macbridge-mcp` speaks MCP over stdio to its parent client and connects to `MacBridgeMCP.app` over a launchd Mach service. Both sides enforce `NSXPCConnection.setCodeSigningRequirement` requiring an Apple-issued Team ID matching the same developer certificate and expected bundle identifiers. Unsigned builds refuse connections.
2. **Default-deny per-resource grants:** Nothing is shared until explicitly enabled in Settings. Writes and destructive deletions are gated behind separate switches. Mail and Messages are strictly read-only. Every tool call re-checks the live grant before touching data.
3. **Parameterized Apple Events & SQLite:** User-supplied arguments are passed to compiled AppleScript handlers as `NSAppleEventDescriptor` parameters (never concatenated into script source). Messages queries use `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW` with bound SQLite parameters and a non-instantiating typedstream byte parser.
4. **Local idempotency cache:** Outcomes of idempotent write calls (`idempotency_key`) are stored locally for 24 hours in `~/Library/Application Support/MacBridgeMCP/idempotency.json` with `0600` file permissions (`0700` directory). No personal data is written to system logs (`os.Logger`).

## Reporting a Vulnerability

If you discover a security or privacy issue (such as a grant bypass, cross-account data leak, XPC verification flaw, or injection vector), please report it privately via GitHub Security Advisories rather than opening a public issue.
