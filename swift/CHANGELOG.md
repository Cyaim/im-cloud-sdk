# Changelog

All notable changes to `CyaimIM` are recorded here. The version number is shared across all five
Cyaim IM client SDKs — one number identifies a *contract*, not a platform, so "we're on 0.9.0"
answers "which endpoints do you have" without anyone asking which platform the customer is on.

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning: [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html).

## [0.9.0] — unreleased

First published release. The version is deliberately **0.9.0** rather than 1.0.0: `1.0.0` is
reserved for tiers 0 and 1 complete on all five SDKs, and until then the number would be a promise
the family does not keep. Implements client contract **1.1**.

### Added (2026-12-24)

- `ImErrorCode` names the customer-service codes `2500`–`2511`. No socket call returns one; they come from
  the HTTP surfaces around it.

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
- **One client per store at a time** (CONTRACT §5.3, also in the README): before switching clients, finish `await logout()` or `await disconnect()` (it makes the last write) on the old one, and do not call `commit` on it after that.
- `ImErrorCode.appSuspended` (`2101`) and `.appDeleted` (`2102`) are named; the set of codes that hold a repair uses them.
- **Two new `ImSessionEvent` cases**, `.gapRepairStillFailing` and `.cursorStoreSaveFailed` (and what they mean for an exhaustive `switch`) — see below.

### Changed (2026-12-20, delivery rules A–E — CONTRACT §5, §10 K1–K11 and P1–P10)

Ported from the TypeScript reference (SDK commits 89bc1a0, b730c5c, 5b33aa1) and the second review
of it. Behaviour visible to integrators:

- **A — one baseline for every conversation.** On every reconnect `deliveredSeq` resets to
  `max(committedSeq, what this process received without a gap)`, committed conversations included,
  and the repair range is computed from it (it wins over the server's `gapsFrom`); duplicates in a
  repair are judged against that mark. Within one process a reconnect no longer hands over again what
  was handed over but not committed; a cold start still does.
- **B — live first sight adopts at `seq − 1`, written before the message is handed over**, for a
  pushed message and for the acknowledgement of your own send alike. Swift already wrote this entry;
  it is now the contract, and a conversation adopted at 0 whose first live seq is 3 repairs 1 and 2
  first ("known", not "deliveredSeq > 0").
- **Own send above a hole repairs first.** An acknowledgement above `deliveredSeq + 1` repairs the
  seqs below it on the same connection before moving the cursor (until now Swift advanced and left the
  hole for the next reconnect).
- **C — `conversationCursor` moves only when every repair of the run settled.** A repair has three
  outcomes: settled (answered in full, oversized, or refused with a terminal code — handled like
  oversized), retry (`isRetryable` or a transport failure), held (`1100`–`1102`, `1201`, `2101`,
  `2102`: neither settled nor retried on this connection; the next run takes it).
- **D — a failed repair is retried on the same connection**: `[mark + 1, max(deliveredSeq, toSeq)]`
  taken when the retry runs, after 1 s doubling to 30 s, ±20 % around the capped base, no cap on
  attempts, dropped when the socket leaves `open`, on `disconnect()` and on `logout()`. New session
  event **`.gapRepairStillFailing(conversationId:toSeq:attempts:lastError:)`**, raised once per retry
  when the wait reaches 30 s.
- **E — `commit` never passes a hole.** A commit above the mark is held and lands whole when the mark
  reaches it. A commit for a conversation with no record at all (before `connect()`) establishes its
  position; `seed(_:)` now goes through `commit` and obeys the same rule.
- `msg.sync`: a page that came back empty with `hasMore` read `limit` hidden rows — the mark crosses
  `[cursor, cursor + limit − 1]` and the next page starts at `cursor + limit` (it used to jump to
  `maxSeq + 1` and skip the rest of the range whenever `maxAutoRepairSeq` was above 500). A page that
  only repeats what came before is the no-progress case and is declined like an oversized range.
- Cursor store: a failed `save` stays pending and is retried on a timer (debounce interval, 1 s when
  zero, doubling to 30 s) until it succeeds, and each failure is reported as the new session event
  **`.cursorStoreSaveFailed(_:)`** (it used to be one warning line and left for the next unrelated
  write). Nothing is written before the store has been loaded (P9), and nothing is retried after
  `disconnect()` (P10).
- **Source-incompatible for an exhaustive `switch` without `default`:** the two new
  `ImSessionEvent` cases above (`.gapRepairStillFailing`, `.cursorStoreSaveFailed`) make a `switch`
  over `ImSessionEvent` that lists every earlier case and has no `default:` fail to compile ("switch
  must be exhaustive"). The package is distributed as source without library evolution, so
  `@unknown default` does not help code already written that way — add a `default:` (the README
  example now has one). Accepted because 0.9.0 is unreleased; later cases will be added the same way.
- Cursor store writes are **serialised**: each write waits for the one before it and takes its
  snapshot when it runs. Before, an adoption flush, a write retry or the write on `disconnect()`
  could start a second `save` while one was still out (the actor is free while `save` is awaited),
  and the older snapshot could land last — removing the adoption entry with nothing marking it for a
  rewrite. A custom `ImCursorStore` now never sees two `save` calls overlap. Same semantics as the
  TypeScript write chain.
- A repair that `disconnect()` / `logout()` cuts short (its request cancelled) no longer arms a
  retry timer after the retries were dropped.
- `ImClientOptions.maxRepairPages` defaults to **64** (was 16), as in TypeScript and Dart: since a
  hidden page now advances by what it read, a legitimate sparse repair can take more pages.
- Tests: `DeliveryRulesTests` (K1–K4, K7, K9, K11 ×2, five probes), `RepairOutcomesTests` (K5, K6,
  K8, K10, the retry schedule, twelve probes, P1–P10, the ceiling report, overlapping cursor writes
  landing in order on a store whose `save` is held at a gate; K4 asserts on that gated store that
  nothing is handed over while the adoption write is out, and P10 that the disconnected client writes
  nothing during a full second past its retry interval). Old assertions changed with
  the contract: `deliveredResetsToCommittedOnReconnect` → `deliveredResetsToBaselineOnReconnect`
  (§10 case 7); a commit above the established position is held; a committed conversation resets to
  the mark; the skipped-to resume starts at 501; an adoption at 0 repairs 1 live; the all-hidden page
  case; the short-page case uses a non-empty short page.
- **Not compiled or run locally**: there is no Swift toolchain on the machine this was written on.

### Added (2026-10-29, single-chat ids)

- **`singleConversationId(_:_:)`** — the id the server gives the single chat between two users,
  as TypeScript's `singleConversationId` builds it, so a conversation can be addressed before you
  hold a message from it. `"s_" + enc(A) + "_" + enc(B)`: the two raw user ids ordered by UTF-16
  code unit (`a.utf16.lexicographicallyPrecedes(b.utf16)` — **not** `String`'s `<`, which compares
  Unicode scalars and orders `😀` after `Ａ` where UTF-16 puts it before), each with `~` written `~0`
  and `_` written `~1`, so every id names exactly one pair. The escape runs scalar by scalar, not
  through `replacing(_:with:)`, which matches whole `Character`s and would miss a `~` or `_` that a
  combining mark follows. Ids of users with neither `_` nor `~` are unchanged (`s_alice_bob`);
  `u_alice` with `u_bob` is `s_u~1alice_u~1bob`. Which end comes first does not matter. An empty end
  is not refused here — the id it builds does not parse, and the server answers `1001`. There is
  deliberately no parser: nothing in the SDK needs to read an id back.
  - The server changed the grammar in the same release, and with no translation: before it the two
    ids were joined with a bare `_`, so `a` + `a_b` and `a_a` + `b` shared `s_a_a_b`. An id joined
    that way by hand from users with `_` in their ids is now malformed.
- Tests (`SingleChatIdTests`, 5): both orders of every build vector of the shared
  [`single-chat-id-vectors.json`](../single-chat-id-vectors.json), every pair its parse vectors
  name, no built id among the refused ones, the vectors easiest to get wrong still in the file — all
  compared code unit by code unit, since `==` on `String` is canonical equivalence — and one case of
  this SDK's own, a `~` and a `_` that a combining mark follows. `DeskTests`' desk conversation
  fixture is now spelled the new way (`s_desk_v~101hh`); it is passed through, so no assertion
  changed.
- README: a "Single-chat ids" section.
- **Not compiled or run locally**: there is no Swift toolchain on the machine this was written on.
  The SDK repository's macOS job is the first thing to compile and run it.

### Added (2026-10-28, desk notices)

- **`DeskNotification.read(_:)`** reads the 1801–1807 desk notices out of an ordinary `ImMessage`,
  as TypeScript's `readDeskNotification` does, into `DeskNotification`: the members every notice has
  (`sessionId`, `customerId`, `skill`, `agentId`) and a `kind` — `.queued`, `.assigned`,
  `.transferred(fromAgentId:)`, `.closed(resolution:reason:)`, `.requeued(previousAgentId:)`,
  `.abandoned(waitedSeconds:)`, `.ratingRequested(windowHours:askResolved:starTags:)` — with `code`
  derived from it. `nil` unless `contentType` is `.notification` **and** `content["code"]` is
  1801–1807 — the same seven numbers are account error codes elsewhere. Never throws and never traps:
  an id of the wrong kind reads as `""` (a number or a bool as its literal), a string member as `nil`,
  a count as 0, `askResolved` is true only for the JSON `true`, a `starTags` entry that is not a
  string is skipped, and an empty `agentId` is none. `code`, `waitedSeconds` and `windowHours` are
  read from a JSON number or a string holding one; a code that is not a whole number is no notice
  (TypeScript would read `1801.5` as a 1807), a fractional count is truncated, and a count too large
  for its type reads as 0 rather than trapping in `Int64(_:)`. TypeScript's once-per-process warning
  about a numeric id is not carried over.
- **`ImDeskNotificationCode`** (1801–1807) and **`ImDeskContextKeys`** (the nine context keys of
  `DeskRequest.context`), with TypeScript's values under this SDK's `Im…` / lowerCamel naming.
- Tests (`DeskTests`, 8 more): every code with the extras it carries; a typed resolution and a bare
  close; quoted counts, a quoted code and whole / fractional doubles; members of the wrong kind read
  as defaults, including a count far past `Int64`; a chat message, a notification with no code and
  `nil` all answer `nil`; 1800 / 1808 / 1500 and non-integer codes refused; a notice decoded off the
  wire with an exhaustive `switch`; and the constants held to `typescript/src/desk.ts` /
  `protocol.ts` name for name.
- README: the desk section now describes the reader and the keys instead of saying there is none.
- **Not compiled or run locally**: the machine this was written on has no Swift toolchain. The SDK
  repository's macOS job is the first thing to compile and run it.

### Added (2026-10-25, key directory)

- **`im.keys` — the end-to-end encryption key directory**, the last seven endpoints of tier 4,
  typed as TypeScript, Kotlin, Dart and Unity have typed them since 2026-10-22: `publish`, `upload`,
  `remaining`, `claim`, `devices`, `revoke`, `safetyNumber` (one-field overloads, and
  `claim(userId:deviceId:)`), with `PublishKeysRequest` / `SignedPreKey` / `OneTimePreKey` /
  `UploadOneTimeKeysRequest` / `RemainingKeysRequest` / `ClaimBundleRequest` / `DeviceKeysRequest` /
  `RevokeDeviceRequest` / `SafetyNumberRequest`, and `PreKeyBundle` / `DeviceKeyInfo`. **The SDK
  performs no cryptography**: keys and signatures are opaque standard-base64 strings passed through
  unchanged and never logged. `PublishKeysRequest` has no device id or platform — the server takes
  both from the connection. `remaining` and `devices` default to the connected device / the caller's
  own (an empty body); `remaining` answers a bare `Int`, `devices` a plain array, `safetyNumber` a
  bare `String`. `claim` consumes a one-time prekey, is documented as non-idempotent and is never
  reissued by the SDK beyond the one renewal on `1101 TokenExpired` that every call gets (a call
  refused for its token did not run); an empty pool decodes as `oneTimePreKey == nil`. No `e2ee.enabled` gate and no
  events, as the server has none. With this every endpoint of the contract (107) is typed here.
- Tests (`KeysTests`): every call's whole frame on both overloads, nested `signedPreKey` /
  `oneTimePreKeys[]` / `keys[]` names exact; replies with every field set held to `payloadTypes`;
  the empty-pool claim; a claim sent exactly once whether refused (`1005`) or unanswered (`1004`);
  the 1001 / 1008 / 1202 / 1002 refusals; key material unchanged on the wire and absent from the log
  and the warnings; quoted numbers and an unknown platform decode.
- `WireSampleRecorderTests` records the seven request bodies in full, plus a minimal publish and the
  empty `remaining` / `devices` bodies; `PublishKeysRequest.deviceId` / `.platform` are declared
  omitted with the reason.
- The escape-hatch example in the README and on `invoke(_:body:as:)` now names an illustrative
  future endpoint, since `keys.revoke` is typed.
- Written without a Swift toolchain: the macOS job is the first thing that compiles it, and
  `wire-samples/swift.json` has to be re-recorded from that job's artifact (seven request types,
  three of them also in their shortest form) before it goes green.

### Added (2026-10-25, scheduling, folders, translation)

- **Scheduled messages on `im.msg`**, typed as TypeScript, Kotlin, Dart and Unity have typed them
  since 2026-10-22: `schedule`, `scheduled`, `cancelScheduled` (with a bare-id overload), with
  `ScheduleRequest` / `ScheduleIdRequest` and `ScheduledMessage`. `ScheduleRequest` is the server's
  flat shape — the message members beside `sendAt`, no `options`, no `sendTime` — with
  `quoteMessageId` / `threadRootId` quoted, and leaves `clientMsgId` to the server when `nil` (it is
  not minted, unlike `SendMessageRequest`'s). `ScheduledMessage` has no state field; its
  documentation says how `messageId` and `error` tell pending, sent, cancelled ("cancelled by
  sender") and failed apart. A fired schedule is an ordinary `evt.message`; nothing new is decoded.
- **Conversation folders on `im.conv`**: `folders` (a plain array), `upsertFolder`, `deleteFolder`
  (with a bare-id overload), with `UpsertFolderRequest` / `FolderIdRequest` and
  `ConversationFolder`; `types` go out as integers and come back read leniently (a quoted or unknown
  type still decodes).
- **`im.msg.translate`** with `TranslateRequest` (ids quoted), `TranslationResult` and
  `TranslatedMessage` (string ids decoded with every digit). A deployment without translation
  answers `1203` / `1204`, which reach the caller as an ordinary `ImError` with the server's message.
- Tests (`ScheduleTests`): every call's whole frame, minimal and full; replies with every field set
  held to `payloadTypes`; `ScheduleRequest` pinned as `SendMessageRequest` minus `options` and
  `sendTime` plus `sendAt`; scheduling proven to move no cursor and the fired message delivered as an
  ordinary one; a refused schedule sent once and never retried; the 1203 / 1204 / 1002 paths and all
  three 1006 sentences of a cancel.
- The escape-hatch example in the README and on `invoke(_:body:as:)` is now `keys.revoke`.
- Written without a Swift toolchain: the macOS job is the first thing that compiles it, and
  `wire-samples/swift.json` has to be re-recorded from that job's artifact (five request types, three
  of them also in their shortest form) before it goes green.

### Added (2026-10-25, streaming)

- **The four `msg.stream*` endpoints of tier 4** on `im.msg`, typed as TypeScript, Kotlin, Dart and
  Unity have typed them since 2026-10-22: `streamBegin`, `streamAppend`, `streamComplete`,
  `streamAbort`, with `BeginStreamRequest` / `StreamAppendRequest` / `CompleteStreamRequest` /
  `StreamAbortRequest` and `StreamHandle`. `BeginStreamRequest`'s `clientMsgId` is minted when it is
  built, as `SendMessageRequest`'s is, and a blank one is filled in at `streamBegin` (the server
  makes none up); `contentType` is the integer, and `options` nested in exact camelCase.
  `streamComplete` answers the stored message's `SendMessageResult` and, unlike `msg.send`, moves no
  cursor — the stored message reaches the producer's own connection on `evt.message` and is
  delivered through the ordinary path. `StreamWriter.begin(im.msg, request)` holds the stream id and
  key for a producer.
- **`im.streamEvents()`** decodes `evt.stream` into `StreamEvent` (`.begin` / `.delta` /
  `.completed` / `.aborted`; the message id read as a string or a number; read by hand, never
  throws). `StreamAssembler` and `streamEvents().assemble()` join the pieces by index — duplicates
  ignored, the text stopping at a missing piece, a hole or a mid-stream join marked not `intact` and
  never repaired, nothing reopening one of the last 256 finished streams. An index outside the
  server's 32-bit range reads as 0, as an absent one does (Kotlin's `toInt()` makes 0 and -1 of
  `Long.MIN_VALUE` and `Long.MAX_VALUE`, which assemble the same way), and the assembler does no
  arithmetic that can trap on any `Int` a `StreamEvent` carries — a malformed frame cannot crash
  the host app.
- Tests: every call's whole frame, replies with every field set held to `payloadTypes`, each phase,
  the assembly in every order the server produces, the terminal frame before and after the stored
  message, the pieces proven to stay out of `messages()`, cursors and `msg.sync`, the stored
  message still repaired when it skips a seq, and indices out of the server's range or at `Int.min`
  / `Int.max` decoded and assembled without a trap.
- Written without a Swift toolchain: the macOS job is the first thing that compiles it, and
  `wire-samples/swift.json` has to be re-recorded from that job's artifact (four stream request
  bodies) before it goes green.

### Added (2026-10-25)

- **`im.room` — the seven `room.*` endpoints of tier 4**, typed as TypeScript, Kotlin, Dart and
  Unity have typed them since 2026-10-22: `join`, `quit`, `send`, `onlineCount`, `memberList`,
  `mute`, `kick`, with `RoomIdRequest` / `RoomCursorRequest` / `RoomSendRequest` / `RoomMuteRequest`
  / `RoomKickRequest`, `ChatRoom` and `RoomJoinResult`. `room.send` takes a `RoomMessage` — the
  members of `SendMessageRequest` a room reads — whose `clientMsgId` is minted when it is built; a
  blank one is filled in and a `sendTime` of 0 or below stamped at send. `RoomMuteRequest`'s
  initialiser has no defaults: a `nil` `userId` is the whole room and a `nil` `untilMs` lifts the
  mute, both left out of the body rather than sent as `null`. `im.roomEvents()` decodes
  `room.muted` / `room.kicked` / `room.destroyed` out of `evt.system`, beside the device-log handler
  and without touching it; a `room.*` name this build does not know is delivered with its raw body.
- Tests prove a chat-room message (`seq` 0, `r_<roomId>`) is delivered at once, asks `msg.sync` for
  nothing, is not held behind another conversation's repair and moves no cursor, and that the
  kicked member's own `room.kicked` is delivered.
- Written without a Swift toolchain: the macOS job is the first thing that compiles it, and
  `wire-samples/swift.json` has to be re-recorded from that job's artifact (five room request
  bodies) before it goes green.

### Changed (2026-10-25)

- **A `seq` 0 message no longer waits in the serial repair lane.** It is handed to `messages()` by
  the decoding pump the moment it arrives, as the other four SDKs hand it over, instead of queuing
  behind whatever repair another conversation has in flight. It still moves no cursor and is still
  never repaired; only its latency changed. `commit(_:seq:)` already ignored a seq of 0 or below.

### Added (2026-10-09)

- **`im.desk` — the nine `desk.*` endpoints of tier 4**, typed as TypeScript has typed them since
  2026-09-07: `request`, `accept`, `transfer`, `close`, `status`, `queue`, `rate`, `canned`,
  `suggest`, with their request and payload types (`DeskSession`, `DeskQueueView`,
  `DeskCannedReply`, …), `AgentStatus` / `DeskSessionState` as open integer enums and
  `ImDeskEndReason` / `ImDeskDisposition` / `ImDeskCannedReplyScope` / `ImDeskSessionChange` as
  string constants. `DeskTransferRequest` is built through `.agent` / `.skill` / `.queue` so exactly
  one target goes out. `im.deskEvents()` decodes `evt.desk`; a frame whose `event` this build does
  not know is skipped.
- Written without a Swift toolchain: the macOS job is the first thing that compiles it, and
  `wire-samples/swift.json` has to be re-recorded from that job's artifact before it goes green.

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

- **Recall, edit, delete, forward, react and read receipts work again.** `RecallMessageRequest`,
  `EditMessageRequest`, `ReactRequest`, `DeleteMessagesRequest`, `ForwardMessagesRequest` and
  `ReceiptRequest` wrote their message ids as JSON numbers, and so did `SendMessageRequest`'s
  `quoteMessageId` and `threadRootId` and `MessageDraft`'s `quoteMessageId`. The server declares
  every one of them `string`, and the gateway binds each field by its C# type without converting,
  so each of those calls came back status `1`, `1000 InternalError`, before the endpoint ran — and
  a send that quoted or threaded a message failed outright. They are now written as quoted strings.
  The properties stay `Int64`, so `ImMessage.messageId` still goes straight in; nothing changes at a
  call site. `RequestWireKindTests` compares every T0–T2 request body whole, kind included.
- **`send(_ draft:)` no longer drops the draft's `options`.** `MessageDraft.request` left them
  behind, so every draft went out with the default switches whatever it asked for. They now cross
  through `MessageOptions`' own decoder: a switch the draft leaves out takes the server's default.
- `MessageOptions.expireIn` was documented as seconds. The server adds it to its millisecond clock,
  so it is **milliseconds**, and a value written as seconds expired the message a thousand times too
  soon.
- **Cold start no longer loses messages.** The client now keeps two cursors per conversation — the
  `seq` it has handed the application (`delivered`, in memory) and the `seq` the application has
  told it is durably stored (`committed`, in the cursor store) — and reports the second one in
  `conn.sync`'s `convSeqs`. Previously nothing forced an integrator to restore anything, and a
  relaunch that restored nothing adopted the server's newest `seq`, dropping every message that had
  arrived while the app was closed. Silently: no error, no log line, no later event that corrected
  it. See `sdk/CONTRACT.md` §5.
- **`conn.sync` now pages to the end of the conversation list.** It returns at most 200
  conversations per page; a client that stopped after page 1 repaired only that page's gaps. The
  conversation cursor is now advanced only when a run reaches `hasMore: false`, and to the maximum
  `updatedAt` across the whole run — the list is sorted newest-first, so taking page 1's timestamp
  and stopping told the server it had already seen every later page, which it would then never
  return again.
- **Gap repair now pages `msg.sync`.** The server clamps a sync to 500 messages and reports
  `hasMore`; a single call left anything beyond that as a permanent hole. `hasMore` is computed on
  the raw window before per-user hidden messages are filtered out, so the loop runs on `hasMore` and
  never on `messages.count`.
- **An oversized gap now tells the application.** A span longer than `maxAutoRepairSeq` advances both
  cursors and raises `ImSessionEvent.conversationNeedsReload`, on the live path as well as the resume
  path. Previously the cursor moved in silence and nothing ever mentioned the missing stretch.
- **Numbers written as JSON strings decode.** The gateway serialises with
  `NumberHandling.AllowReadingFromString`, so a 64-bit `seq` may arrive as `"1234"`. Because frames
  are decoded whole, a decoder that threw on that dropped the entire message.
- Transport `status: 2` now maps to `1008 UnsupportedOperation` rather than to whatever the (absent)
  business envelope said, and `status: 1` to `1000 InternalError` with the transport's own message.
- A socket that drops with requests in flight now fails them `1004 Timeout` rather than `1005`:
  `1005` claims the call was never delivered, and the SDK does not know that.
- `JSONValue.decoded(as:)` no longer declares a generic type inside a generic function, which the
  Swift 6 frontend rejects outright on the corelibs platforms.
- `invoke(_:body:as: EmptyBody.self)` now succeeds on an acknowledgement. The gateway omits `data`
  on a reply that has none, and the escape hatch threw `1000 "… returned no payload"` for exactly
  the call its own documentation used as the example — so every write endpoint reached through
  `invoke` reported failure after it had succeeded.

### Added

- **`logStore` and the device log (ADR-003).** `im.diag`, an `ImLogStore` option with
  `.inMemory()` as its default and `.file(at:)` for when you have decided where your users' runtime
  detail may be written — `Documents` and `Library/Caches` differ in backup behaviour, and that is
  your decision rather than the SDK's. `im.log` takes an application's own lines. Every answer
  carries `coveredFromMs` and `volatile` so a support engineer knows what they are reading.
- **`ImCursorStore`, a required constructor argument.** `ImCursorStore.applicationSupport(subdirectory:scope:)`,
  `.file(at:)` and an explicit `.inMemory()` that logs one warning. There is no default: defaulting
  to no persistence is what produced the bug above, and defaulting to *some* persistence would mean
  guessing where an app may write.
- `ImClient.commit(_:seq:)` — monotonic, and the only thing that advances the durable cursor.
  Delivery is at-least-once; applications must be idempotent on `messageId`.
- `ImClient.sessionEvents()` and `ImSessionEvent`: `conversationNeedsReload`,
  `cursorStoreUnavailable`, `cursorsNotPersisted`, `pushTokenNotRegistered`.
- `ImClient.resync()`, for re-running `conn.sync` after re-deriving cursors from the app's own store.
- `ImClient.enterBackground()`, which flushes pending cursor commits on suspend.
- **Push registration.** `ImClient.setPushToken(deviceToken:)` (hex-encodes an APNs token),
  re-registered automatically on every connect, and `ImClient.logout()`, which sends
  `push.unregister` *before* closing the socket. `disconnect()` deliberately never unregisters.
  `im.push.clicked(_:)` closes the delivery funnel from the tap handler; it is the one call in the
  typed surface that swallows a server failure, because APNs reports no delivery and a statistic
  that could fail a notification tap would cost more than the statistic is worth. It still throws on
  cancellation — a `Task` cancelled mid-flight must not report success to whoever cancelled it
  (`CONTRACT.md` §7.5) — so the ordinary call is `try? await`.
- **`conn.reauth`.** A call that comes back `1101 TokenExpired` now renews the token on the open
  socket and retries once, instead of costing a full reconnect.
- **Typed methods for all of tiers 0, 1 and 2 — 51 endpoints**, grouped into namespaces named for
  the target prefix: `im.conn`, `im.msg`, `im.conv`, `im.user`, `im.media`, `im.push`, `im.friend`,
  `im.group`, `im.moderation`. Every method takes one request object named for the server DTO.
- **Tier 3, competitive parity — all 20 endpoints typed**, on the namespaces that already existed:
  `im.msg.pin` `unpin` `pins` `favourite` `unfavourite` `favourites` `burn` `search`
  `receiptDetail`; `im.conv.markUnread`; `im.user.setStatus`; `im.friend.setRemark`;
  `im.group.transfer` `applicationList` `handleApplication` `setRole` `mute` `muteMember`
  `setNickname` `announcement`.
  - Request types `ConversationMessageRequest`, `ReceiptDetailRequest`, `PageRequest`,
    `SearchMessagesRequest`, `MarkUnreadRequest`, `SetStatusRequest`, `SetRemarkRequest`,
    `TransferOwnerRequest`, `HandleApplicationRequest`, `SetRoleRequest`, `MuteGroupRequest`,
    `MuteMemberRequest`, `SetGroupNicknameRequest`, `AnnouncementRequest`; payload types
    `PinnedMessage`, `MessageReceipt`, `GroupApplication`. `msg.pins` reuses
    `ConversationIdRequest` and `group.applicationList` reuses `GroupCursorRequest`, defaulting to an
    empty `groupId` — "every group I manage".
  - **The message id leaves quoted.** `ConversationMessageRequest` and `ReceiptDetailRequest` keep
    an `Int64` property, so `ImMessage.messageId` goes straight in, and write it as a JSON string:
    the server's field is a `string`, and the gateway refuses a JSON number there with `1000`.
    The older `msg.*` requests now do the same; see **Fixed**.
  - **`im.group.setRole` throws before sending** anything but `.member` or `.admin` — `.owner` as
    `1008` (use `group.transfer`, the server's own answer), anything else as `1001` — because the
    server stores any other integer it is given, and `0` escapes a group-wide mute while `4` or more
    outranks the admins.
  - Destructive-when-absent fields carry no default: `SetRemarkRequest.remark`,
    `SetStatusRequest.status`, `SetGroupNicknameRequest.nickname`, `AnnouncementRequest.announcement`
    and `MuteMemberRequest.untilMs` clear or unmute when `nil`, and `HandleApplicationRequest.accept`
    and `SetRoleRequest.role` would reject or demote when absent. Each has to be written at the call
    site.
- Payload types: `UserProfile`, `PresenceState`, `MediaUploadTicket`, `Group`, `GroupMember`,
  `Friend`, `FriendRequest`, `BlockEntry`, `ReportReceipt`, `ConversationSetting`, `MessageOptions`,
  `PushConfig`, and the open enums `MuteMode`, `MessageStatus`, `MessagePriority`,
  `MultiLoginPolicy`, `GroupType`, `GroupRole`, `GroupJoinMode`, `GroupInviteMode`,
  `ApplicationStatus`.
- `ImError.requiresReauth`, the contract's name for the flag previously spelled `isAuthFailure`
  (which stays, deprecated for 2.0).
- The full `ImErrorCode` table, including `1204 PlanExpired`, `1405 EditWindowExpired`,
  `1508 JoinNeedsApproval` and `1701 FileTypeNotAllowed`.
- `ImSdk.version` and `ImSdk.contractVersion`, both surfaced in the `cv` handshake parameter.
- `LICENSE` (Apache-2.0). The express patent grant is what an enterprise buyer's legal review asks
  for and MIT does not answer.

### Changed

- **Source-breaking:** `ImClientOptions.init` now takes `cursorStore` and has no default for it.
- **Source-breaking:** `ImClient.init(connection:maxAutoRepairSeq:)` is now `init(connection:)`; the
  repair limits come from the options the connection was built with.
- **Source-breaking:** `ConversationView.muted` is now `MuteMode` rather than `Int`.
- `ImMessage` gained `threadRootId`, `options`, `status` and `expireAt`; `ConversationView` gained
  `peer`, `group` and `extensions`; `Page` gained `total`.
- The nine flat convenience methods (`send`, `sendText`, `history`, `sync`, `recall`, `react`,
  `setTyping`, `conversations`, `markRead`, `totalUnread`) now delegate to the namespaced surface and
  are deprecated for 2.0. They keep their existing signatures, including `totalUnread() -> Int`;
  `im.conv.unreadTotal()` returns the wire's `Int64`.
- `conv.list` no longer adopts cursors as a side effect. Only the resume path and live delivery touch
  cursor state.
- `cv` now carries this package's version alongside the host app's `clientVersion`.
- The transport compiles on the swift-corelibs platforms (`FoundationNetworking`, `noasync` locks),
  so the suite can run somewhere a Mac is not. No behavioural change on Apple platforms.

### Known gaps

- Tier 4 (34 endpoints: live rooms, service desk, the E2EE key directory, AI streaming and
  translation, scheduling, conversation folders) is reachable through `invoke(_:body:as:)` and is
  not yet typed.
- `evt.messageUpdate` with `kind: "burn"` — what `im.msg.burn` makes the server push — has no typed
  payload yet; read it through `events(_:as:)`.
