# Changelog

All notable changes to `cyaim_im` for Godot are recorded here. The version number is shared across all
six Cyaim IM client SDKs: one number identifies a *contract*, not a platform.

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning: [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html).

## [0.9.0] — unreleased

Implements client contract **1.1**.

### Added

- First version of the Godot SDK: connection with full-jitter reconnect, heartbeat, token refresh on the
  open socket and on reconnect, the request pipeline with timeouts and cancellation, error classification,
  and server events.
- Cursors and gap repair: `ImClientOptions.cursor_store` (required), `ImCursorStore`, `ImFileCursorStore`,
  `ImMemoryCursorStore`, `ImClient.commit()`, and `ImClient.conversation_needs_reload`. Missing messages are
  fetched while connected, after a reconnect and after a restart.
- Every endpoint as a method on `ImClient.msg`, `conv`, `user`, `friend`, `group`, `media`, `push`,
  `moderation`, `desk`, `room`, `keys`, `diag` and `conn`; `ImModels` and `ImEnums`; a subscription for every
  server event; streamed replies, room and customer service events; push tokens and `logout()`; device logs.
- `example/`, a chat between two users.
