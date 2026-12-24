# Changelog

All notable changes to `com.cyaim.im` are recorded here. This project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html): the wire protocol version is separate
and is negotiated with `v=1` in the handshake. The version number is in lockstep across all five
Cyaim client SDKs, so "we're on 0.9.0" answers "which endpoints do you have" without anyone having
to ask which platform.

## [Unreleased]

### Added (2026-12-24)

- `ImErrorCode` names the customer-service codes `2500`–`2511`. No socket call returns one; they come from
  the HTTP surfaces around it.

### Changed (2026-12-20, contract 1.1)

`ImSdk.contractVersion` is now `"1.1"` (CONTRACT §11.1): all five SDKs implement delivery rules A–E,
so the number moves for all five at once. The server does not check it — the handshake's `cv` is the
package version — so 1.0 and 1.1 clients run side by side, and a stored cursor snapshot loads
unchanged. What an integrator can see, in one place (this is the only entry for them in this file):

- **Within one process a reconnect no longer redelivers what was handed over but not committed**;
  a cold start still does. An app that relied on a reconnect to replay what it dropped has to stop
  committing what it has not stored.
- **A failed gap repair is retried on the same connection** with backoff (1 s, doubling to 30 s,
  ±20 %), instead of waiting for the next reconnect.
- **A process whose cursor store could not be read** (`load` threw or returned corrupt data) keeps
  cursors in memory only for the rest of the session: it adopts nothing and writes nothing.
- **A store whose `load` never returns holds connecting and delivery until it does** — the SDK puts
  no deadline on your store, so give your own store a timeout.
- **One client per store at a time** (CONTRACT §5.3, also in the README): before switching clients, finish `await LogoutAsync()` or `Disconnect()` (it makes the last write) on the old one, and do not call `Commit` on it after that.
- `ImErrorCode.AppSuspended` (`2101`) and `ImErrorCode.AppDeleted` (`2102`) are named; the check for codes that hold a repair uses the names.
- What the rules are, for Unity, which had no entry for them: **A** on every reconnect `DeliveredSeqOf` resets to `max(committed, what this process received without a gap)` for every conversation and the repair range is computed from it; **B** a conversation first seen live (a pushed message or your own send's acknowledgement) is adopted at `seq − 1` and written before the message is handed over; **C** a `conn.sync` run moves `conversationCursor` only when every repair it started settled (held codes `1100`–`1102`, `1201`, `2101`, `2102` neither settle nor retry); **D** the same-connection retry above, dropped when the socket leaves `Open` and on `Disconnect` / `LogoutAsync` / `Dispose`; **E** `Commit` never carries the stored cursor over a hole — a commit above it is held and lands when the hole is repaired.
- **Two new events on `ImClient`:** `CursorStoreSaveFailed` (`ImCursorStoreException`) on every failed cursor write — the snapshot stays pending and is written again on a timer (`CursorFlushInterval`, 1 s when zero, doubling to 30 s) — and `GapRepairStillFailing` (`ImGapRepairFailure`) once per repair retry that has backed off to 30 s.
- A session whose store could not be read no longer moves `conversationCursor` in memory either; the next run in that process lists the same conversations again.
- `Dispose()` is documented as main-thread only: its last cursor write runs on the calling thread, and from another thread it could overlap one the dispatcher is making.
- Tests: `RepairOutcomesTests.A_repair_queued_behind_one_on_a_dying_socket_arms_no_retry` (the only case that fails if the retry is armed without the same-connection, still-`Open` check) and `CursorStoreTests.A_store_that_cannot_be_read_does_not_move_the_conversation_cursor_in_memory_either`.

### Added

- **Single-chat ids (2026-10-29)**: `ImConversationIds.SingleConversationId(a, b)` gives the id the
  server gives the single chat between two users, as TypeScript's `singleConversationId` builds it,
  so a conversation can be addressed before you hold a message from it. `"s_" + enc(A) + "_" +
  enc(B)`: the two raw user ids in UTF-16 ordinal order (`string.CompareOrdinal`), each with `~`
  written `~0` and `_` written `~1`, so every id names exactly one pair. Ids of users with neither
  `_` nor `~` are unchanged (`s_alice_bob`); `u_alice` with `u_bob` is `s_u~1alice_u~1bob`. Which
  end comes first does not matter. A null end throws `ArgumentNullException`; an empty end is not
  refused — the id it builds does not parse, and the server answers `1001`. There is deliberately no
  parser: nothing in the SDK needs to read an id back. The server changed the grammar in the same
  release, and with no translation: before it the two ids were joined with a bare `_`, so `a` +
  `a_b` and `a_a` + `b` shared `s_a_a_b`; an id joined that way by hand from users with `_` in their
  ids is now malformed. `SingleChatIdTests`, 4 cases: both orders of every build vector of the shared
  `single-chat-id-vectors.json`, every pair its parse vectors name, no built id among the refused
  ones, and the vectors easiest to get wrong still in the file. `DeskTests`' desk conversation
  fixture is now spelled the new way (`s_desk_v~101hh`); it is passed through, so no assertion
  changed. README: a "Single-chat ids" section and a row in "API at a glance". Run in im-cloud's
  `IM.Tests.UnitySdk` (no Unity Editor): 325 tests, 325 succeeded.
- **Desk notices (1801–1807)**: `ImDeskNotification.Read(message)` reads them out of an ordinary
  `ImMessage`, as TypeScript's `readDeskNotification` does, into the abstract `ImDeskNotification`
  (`SessionId`, `CustomerId`, `Skill`, `AgentId`, and `Code`) and its seven sealed subclasses —
  `ImDeskQueuedNotification`, `…Assigned…`, `…Transferred…` with `FromAgentId`, `…Closed…` with
  `Resolution` / `Reason`, `…Requeued…` with `PreviousAgentId`, `…Abandoned…` with `WaitedSeconds`,
  `…RatingRequested…` with `WindowHours` / `AskResolved` / `StarTags`. Null unless `ContentType` is
  `ImMessageContentType.Notification` **and** the content is an object whose `code` is 1801–1807 —
  the same seven numbers are account error codes elsewhere. Never throws: an id of the wrong kind
  reads as `""` (a number or bool as its literal), a string member as null (stricter than
  `JsonValue.AsString`, which would turn a number into text — TypeScript does not), a count as 0,
  `AskResolved` is true only for the JSON `true`, a `starTags` entry that is not a string is skipped
  (stricter than `AsStringList`), and an empty `agentId` is none. `code`, `waitedSeconds` and
  `windowHours` are read from a JSON number or a string holding one (`"903"`, `" 903 "`, `"9.03e2"`).
  Where TypeScript keeps a fraction, this does not: a code that is not a whole number is no notice
  (in TypeScript `1801.5` falls through to the 1807 branch), and a fractional count is cut off, since
  both counts are `long`. Member names match without regard to case, as everywhere in `JsonValue`
  (TypeScript's do not); a numeric id keeps every digit (TypeScript's has already lost precision).
- **`ImDeskNotificationCode`** (1801–1807) and **`ImDeskContextKeys`** (the nine context keys of
  `ImDeskRequest.Context`), with TypeScript's names and values. `ImClient.OnDeskEvent` and
  `ImDeskRequest.Context` now point at them.
- `DeskTests`, 8 more cases (23 in the class): every code with the extras it carries; a typed
  resolution and a bare close; quoted counts, a quoted code and whole numbers in other spellings,
  fractions cut off; members of the wrong kind read as defaults; a chat message, a notification with
  no code, content that is not an object and null all answer null; 1800 / 1808 / 1500 and non-whole
  codes refused; a notice decoded off the wire, read through a `switch`, and PascalCase member names;
  and the constants held to `typescript/src/desk.ts` / `protocol.ts` name for name.
- README: a "Desk notices (1801–1807) and the context keys" section replaces "this SDK has no reader
  yet".
- Run locally (Windows, no Unity): `Runtime/` compiled against the UnityEngine shim
  (`IM.Tests.UnitySdkCompile`, 0 warnings) and the suite run by `IM.Tests.UnitySdk`, 321 passed, 0
  failed. Not run in the Unity Editor or on a device, and the README snippets are not compiled.

- **The key directory — the seven `keys.*` endpoints of T4 (end-to-end encryption)** on the new
  `im.Keys`: `PublishAsync`, `UploadAsync`, `RemainingAsync`, `ClaimAsync` (also `(userId, deviceId)`),
  `DevicesAsync`, `RevokeAsync` (also `(deviceId)`), `SafetyNumberAsync` (also `(peerUserId)`), with
  `ImPublishKeysRequest`, `ImSignedPreKey`, `ImOneTimePreKey`, `ImUploadOneTimeKeysRequest`,
  `ImRemainingKeysRequest`, `ImClaimBundleRequest`, `ImDeviceKeysRequest`, `ImRevokeDeviceRequest`,
  `ImSafetyNumberRequest`, `ImPreKeyBundle` and `ImDeviceKeyInfo`. **The SDK performs no cryptography**:
  keys and signatures are opaque standard-base64 strings passed through unchanged. `ImPublishKeysRequest`
  has no device id or platform (the server takes both from the connection); the nested `signedPreKey` /
  `oneTimePreKeys[]` / `keys[]` names are written in the exact camelCase the binder requires, and a null
  member there is refused before sending (it would be `1000` for the whole call). `RemainingAsync()` and
  `DevicesAsync()` send `{}` (this device / yourself); `RemainingAsync` reads the bare number,
  `DevicesAsync` the bare array, `SafetyNumberAsync` the bare string. `ClaimAsync` consumes a one-time
  prekey and is documented as non-idempotent; an empty pool decodes as `OneTimePreKey == null`. No
  `e2ee.enabled` gate, no event decoder: the server has neither.
- **The `Verbose` frame trace leaves `keys.*` bodies out** (requests and their replies): the id and
  target are traced, the key material is not. Every other frame is traced verbatim as before.
- `KeysTests` (17): every call's whole frame by JSON kind with the nested names exact; replies with every
  member decoded; request bodies and reply fixtures held to `endpoint-inventory.json` `payloadTypes`
  (`PublishKeysRequest` less the two connection-owned members); the empty-pool claim; a claim sent
  exactly once whether refused (`1005`, `1002`) or unanswered (`1004`); the `1001` / `1008` / `1202` /
  `1002` refusals as ordinary `ImException`s with the server's words; argument checks before sending;
  key material unchanged on the wire and absent from both logs even at `Verbose`. Rows for every new
  method and overload in `WireSampleRecorderTests` (`keys.` joins `TypedFamilies`;
  `PublishKeysRequest.deviceId` / `.platform` are declared omitted with the reason);
  `wire-samples/unity.json` re-recorded (additions only).
- README: a "Key directory (end-to-end encryption)" section, the `im.Keys` row and the tally (all 107);
  the `InvokeAsync` example (README and `ImClient`) now names an illustrative future endpoint.
- Docs fix: `msg.cancelScheduled` (`ImMsgApi`, `ImScheduleIdRequest`, README) said `1006` meant "already
  being sent". It means nothing is left to cancel — in flight, already cancelled, or already sent / failed —
  and only the server's message tells which; for a sent one the remedy is `msg.recall`.

- **Scheduled messages — `msg.schedule` / `msg.scheduled` / `msg.cancelScheduled` (T4)** on `im.Msg`:
  `ScheduleAsync`, `ScheduledAsync`, `CancelScheduledAsync` (also `(scheduleId)`), with
  `ImScheduleRequest` (the server's flat `ScheduleRequest`: addressed by `ImRecipient`, `SendAt` in unix
  ms, `ContentType` and `ConversationType` as integers, quote and thread ids as decimal strings, no
  `Options` and no `SendTime`; a null `ClientMsgId` is left to the server, which uses `sch-<scheduleId>`),
  `ImScheduleIdRequest` and `ImScheduledMessage`. The reply has no state field; `IsPending` / `IsSent` /
  `IsCancelled` / `IsFailed` read it off `MessageId` and `Error` (`CancelledBySender`), and a cancelled
  schedule stays listed for about 48 hours. `msg.scheduled` reuses `ImPageRequest`. Scheduling moves no
  cursor; the fired message is an ordinary `evt.message`, so nothing new is decoded.
- **Conversation folders — `conv.folders` / `conv.upsertFolder` / `conv.deleteFolder` (T4)** on `im.Conv`:
  `FoldersAsync` (a plain list), `UpsertFolderAsync`, `DeleteFolderAsync` (also `(folderId)`), with
  `ImUpsertFolderRequest` (a replace: every member written, `Types` as integers), `ImFolderIdRequest` and
  `ImConversationFolder` (`Types` null means every kind).
- **`msg.translate` (T4)** on `im.Msg`: `TranslateAsync` with `ImTranslateRequest` (message ids as strings;
  `ConversationId` and `TargetLanguage` checked before sending, as the server's type requires both),
  `ImTranslationResult` and `ImTranslatedMessage` (ids read past 2^53, per-item `Error`). `1203` (no
  provider) and `1204` (plan lacks the add-on) reach the caller as an ordinary `ImException` with the
  code and the server's message, also from an envelope with no `data`.
- `ScheduleTests` (19): every call's whole frame by JSON kind, replies with every member decoded, request
  bodies and reply fixtures held to `endpoint-inventory.json` `payloadTypes`, refusals by code, argument
  checks before sending, the four schedule states, the fired message arriving as an ordinary one, and the
  1203 / 1204 path. Rows for every new method and overload in `WireSampleRecorderTests`;
  `wire-samples/unity.json` re-recorded (additions only). The README has sections for scheduled
  messages, folders and translation; the `InvokeAsync` example now uses `keys.remaining`.

- **Streaming replies — the four `msg.stream*` endpoints of T4** on `im.Msg`: `StreamBeginAsync`,
  `StreamAppendAsync` (also `(streamId, delta)`), `StreamCompleteAsync`, `StreamAbortAsync`, with
  `ImBeginStreamRequest` (addressed by `ImRecipient`; a null `ClientMsgId` is generated and written back
  onto the request; `ContentType` as its integer), `ImStreamAppendRequest`, `ImCompleteStreamRequest`,
  `ImStreamAbortRequest` and `ImStreamHandle`. `ImMessageOptions` / `ImPushConfig` write the server's
  nested `MessageOptions` and `PushConfig` in their exact camelCase, sending only what is set.
  `StreamCompleteAsync` returns the stored message's `ImSendResult` and, unlike `SendAsync`, moves no
  cursor: the message is echoed to the producer's own connection and must still reach
  `MessageReceived`. `ImStreamWriter` is an optional handle over the four calls.
- **`im.OnStreamEvent`** decodes `evt.stream` into `ImStreamEvent` (`Phase`: begin / delta / completed /
  aborted; the message id read quoted or bare). **`ImStreamAssembler`** joins pieces by index, ignores
  duplicates, counts holes and mid-stream joins without repairing them, and fills a piece that arrives
  after the terminal frame into the remembered finished stream. Frames never reach `MessageReceived`,
  a cursor or `msg.sync`; the completed message does, gap repair included — `StreamTests` proves both,
  with the terminal frame before and after the message. The stream rows are in
  `wire-samples/unity.json`.
- **`im.Room` — the seven `room.*` endpoints of T4**: `JoinAsync`, `QuitAsync`, `SendAsync`,
  `OnlineCountAsync`, `MemberListAsync`, `MuteAsync`, `KickAsync`, with `ImRoomIdRequest`,
  `ImRoomCursorRequest`, `ImRoomSendRequest` + `ImRoomMessage` (the members of `SendMessageRequest` a
  room reads, written in the exact camelCase the socket binder requires inside `message`),
  `ImRoomMuteRequest`, `ImRoomKickRequest`, `ImChatRoom` and `ImRoomJoinResult`. `JoinAsync`,
  `QuitAsync` and `OnlineCountAsync` also take a bare room id. `SendAsync` generates a missing
  `ClientMsgId` and stamps `SendTime` as `msg.send` does, but does not go through it: the result's
  `Seq` is always 0 and touches no cursor. `OnlineCountAsync` reads the bare number;
  `MemberListAsync` returns an `ImPage<string>` sample. `ImRoomMuteRequest` takes room, user and
  `untilMs` in its only constructor, because a null user is the whole room and a null `untilMs` lifts
  the mute; `ImRoomMuteRequest.Unmute` names that half.
- **`im.OnRoomEvent`** decodes `room.muted` / `room.kicked` / `room.destroyed` out of `evt.system` into
  `ImRoomEvent`, as a second reader beside the device-log request; an unknown `room.*` name is
  delivered with its raw `Body`.
- **Room messages and gap repair, now under test.** A room message is an `ImMessage` with `Seq` 0 on
  `MessageReceived`. The SDK already delivered seq 0 straight through; `RoomTests` now proves it asks
  `msg.sync` for nothing, is not held behind another conversation's repair, moves no cursor, and that
  committing it leaves `r_<roomId>` out of the next `conn.sync`. The room rows are in
  `wire-samples/unity.json`.
- **`im.Desk` — the nine `desk.*` endpoints of T4**, typed as TypeScript has typed them since
  2026-09-07: `RequestAsync`, `AcceptAsync`, `TransferAsync`, `CloseAsync`, `StatusAsync`,
  `QueueAsync`, `RateAsync`, `CannedAsync`, `SuggestAsync`, with their request and payload types
  (`ImDeskSession`, `ImDeskQueueView`, `ImDeskCannedReply`, …), `ImAgentStatus` /
  `ImDeskSessionState` as integer enums and `ImDeskEndReason` / `ImDeskDisposition` /
  `ImDeskCannedReplyScope` / `ImDeskSessionChange` as string constants. `ImDeskTransferRequest` is
  built through `Agent` / `Skill` / `Queue`, so exactly one target goes out, and
  `ImDeskStatusRequest` takes its status in its only constructor, because an unset status would be
  `Offline` (0), which the server accepts: a heartbeat that forgot it would sign the agent out. `im.OnDeskEvent`
  decodes `evt.desk`. The wire-sample recorder now covers every tier this SDK types, so the desk
  bodies are in `wire-samples/unity.json`.
- **Thread replies.** `ImSendRequest.ThreadRootId` (`long?`) sends a message as a reply into the
  thread rooted at that message id — the same value `ImMessage.ThreadRootId` reads back. It goes on
  the wire as the decimal string of the id, like `QuoteMessageId`, because the server's member is a
  `string?`. Until now this SDK could read a thread reply but not send one; the other four client
  SDKs could.
- `ImSendRequest.ConversationType` (`ImConversationType?`) declares the kind of conversation the
  recipient names. It is an assertion, not addressing: the server refuses the send when it
  disagrees with the address. Both members are left off the wire when null.
- `wire-samples/unity.json` now declares only `RecallMessageRequest.asAdmin` omitted, the same as
  every other client SDK; the platform's `SdkWireSampleBindingTests` holds that parity.

### Changed on the server (2026-09-21)

- `moderation.report` `messageId` and `msg.translate` `messageIds` are strings on the server now
  (they were `long` / `List<long>`, which refused the quoted ids SDKs send). The typed calls send
  strings; a raw `invoke` that sends either as a JSON number is now refused with `status 1` /
  `code 1000`. On `moderation.report`, absent, blank or `"0"` reports the account and any other
  unreadable id is refused with 1001.
- Nested request objects (`options`, `pushConfig`, `setting`, group updates) bind as the SDKs send
  them since the same day; until then every nested option was dropped. Two of them are authority,
  decided by the credential: from a client, a `msg.send` whose `options.pushConfig` has a non-empty
  `title` or `body` is refused with 1103, and so is an image, voice, video or file message with
  `persistent: false` or `onlineOnly: true` while the app moderates content. See CONTRACT.md §2.
- Since 2026-09-25 both refusals also apply when a client opens a stream (`msg.streamBegin`, through
  `InvokeAsync`), with the same 1103 and wording, instead of only when it commits; and the README's
  "Offline push" section now says it where push is wired.

### Fixed

- **This assembly did not compile.** Two deprecated overloads on `ImClient` — `RecallAsync` and
  `ReactAsync` — assigned a `long` to `MessageId`, which is a `string` on both request types. A
  plain type error on a published API surface, unnoticed because Unity is the one client SDK with no
  build in CI: there is no Unity licence on the runners and no headless compiler in the box, so a
  whole assembly sat broken for as long as nobody opened it in an editor. Fixed, and
  `IM.Tests.UnitySdkCompile` now compiles `Runtime/` against a hand-written UnityEngine shim as part
  of the server solution, so it cannot happen again.
- **Every send that quoted a message failed.** `ImSendRequest.QuoteMessageId` went on the wire as
  a JSON number, while the server declares `quoteMessageId` a `string?` and the gateway's socket
  binder refuses a number for a string member: the call answered `1000 InternalError` before the
  endpoint ran. It is now written as the decimal string of the id; the property stays a `long?`,
  so an `ImMessage.MessageId` still goes in unconverted. The suite's request assertions now read
  through kind-strict helpers (`WireString` / `WireLong` / `WireInt` / `WireBool` /
  `WireStrings`), because `JsonValue.AsString()` returns the same digits for `7` and `"7"` — which
  is how the existing tests could not have seen this. All 73 typed endpoints' request members were
  audited against the server's C# types; this was the only one of the wrong kind.

### Added

- **Tier T3 typed — all twenty endpoints.** `im.Msg.PinAsync` / `UnpinAsync` / `PinsAsync` /
  `FavouriteAsync` / `UnfavouriteAsync` / `FavouritesAsync` / `BurnAsync` / `SearchAsync` /
  `ReceiptDetailAsync`, `im.Conv.MarkUnreadAsync`, `im.User.SetStatusAsync`,
  `im.Friend.SetRemarkAsync`, and `im.Group.TransferAsync` / `ApplicationListAsync` /
  `HandleApplicationAsync` / `SetRoleAsync` / `MuteAsync` / `MuteMemberAsync` /
  `SetNicknameAsync` / `AnnouncementAsync`. With T0–T2 that is 73 of the server's 107 endpoints;
  the 34 of T4 stay on `InvokeAsync`. New request types carry the server DTO names
  (`ImConversationMessageRequest`, `ImPageRequest`, `ImSearchMessagesRequest`,
  `ImReceiptDetailRequest`, `ImMarkUnreadRequest`, `ImSetStatusRequest`, `ImSetRemarkRequest`,
  `ImTransferOwnerRequest`, `ImHandleApplicationRequest`, `ImSetRoleRequest`,
  `ImMuteGroupRequest`, `ImMuteMemberRequest`, `ImSetGroupNicknameRequest`,
  `ImAnnouncementRequest`), and three new payloads decode the answers (`ImPinnedMessage`,
  `ImMessageReceipt`, `ImGroupApplication`). Three places refuse input before it is sent, because
  the server would accept it and do the wrong thing: a message id that is not the digits of a
  positive integer (`msg.unpin` and `msg.unfavourite` answer success for one), a
  `HandleApplicationAsync` with `Accept` left null (the server reads that as a rejection, and it
  cannot be undone), and a `SetRoleAsync` with any role but `Member` or `Admin` (the server stores
  any other integer, and `0` or `4` are privilege bugs). A `SearchAsync` with a blank keyword
  throws too: the server refuses it, but only after its rate limiter has charged the call to the
  user's per-minute search budget. Message ids leave as strings, which the
  server's socket binder requires for these endpoints; the ids in the answers are read back into
  `long` without passing through a double, like every other message id in this SDK.
- **`LogStore` and the device log (ADR-003).** `im.Diag`, an `IImLogStore` option with
  `ImLogStore.InMemory()` as its default and `ImLogStore.File(path)` for when the studio has decided
  where its players' runtime detail may be written. `im.Log` takes the game's own lines. Every
  answer carries `CoveredFromMs` and `Volatile` so a support engineer knows whether they are reading
  three minutes or three weeks.
- **`im.Moderation.ReportAsync`** — `moderation.report`, the half of app-store review that
  `im.Friend.BlockAsync` does not cover. Reviewers treat blocking an abusive user and reporting
  objectionable content as two separate mandatory items, so a game that shipped only the first
  failed the same submission twice. There is no member for the reporter and there must not be: the
  reporter is the socket, which is what makes a report unforgeable. The answer is a receipt rather
  than the stored row — who handled it and what they decided belong to the tenant's console.
- **`im.Push.ClickedAsync`** — `push.clicked`, the tap that closes the delivery funnel. APNs and
  FCM report no delivery at all, so on most deployments the tap is the only evidence a notification
  ever arrived. It is best-effort statistics: a failure is logged rather than raised and is never
  retried, because the call site is a tap handler where nothing awaits the returned task, and
  throwing there would turn a missing metric into an unobserved exception in a player build.
- **`ImErrorCode.PushDeliveryNotFound`** (`2401`) — the delivery row aged out after seven days, or
  the notification did not come from this platform. Named so it can be recognised in a log rather
  than looked up.

## [0.9.0] — 2026-08-22

The first release intended for publication. It is `0.9.0` and not `1.0.0` on purpose: `1.0.0` is
reserved for tiers T0 and T1 complete on **all five** SDKs, and the number a customer reads has to
be a promise the whole product keeps rather than one this platform keeps alone. The `1.0.0` in
earlier manifests was never published.

### Fixed

- **Cold start no longer loses every message that arrived while the app was closed.** This is the
  headline of the release and it was a silent, unlogged, unrecoverable data loss. The client kept
  its per-conversation position in memory only; on the next launch it reported nothing in
  `conn.sync`'s `convSeqs`, the server can only compute a gap for a conversation the client told it
  about, so it reported none — and the client then took the server's `maxSeq` as its own position.
  Everything in between was behind the cursor, never requested, and never delivered. See
  `sdk/CONTRACT.md` §5 and the `CursorStoreTests` suite.
- **`conn.sync` now pages.** It returns at most 200 conversations at a time; a user with more than
  that previously had gaps repaired only for the first page.
- **`conversationCursor` now advances only when a resume run completes.** The list is sorted by
  `updatedAt` descending, so taking page one's maximum and stopping pushed the cursor past every
  conversation on the pages that were never read — and the server filters on `updatedAt > cursor`,
  so it would never offer them again.
- **`msg.sync` repair now pages.** The server clamps a sync to 500 messages and reports `hasMore`;
  a 900-seq range asked for in one call silently returned 500 and left the rest as a permanent hole.
  The loop ends on `hasMore` and never on the message count, because `hasMore` is computed on the
  raw window before rows hidden from this user are filtered out.
- **An oversized *live* gap now raises `ConversationNeedsReload`.** It used to be accepted silently:
  the cursor stayed honest, but nothing ever told the application that a stretch of the conversation
  had been skipped, so nothing ever reloaded it.
- **A socket that drops with requests in flight now fails them `1004 Timeout`, not `1005
  ServiceUnavailable`.** 1005 claims the call was never delivered and the SDK does not know that —
  the request may well have executed. 1004 is the honest answer and the one that points a caller at
  `ClientMsgId` idempotency instead of a blind resend.
- **A reply with transport `status: 2` now maps to `1008 UnsupportedOperation`, not
  `1000 InternalError`.** "This deployment does not have this endpoint" is the exact signal an SDK
  newer than a private-deployment server produces, and it is not an internal error.

### Added

- **`ImClientOptions.CursorStore`, and it is required.** `ImCursorStore.PersistentDataPath()` for a
  game, `ImCursorStore.File(path)` for a headless build, `ImCursorStore.PlayerPrefs()` where file IO
  is not dependable, and `ImCursorStore.InMemory()` as an explicit opt-out that logs one line saying
  what it costs. There is no default: defaulting to no persistence is what produced the bug above,
  and defaulting to *some* persistence would mean guessing where a game may write.
- **`ImClient.Commit(conversationId, seq)`** — the application tells the SDK when a message is
  durably stored, and that is the number reported to the server. Delivery is therefore at-least-once;
  be idempotent on `ImMessage.MessageId`. `DeliveredSeqOf` and `CommittedSeqOf` expose both cursors.
- **`ImClient.CursorStoreFailed`** — an unreadable cursor store surfaces instead of being mistaken
  for a fresh install. The SDK then adopts nothing and writes nothing for the session; the recovery
  path is to re-derive cursors from your own store with `Commit`, which is monotonic for exactly
  this reason.
- **Push registration: `im.Push`.** `SetToken(provider, token)` caches the vendor token and
  registers it on every connect — not once at install, because the vendor may replace it while the
  process is frozen. `ImClient.LogoutAsync()` unregisters **before** closing the socket, which is the
  only order that works: afterwards there is no authenticated channel and only the tenant backend
  can remove the token, with `DELETE /v1/users/{userId}/push-tokens/{deviceId}`.
- **A typed surface for tiers T0, T1 and T2 — 49 endpoints** — grouped into namespaces named for the
  target prefix: `im.Conn`, `im.Msg`, `im.Conv`, `im.User`, `im.Friend`, `im.Group`, `im.Media`,
  `im.Push`. Each method is named for the method half of its target, so a reader who knows
  `group.memberList` knows to write `im.Group.MemberListAsync` without a lookup table.
- **`conn.reauth`, and the SDK uses it.** A request that comes back `1101 TokenExpired` now renews
  the token on the socket that is already open and retries the call once, instead of costing a full
  reconnect on the flaky network where tokens tend to expire.
- **`InvokeAsync<T>`**, plus `InvokeListAsync<T>` and `InvokePageAsync<T>`, so the escape hatch is as
  typed as the rest of the surface. No reflection: every payload maps itself, which is what keeps
  managed stripping safe in an IL2CPP build.
- **`ImException.IsRetryable` and `ImException.RequiresReauth`**, computed from the code alone and
  identical across all five SDKs.
- **`ImConnection.ReauthAsync(token)`** and **`ImConnection.PendingRequests`**.
- **`ImClient.FlushCursors()`**, and an automatic flush on Unity's suspend callbacks
  (`ImMainThreadDispatcher.ApplicationSuspending`), so a game killed in the background does not lose
  what the commit debounce was still holding.
- **`ImConnectionOptions.UserId`** — not sent in the handshake, but the SDK keys its cursor store on
  `(host, appId, userId)`, which is what stops two accounts on a shared handset reading each other's
  positions.
- New payload types: `ImUserProfile`, `ImPresenceState`, `ImMediaUploadTicket`, `ImGroup`,
  `ImGroupMember`, `ImFriend`, `ImFriendRequest`, `ImBlockEntry`, `ImHeartbeatResult`,
  `ImSyncResult`, `ImResumeResult`; and the enums `ImGroupType`, `ImGroupRole`, `ImGroupJoinMode`,
  `ImGroupInviteMode`, `ImMuteMode`, `ImApplicationStatus`, `ImMessageStatus`, `ImMessagePriority`.
- `LICENSE.md` (Apache-2.0) and the `documentationUrl` / `changelogUrl` / `licensesUrl` entries UPM
  shows in the Package Manager window.

### Changed

- **`convSeqs` now reports the committed cursor, not the delivered one.** `docs/SPEC-02-protocol.md`
  §3.3 always said so. An application that never calls `Commit` will have messages redelivered after
  every reconnect — which is loud, correct, and much better than the alternative.
- On every connect, `deliveredSeq` is reset to `committedSeq` before `conn.sync` goes out. Without
  that reset the repaired messages are dropped as duplicates by the very cursor that was too far
  ahead, and the repair achieves nothing.
- `ImConversationView.UnreadCount` is `long` (the server's type), `Muted` is `ImMuteMode` rather than
  `int`, and the view gained `ManuallyUnread`, `Peer`, `Group` and `Extensions`.
- `ImPage<T>` gained `Total`, which is `null` — not `0` — when the store cannot count cheaply.
- `ImMessage` gained `Status`, `ThreadRootId` and `ExpireAt`.
- License changed from MIT to **Apache-2.0**, for its express patent grant and to match the
  Apache-2.0 transport library the server already depends on.

### Deprecated

The nine flat convenience methods stay, delegate to the namespaced surface, and are marked for
removal in 2.0: `SendAsync`, `SendTextAsync`, `HistoryAsync`, `RecallAsync`, `ReactAsync`,
`SetTypingAsync`, `ConversationsAsync`, `MarkReadAsync`, `TotalUnreadAsync`. Four of them had already
drifted from their endpoint names, which is the drift the naming rule stops.
`ImClient.CursorOf` is now `DeliveredSeqOf`; `ImClient.ConversationStale` is now
`ConversationNeedsReload`. Both old names still work and still fire.

### Known limitations

- Tiers T3 and T4 — group administration, pins, favourites, search, calls, E2EE keys, live rooms,
  the service desk, AI streaming, scheduling and conversation folders — are not typed. Reach them
  with `InvokeAsync`; the README carries a worked example.
- The test suite runs under the Unity Test Framework and needs a Unity licence to execute. It was
  developed and run against a compile-equivalent .NET host, which the repository does not carry.

## [1.0.0] — 2026-08-20 (never published)

First working client. `ImClient`, `ImConnection`, full-jitter reconnect, kick handling, main-thread
marshalling, the WebGL transport, the dependency-free JSON layer, and per-conversation gap repair
on a live socket. Superseded by 0.9.0, which renumbers honestly and fixes the cold-start hole in the
gap repair.
