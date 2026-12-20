# Changelog

All notable changes to `@cyaim/im-client`.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the version number
is [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html) **in lockstep with the other
four client SDKs** — one number across TypeScript, Kotlin, Swift, Dart and Unity, bumped together
even when only one platform changed. A version number therefore identifies a *contract*, so "we're
on 0.9.0" answers "which endpoints do you have" without anyone having to ask which platform.

## [0.9.0] — unreleased

First published release. The version is deliberately **below 1.0**: the previous `1.0.0` in the
manifest was never published and was a promise the SDK did not keep, with tier T1 at 8 of 18
endpoints. `1.0.0` is reserved for T0 + T1 complete on all five SDKs.

Implements [`sdk/CONTRACT.md`](../CONTRACT.md) contract version `1.1`.

### Changed (2026-12-20, contract 1.1)

`ImSdk.contractVersion` is now `"1.1"` (CONTRACT §11.1): all five SDKs implement delivery rules A–E,
so the number moves for all five at once. The server does not check it — the handshake's `cv` is the
package version — so 1.0 and 1.1 clients run side by side, and a stored cursor snapshot loads
unchanged. What an integrator can see, in one place (Details in the 2026-12-20 sections below.):

- **Within one process a reconnect no longer redelivers what was handed over but not committed**;
  a cold start still does. An app that relied on a reconnect to replay what it dropped has to stop
  committing what it has not stored.
- **A failed gap repair is retried on the same connection** with backoff (1 s, doubling to 30 s,
  ±20 %), instead of waiting for the next reconnect.
- **A process whose cursor store could not be read** (`load` threw or returned corrupt data) keeps
  cursors in memory only for the rest of the session: it adopts nothing and writes nothing.
- **A store whose `load` never returns holds connecting and delivery until it does** — the SDK puts
  no deadline on your store, so give your own store a timeout.
- **One client per store at a time** (CONTRACT §5.3, also in the README): before switching clients, finish `await logout()` — or `await flushCursors()` then `disconnect()` — on the old one, and do not call `commit()` on it after that.
- `ImErrorCode.AppSuspended` (`2101`) and `ImErrorCode.AppDeleted` (`2102`) are named; the set of codes that hold a repair uses the names.

### Changed (2026-12-20, a repair has an outcome)

CONTRACT §11.1, rules C and D, with §5.6 step 9 and §5.10. `contractVersion` stays `"1.0"` until all
five SDKs carry the whole set.

- **A `conn.sync` run whose repairs did not all settle leaves `conversationCursor` where it was.**
  Before, a failed `msg.sync` was swallowed and the run moved the cursor anyway — a conversation that
  then went quiet was never listed again, and its hole waited for a message that might never come.
  "Settled" is: the window answered in full, declined as oversized, or refused with a terminal code.
- **A failed repair is retried on the same connection**, after 1 s, doubling to a 30 s base, ±20 %
  jitter, through the conversation's queue, over `[mark + 1, max(deliveredSeq, toSeq of the failed
  repair)]` taken when the retry runs. Only retryable codes (`1000`, `1003`, `1004`, `1005`) and
  transport failures are retried; the retry is dropped when it settles, when the socket leaves
  `open`, and on `disconnect()` / `logout()` — no timer is left behind.
- **A terminal refusal settles like an oversized gap**: both cursors to the far end, commit,
  `onConversationNeedsReload`. **The held codes — `1100`–`1102`, `1201` AppDisabled, `2101`
  AppSuspended, `2102` AppDeleted** — neither settle nor are retried on this connection; the next
  run after re-authentication, re-enabling, payment or restore takes them over.
- **No attempt limit, one report at the ceiling**: when the retry's backoff reaches 30 s,
  `onError` receives one error (the last failure's code, the conversation) — once per retry, not
  every 30 s.
- **An all-hidden `msg.sync` page with `hasMore` no longer ends the repair.** It read `limit` rows
  that are all hidden from this user, so the loop continues from `cursor + limit` and the mark
  crosses that span; before, it jumped to `maxSeq + 1` and the rest of the range was skipped for
  good (only with `maxAutoRepairSeq` above 500).
- **A commit for a conversation the SDK has no record of** (no stored entry, nothing received —
  typically re-deriving cursors before the first `connect()`) establishes the position instead of
  being held; held, the resume run adopted `maxSeq` over it and the messages between were lost. A
  snapshot loaded after such a commit no longer lowers it.
  Nothing is written to the store before it has been read: such a commit is merged with the loaded
  snapshot and written once the load has finished (before, it overwrote the stored snapshot with
  one holding only that conversation, and every other conversation was adopted afresh).
- **A failed cursor write is retried on its own timer** (the debounce interval, 1 s when it is off,
  doubling to 30 s) until it lands, and each failure is still surfaced through `onError`. Before, a
  failed live first-sight adoption waited for an unrelated write that might never come.
  `disconnect()` / `logout()` stop those retries (the write they make is still attempted once and
  reported): a closed client's late write overwrote what a newer client on the same store had
  written. `connect()` on the same instance re-enables them.
- `repairRetryBase` / `repairRetryDelay` and their three constants are in the backoff exports. The
  retry's timer seam is internal (not on `ImClientOptions`, not exported).

### Changed (2026-12-20, one baseline for every conversation)

CONTRACT §11.1, rules A, B and E (C and D follow). `contractVersion` stays `"1.0"` until all five
SDKs carry the whole set.

- **A reconnect no longer hands over again what this process already handed over.** On every
  connect `deliveredSeq` resets to `max(committedSeq, what was received contiguously)` for every
  conversation — committed ones too — and the resume run computes each known conversation's repair
  range from there; the server's `gapsFrom` (which is computed from `committedSeq`) no longer drags
  it back. A repair judges duplicates against the contiguous mark for every conversation, so a hole
  the live path stepped past is handed over on the next run, not one reconnect later. A cold start
  still replays everything above `committedSeq`. `ImCursors.resetDeliveredToCommitted()` is now
  `resetDeliveredToBaseline()`.
- **A conversation first seen live is adopted at `seq − 1`, flushed before the message is handed
  over** — for a pushed message and for the acknowledgement of this device's own send. Before, it
  existed only in memory, and the next cold start adopted a newer `maxSeq`, dropping what landed
  while the app was closed. The live gap check is now "the conversation is known", not
  "`deliveredSeq > 0`": a conversation adopted at 0 whose first live seq is 3 repairs 1 and 2 first.
- **An own-send acknowledgement above a hole repairs the hole first**, through the conversation's
  queue, and only then advances `deliveredSeq` (Kotlin and Unity already did). `send()` does not
  wait for it.
- **`commit` never carries the stored cursor over a hole.** A commit above what was received
  contiguously is held and lands, whole, when the hole is repaired; until then the stored and
  reported value does not move. A commit no longer advances `deliveredSeq` either.

### Added (2026-10-29, single-chat ids)

- **`singleConversationId(a, b)`** — the id the server gives the single chat between two users,
  so a conversation can be addressed before anyone has sent in it. `"s_" + enc(A) + "_" + enc(B)`:
  the two raw user ids ordered by UTF-16 code unit, each with `~` written `~0` and `_` written `~1`,
  so every id names exactly one pair. Ids of users with neither `_` nor `~` are unchanged
  (`s_alice_bob`); `u_alice` with `u_bob` is `s_u~1alice_u~1bob`. Which end comes first does not
  matter. An empty end is not refused here — the id it builds does not parse, and the server answers
  `1001`. There is deliberately no parser: nothing in the SDK needs to read an id back.
  - The server changed the grammar in the same release, and with no translation: before it the two
    ids were joined with a bare `_`, so `a` + `a_b` and `a_a` + `b` shared `s_a_a_b`. An id joined
    that way by hand from users with `_` in their ids is now malformed.
- `test/single-chat-id.test.ts` holds it to every vector of the shared
  [`single-chat-id-vectors.json`](../single-chat-id-vectors.json) — both orders of every build
  vector, every pair the parse vectors name, and no built id among the refused ones.
- README: a "Single-chat ids" section.

### Added (2026-10-22, key directory)

- **`keys.*` typed whole — all seven: `im.keys.publish` `upload` `remaining` `claim` `devices`
  `revoke` `safetyNumber`** — with `PublishKeysRequest`, `SignedPreKey`, `OneTimePreKey`,
  `UploadOneTimeKeysRequest`, `RemainingKeysRequest`, `ClaimBundleRequest`, `PreKeyBundle`,
  `DeviceKeysRequest`, `DeviceKeyInfo`, `RevokeDeviceRequest` and `SafetyNumberRequest`. The typed
  surface is now all 107 endpoints; nothing of T4 is left behind `invoke()`.
  - **The SDK performs no cryptography.** Key material is opaque standard-base64 strings, passed
    through unchanged (the server compares identity keys by exact string); no key material is logged.
  - `PublishKeysRequest` has no `deviceId` or `platform`: the server overwrites both from the
    connection. The nested `signedPreKey` / `oneTimePreKeys[]` / `keys[]` members carry the exact
    camelCase names the server binds case-sensitively.
  - `claim` consumes a one-time key and is never retried; a claim from an empty pool decodes with no
    `oneTimePreKey` (a `null` is made absent). `remaining` answers a bare number, `devices` a plain
    array, `safetyNumber` a bare string; `remaining` and `devices` send `{}` when called bare.
  - No `keys.*` event exists, so nothing new is decoded. `keys.*` is not gated by `e2ee.enabled`.
- `msg.cancelScheduled`'s `1006` is now documented as "nothing left to cancel": in flight, already
  cancelled, or already sent or failed, with the server's three messages.
- The `invoke()` example in the README and on `ImClient.invoke` now uses a made-up target, since no
  endpoint is left untyped.

### Added (2026-10-22, scheduled messages, folders and translation)

- **Seven more T4 calls typed: `msg.schedule` `msg.scheduled` `msg.cancelScheduled`, `conv.folders`
  `conv.upsertFolder` `conv.deleteFolder`, and `msg.translate`** — with `ScheduleRequest`,
  `ScheduledMessage`, `ScheduleIdRequest`, `ConversationFolder`, `UpsertFolderRequest`,
  `FolderIdRequest`, `TranslateRequest`, `TranslationResult` and `TranslatedMessage`. The typed surface
  is now 100 of 107 endpoints; only `keys.*` (seven) remains behind `invoke()`.
  - `ScheduleRequest` is **flat and narrower than `SendMessageRequest`**: the server binds the send
    fields and `sendAt` at the top level, with no `options` and no `sendTime`. The SDK fills nothing
    in — `clientMsgId` left out is derived by the server (`sch-<scheduleId>`). `msg.schedule` is not
    idempotent.
  - `ScheduledMessage` has no state field: no `messageId` and no `error` is waiting, `messageId` is
    sent, `error` is settled without a message (`"cancelled by sender"` for a cancel). Cancelled entries
    stay in `msg.scheduled` for about 48 hours. Timestamps and `messageId` are repaired on decode.
  - A fired schedule reaches the recipient as an ordinary `evt.message`; no event exists for schedule
    or folder changes, so nothing new is decoded.
  - `conv.upsertFolder` replaces the whole folder; `conv.folders` answers a plain array.
  - `msg.translate` refusals for a plan without the add-on (`1204`) or a deployment without a provider
    (`1203`) are ordinary `ImError`s with the server's code and message; per-message failures ride in
    `items[].error`. Item message ids are read as strings.
- The `invoke()` example in the README and on `ImClient.invoke` now uses `keys.remaining`.

### Added (2026-10-22, streaming replies)

- **`msg.stream*` typed whole — all four, and `evt.stream` decoded.** `im.msg.streamBegin`
  `streamAppend` `streamComplete` `streamAbort`, with `BeginStreamRequest`, `StreamHandle`,
  `StreamAppendRequest`, `CompleteStreamRequest` and `StreamAbortRequest`; `im.onStreamEvent` with
  `readStreamEvent` / `StreamEvent` (phases `begin` / `delta` / `completed` / `aborted`, read from
  `done`, `index` and `messageId`); `StreamAssembler` to put the fragments back together; and
  `StreamWriter`, a thin producer handle over the three calls after begin. The typed surface is now
  93 of 107 endpoints.
  - **Fragments are not messages**: no seq, never stored, resent or repaired, and they touch no
    cursor. The message a stream completes into is an ordinary one and reaches `onMessage` through
    the normal cursor and gap-repair path — to the producer too, which is why `streamComplete`,
    unlike `msg.send`, marks nothing delivered from its result.
  - `StreamAssembler` places fragments by index: out of order is fine, a repeated index is ignored,
    a fragment that arrives after an overtaking terminal frame still fills in, and `text` stops at the
    first hole (`intact` says whether anything is missing). Nothing is repaired; on a hole, a late join
    or a reconnect the finished message is the answer. A terminal frame without `messageId` is an
    abort — by the producer, by the 30 s idle reap, or a completion the server refused.
  - `streamBegin` sends `clientMsgId` as given and generates nothing: the reply does not echo it, and
    it is the key for re-sending refused text as the same one message.

### Added (2026-10-22)

- **`room.*` typed whole — all seven.** `im.room.join` `quit` `send` `onlineCount` `memberList` `mute`
  `kick`, with `RoomIdRequest`, `RoomCursorRequest`, `RoomSendRequest` / `RoomMessage`,
  `RoomMuteRequest`, `RoomKickRequest`, `ChatRoom` and `RoomJoinResult`, plus `im.onRoomEvent` for the
  `room.muted` / `room.kicked` / `room.destroyed` events on `evt.system` (an unknown `room.*` name is
  kept raw; the device log request on the same target is left to its own handler), `readRoomEvent`,
  `isRoomMuteActive` and `roomIdOf`. The typed surface is now 89 of 107 endpoints.
  - **A room message has `seq: 0` and never enters gap repair or seq tracking** — no `msg.sync`, no
    cursor, no cursor-store write, and no waiting behind a repair. `room.send` records nothing from its
    result either (unlike `msg.send`, which advances `deliveredSeq` so the echo reads as a duplicate).
    The bypass already existed; the tests now pin it for room traffic.
  - `room.send` fills in `clientMsgId`, `contentType` and `sendTime` like `msg.send`; the message
    travels nested, and the server binds nested keys only in the camelCase published here.
  - `room.mute` with `untilMs` absent or past is an **unmute**; without `userId` it is room-wide.
  - Membership is per connection and is not rejoined after a reconnect — that is the application's
    call. Rooms are created by the tenant backend (`POST /v1/rooms`); there is no socket call for it.

### Fixed (2026-09-28)

- **`connect()` now resolves once the connection is open**, waiting out a failed first attempt and its
  jittered retries, and rejects if the connection closes first — `1100` for a terminal kick or
  `disconnect()`, `1101` when the token expired and `onTokenExpired` had no fresh one — the same
  outcome Kotlin, Swift and Unity already had (CONTRACT §7). It used to resolve as soon as the socket
  had been *created*, so the README's own first two lines, `await im.connect()` then
  `await im.msg.send(...)`, failed the send with `1005 not connected` every time against a real
  server. Found by driving the SDK over its whole T0–T3 surface against a live backend.
- **A runtime without a WebSocket no longer strands the connection.** On Node 18–21 (no built-in
  `WebSocket` before 22) `connect()` threw after the state had already moved to `connecting`, so even
  a later `connect()` with an implementation waited forever. The check now runs first, the message
  says what to pass (`webSocketImpl`, e.g. from `ws`), and the README's Notes say so too.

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
  `invoke`), with the same 1103 and wording, instead of only when it commits; and the README's
  "Offline push" section now says it where push is wired.

### Fixed

- **Cold-start data loss (CONTRACT §5.1).** Every message that arrived while the application was
  not running was silently discarded. The client kept one private map of "highest seq seen", with
  no accessor and no persistence; on a cold start that map was empty, so `conn.sync` was told
  nothing, so the server reported no gap — it only reports one for a conversation the client claims
  a position in — and the client then adopted the server's `maxSeq` on its own first-sight branch.
  No error, no log line, no later event that corrected it.
- **`conn.sync` stopped after one page (§5.6).** A user with more than 200 conversations got gaps
  reported only for the first page; the rest were never repaired.
- **`conversationCursor` advanced from page 1 (§5.6).** The list is sorted by `updatedAt`
  descending, so page 1 holds the newest timestamp. Advancing from it pushed the cursor past every
  conversation on later pages, which the server then filtered out permanently.
- **`msg.sync` repair ignored `hasMore` (§5.9).** The server clamps `limit` to 500, so a repair
  wider than that silently returned 500 messages and left the remainder as a permanent hole.
- **An oversized live gap was accepted in silence (§5.10).** The cursor stayed honest, but nothing
  ever told the application that a stretch of conversation had been skipped, so nothing reloaded it.
- **A dropped socket failed in-flight requests `1005 ServiceUnavailable` (§7.2).** 1005 claims the
  call was never delivered, which the SDK cannot know. Both close paths now fail `1004 Timeout`.
- **`status: 2` mapped to the caller's `body.code`.** It now maps to `1008 UnsupportedOperation`,
  which says "this deployment does not have this endpoint" rather than "your object does not exist".
- **64-bit values sent as JSON strings.** `NumberHandling.AllowReadingFromString` is set
  server-side, so `seq` can legitimately arrive as `"1234"`. Comparisons coerced and hid it;
  `seq + 1` did not, and produced a repair request for a range that does not exist.
- **`GroupCursorRequest.limit` was documented as "1…100".** The server keeps 1–200 and turns
  anything else — absent, 0, or over 200 — into 50, for `group.memberList` and
  `group.applicationList` alike.

### Added

- **Tier T3 typed whole — all twenty endpoints.** `im.msg.pin` `unpin` `pins` `favourite`
  `unfavourite` `favourites` `burn` `search` `receiptDetail`, `im.conv.markUnread`,
  `im.user.setStatus`, `im.friend.setRemark`, and `im.group.transfer` `applicationList`
  `handleApplication` `setRole` `mute` `muteMember` `setNickname` `announcement`, with their request
  and payload types (`ConversationMessageRequest`, `PageRequest`, `SearchMessagesRequest`,
  `ReceiptDetailRequest`, `MessageReceipt`, `PinnedMessage`, `GroupApplication`, and one request type
  per group verb). The typed surface is now 82 of 107 endpoints; the rest of T4 stays behind
  `invoke()`.
  - **Message ids are strings on both sides, and on these endpoints the server requires it:** the
    request DTOs declare `messageId` as a C# `string`, and the socket binder answers a JSON number
    with `1000`. The responses (`MessageReceipt`, `PinnedMessage`, `MessageBrief`, `ImMessage`) write
    theirs with `WriteAsString`, whatever the inventory's `payloadTypes` says.
  - **`SetRoleRequest.role` is `Member | Admin` by type.** The server refuses `Owner` (`1008`) but
    stores any other integer, and `0` escapes a group-wide mute while `4` outranks every admin.
  - `HandleApplicationRequest.accept` is required although the server defaults it: absent means
    *reject*, which should never be what leaving a field out does.
  - Doc comments carry what the signatures cannot: `msg.search` off by default (`1203`), gated by the
    plan (`1204`) and rate limited (`1003`) **before** either gate; `msg.receiptDetail`'s
    `totalCount` including the sender and the read having no size cap (the limit is on
    `msg.receipt`); `group.mute` reading a past `untilMs` as *indefinite* while `group.muteMember`
    reads it as *unmute*; `group.applicationList` returning every status, not only pending;
    `friend.setRemark` clearing an omitted remark but keeping omitted tags.
  - `test/t3.test.ts` pins every T3 request body on the wire — keys, values and JSON kind — and
    every payload decode; `coverage.test.ts` now commits to T3 whole.
- **The customer-service desk, typed (`im.desk`, tier T4).** All nine verbs — `request` `accept`
  `transfer` `close` `status` `queue` `rate` `canned` `suggest` — with `DeskSession` carrying every
  field the server returns today, `DeskSessionState` including `Bot`, the string-valued
  `DeskEndReason`, and the payload types for the end-of-session drawer, the rating survey, canned
  replies and knowledge-base articles. T4's rule is "correctly typed when a customer asks"; the
  customer asked, and it is typed whole rather than in halves.
  - `transfer` takes a **union**: exactly one of `toAgentId`, `toSkill` or `toQueue`, so naming two
    is a compile error rather than a `1001` in front of a customer halfway through a handover.
  - `readDeskNotification(message)` reads the 1801–1807 notices, which arrive as ordinary messages
    on the customer's transcript and therefore land in `onMessage` alongside chat. It checks the
    content type and the band together — the same seven numbers are account error codes elsewhere
    on this platform, and a reader keyed on the number alone eventually draws "your account is
    locked" onto a support transcript.
  - `im.onDeskEvent(fn)` decodes `evt.desk` into a union split on `event`: `session` is null on a
    forced release and absent altogether on the agent-level `takeover` frame. The thirteen `change`
    values are a **closed** union — the one closed union in the package — so a workbench can write a
    switch the compiler proves it has finished; `knownDeskChange()` is the narrowing seam, and the
    frame's own field stays open so a value a newer server adds still arrives. The closed list is
    held to `endpoint-inventory.json`'s new `deskChanges` block, which the generator fills from the
    server, so a fourteenth value cannot leave the union silently one short.
  - **`desk.canned`'s `ownerMemberId` is a filter, not a guard.** The server does not narrow it to
    the caller on this surface: absent returns every member's `personal` replies and another
    member's id returns theirs. Pass your own member id for the usual "shared, plus mine". Documented
    rather than worked around, because the SDK inventing a default here would hide a server-side
    question that is still open.
  - Desk error codes `2500`–`2511` are named on `ImErrorCode`. None of them can come back from a
    `desk.*` socket call — they belong to the console, widget and admin surfaces around it — but a
    number with no name is a number nobody can grep.
- **`logStore` and the device log (ADR-003).** `im.diag`, an `ImLogStore` option with
  `inMemoryLogStore()` as its default, and `im.log` for an application's own lines. The console can
  ask a running device for the SDK's runtime log; the client answers once per connect and on an
  `evt.system` frame. **The store belongs to you, and not supplying one is a complete choice** — the
  in-memory ring covers this process only, and every answer carries `coveredFromMs` and `volatile`
  so a support engineer knows whether they are reading three minutes or three weeks.
- `ImCursorStore` and the two-cursor model — `deliveredSeq` in memory, `committedSeq` durable —
  with `ImCursorStore.inMemory()`, `.localStorage(keyPrefix)` and `.file(path)`, plus
  `im.commit(conversationId, seq)`, `im.deliveredSeq()`, `im.committedSeq()`, `im.cursorSnapshot()`
  and `im.flushCursors()`.
- `im.onConversationNeedsReload(fn)` — a conversation the SDK declined to backfill because the span
  exceeded `maxAutoRepairSeq`.
- `im.onError(fn)` — SDK-level failures with no caller to reject: cursor store read/write failures,
  an interrupted resume run.
- **Push registration**, which no client SDK had reached at all: `im.push.register`,
  `im.push.unregister`, `im.push.setToken(provider, token)` with automatic re-registration on every
  connect, and `im.logout()`, which unregisters *before* closing the socket.
- **`conn.reauth`** — a token expiring mid-session is now one round trip on the open socket rather
  than a full reconnect. Driven automatically when a request answers `1101`.
- **Namespaced typed surface** for tiers T0, T1 and T2: `im.conn`, `im.msg`, `im.conv`, `im.user`,
  `im.friend`, `im.group`, `im.media`, `im.push`, `im.moderation` — 51 endpoints, up from 11.
- **`im.moderation.report`** — the other half of `im.friend.block`. App-store review requires both a
  way to block an abusive user and a way to report objectionable content, so an app shipping one
  without the other fails the same submission. The reporter is the socket and never an argument.
- **`im.push.clicked`** — a notification tap, reported back for the delivery funnel. APNs and FCM do
  not report delivery at all, so on most deployments a click is the only evidence a notification
  arrived. It is best-effort: the promise never rejects and nothing is retried, because an
  unhandled rejection escaping a tap handler is a worse bug than a missing funnel row.
- `AbortSignal` cancellation on every typed call: `im.msg.send(req, { signal })`.
- `ImError.isRetryable` and `ImError.requiresReauth`, computed from the code alone.
- `ImSdk.contractVersion` / `ImSdk.version`, and `cv` on the handshake now defaults to this SDK's
  own version.
- Payload types for every model tiers T0–T2 reach, and `PagedResult<T>` returned whole so
  `nextCursor` is reachable.

### Changed

- **`cursorStore` and `userId` are now required constructor options.** There is no implicit
  default: defaulting to no persistence is what produced the cold-start bug, and the store is scoped
  `(endpoint host, appId, userId)` so that account switching on a shared device cannot hand one user
  another's cursors. `ImCursorStore.inMemory()` is the explicit opt-out and warns once.
- Delivery is **at-least-once** and messages are delivered on a microtask, never synchronously
  inside the frame that carried them. Be idempotent on `messageId`.
- Enums (`ConversationType`, `MessageContentType`, `Platform`, …) are now **open**: an unknown value
  from a newer server keeps its raw number instead of being coerced. They are const objects with a
  companion type rather than TypeScript `enum`s, so reverse lookup (`Platform[5]`) no longer works.
- The nine flat convenience methods (`send`, `sendText`, `history`, `recall`, `react`, `setTyping`,
  `conversations`, `markRead`, `totalUnread`) are deprecated in favour of the namespaced surface and
  now delegate to it. They are removed in 2.0.
- `license` is `Apache-2.0`, not `MIT` — for the express patent grant, which is a recurring redline
  in enterprise legal review that MIT's silence cannot answer.
- `disconnect()` no longer implies logout, and never unregisters the push token: a dead socket is
  precisely the state offline push exists to serve.
