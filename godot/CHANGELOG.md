# Changelog

## [0.9.0] - Unreleased

### Added

- First version of the Godot SDK: connection with full-jitter reconnect, heartbeat, token refresh on the
  open socket and on reconnect, the request pipeline with timeouts and cancellation, error classification,
  and server events. Typed endpoint methods are not included yet.
- Cursors and gap repair: `ImClientOptions.cursor_store` (required), `ImCursorStore`, `ImFileCursorStore`,
  `ImMemoryCursorStore`, `ImClient.commit()`, and `ImClient.conversation_needs_reload`. Missing messages are
  fetched while connected, after a reconnect and after a restart.
