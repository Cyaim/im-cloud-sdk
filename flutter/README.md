# cyaim_im

Dart/Flutter client for Cyaim IM Cloud. iOS, Android, Windows, macOS, Linux and web from one
codebase, with no Flutter dependency — the package is plain Dart, so a CLI tool or a server-side
bot uses the same build.

```bash
dart pub add cyaim_im
```

> ### ⚠️ Not published yet — the line above is the *future* install command
>
> As of **2026-08-23** this package has **never been published to any registry**, and the
> repository has **no git tags** (`git tag` returns nothing; the tag-triggered release workflow
> has therefore never run). Running the command above today gets you a **404**, not the SDK.
> Version `0.9.0` is what the manifest declares, not what a registry serves.
>
> **尚未发布**：上面那行是发布之后的安装方式。截至 2026-08-23，本包从未发布到任何仓库，
> 仓库也还没有任何 git tag，现在跑那行命令只会得到 404。
>
> **What works today / 今天真正能用的方式：**
>
> ```yaml
> # pubspec.yaml — a path dependency on a clone of this repository
> dependencies:
>   cyaim_im:
>     path: ../im-cloud-sdk/flutter
> ```
>
> A `git:` dependency with `path: flutter` also resolves, but needs a ref that exists —
> and there are no tags, so it would have to be a branch or a commit sha.
>
> The registry prerequisites still outstanding are listed in
> [`CONTRACT.md` §9.4](../CONTRACT.md).

## Quick start

```dart
import 'package:cyaim_im/cyaim_im.dart';
import 'package:path_provider/path_provider.dart';

// Where cursors survive a process restart. Required, with no default — see "Cursors" below;
// this one argument is the difference between resuming and silently losing offline messages.
final Directory dir = await getApplicationSupportDirectory();
final ImClient im = ImClient(ImOptions(
  endpoint: 'wss://im.example.com',
  appId: 'your-app-id',
  token: await fetchTokenFromYourBackend(),
  deviceId: stableDeviceUuid,
  platform: ImPlatform.android,
  cursorStore: ImCursorStore.file(
    '${dir.path}/cyaim-${ImCursorStore.scopeKey(
      endpoint: 'wss://im.example.com',
      appId: 'your-app-id',
      userId: currentUserId,
    )}.json',
  ),
  onTokenExpired: fetchTokenFromYourBackend,
));

im.messages.listen((ImMessage message) async {
  render(message);                                  // delivery is at-least-once:
  await yourDatabase.upsert(message);               // deduplicate on messageId,
  await im.commit(message.conversationId, message.seq); // then say it is durable
});

im.states.listen((ImConnectionState s) => debugPrint('connection $s'));
im.kicks.listen((ImKickEvent k) { if (k.isTerminal) navigateToLogin(); });
im.errors.listen(reportToCrashlytics);
im.conversationNeedsReload.listen(reloadConversationFromHistory);

await im.connect();
await im.msg.send(ImSendMessageRequest.text('hello', receiverId: 'bob'));
```

`example/main.dart` is the same thing you can actually run:

```bash
dart run example/main.dart --endpoint wss://im.example.com --app-id demo --user alice \
  --token "$IM_TOKEN"
```

## Cursors, and the bug this replaces

**Versions before 0.9.0 lost every message that arrived while the app was closed.** The seq cursor
lived in a private map that died with the process, so each launch reported an empty `convSeqs` to
`conn.sync`, got no gaps back — the server can only diff against what you tell it — and then
adopted the server's newest `maxSeq`. Everything in between fell behind the cursor: never
requested, never delivered, no error, no log line, nothing later that corrected it.

The SDK now keeps **two** cursors per conversation:

| | lives | means | reported to the server |
|---|---|---|---|
| `deliveredSeq` | memory only | highest seq handed to your app in this process | no |
| `committedSeq` | the `ImCursorStore` | highest seq you said you had **durably stored** | yes, as `convSeqs` |

Three rules follow, and they are why the API looks the way it does:

- **You call `commit`, the SDK does not.** A listener returning means the message reached your
  process's memory, which is exactly the state a crash loses. Call `im.commit(conversationId, seq)`
  after your own write completes. It is monotonic, so a lower seq is ignored rather than an error —
  which is also how you re-derive cursors from your own database if you ever need to (before
  `connect()` is fine: for a conversation the SDK has no record of, the commit sets the position,
  and it is written once the store has been read). A `commit` above a hole — a stretch the SDK has
  not managed to fetch yet — is held, and lands when the hole is repaired; the stored cursor never
  steps over a message you have not been handed.
- **Delivery is at-least-once.** A cold start redelivers anything delivered but never committed,
  and a gap repair can hand a message over twice. Be idempotent on `ImMessage.messageId`.
  Within one process, a reconnect does not replay what was already handed to you. An app that never
  commits replays from the adoption point on every cold start, and past 500 messages
  (`maxAutoRepairSeq`) that becomes a whole-conversation reload (`conversationNeedsReload`) instead.
- **The cursor store and your message store have one lifetime.** Whatever destroys one destroys the
  other, cursors first. Clearing messages but keeping cursors leaves an empty conversation that
  will never refill; clearing cursors but keeping messages costs a full re-download. `im.logout()`
  takes `clearCursors:` for exactly this decision, and defaults to `false` — an app that keeps
  messages for a fast re-login keeps the cursors too.
- **One client per store at a time.** `load` and `save` move the whole snapshot, so two live
  clients on one store overwrite each other's entries — the SDK cannot stop that through the store.
  Before switching clients (a re-login, a rebuilt client), finish `await im.logout()` — or
  `await im.flushCursors()` then `await im.disconnect()` — on the old one, and do not call `commit`
  on it after that.

Scope the store by **(endpoint host, appId, userId)** with `ImCursorStore.scopeKey`. Not the device
id: the file is already local to the device, and it is account switching on a shared handset that
hands one user another user's cursors.

Two more things worth wiring up:

```dart
// A mobile OS can stop the process without warning. A debounced commit that never reached disk
// is a duplicate delivery on the next launch — cheap, but free to avoid.
@override
void didChangeAppLifecycleState(AppLifecycleState state) {
  if (state == AppLifecycleState.paused) im.flushCursors();
}
```

If `load()` throws, the SDK does **not** treat it as a fresh install: it raises on `im.errors`,
refuses to adopt, freezes every cursor (`im.cursorsFrozen`) and **writes nothing to the store**. A
failed load and a fresh install are indistinguishable to the adoption branch, and adopting on a
failed load destroys history that is sitting intact in your own database; a write would replace
every stored position with the few this session has seen. `commit` still works, in memory. The
store is not read again in-process; the next cold start reads it, untouched, and repairs from it.

On the **web** there is no filesystem, so `ImCursorStore.file` throws. Implement `ImCursorStore`
over `localStorage` or IndexedDB — it is two methods — or pass `ImCursorStore.inMemory()` and
accept a re-download per tab. `inMemory()` logs one warning saying so, because a silently
non-persisting client is indistinguishable from a working one until a customer reports missing
messages.

## Offline push

The server side of `push.*` has shipped for a while and no client SDK called it, so offline push
was unreachable from any official client. It is wired up now.

**The host app owns token acquisition; the SDK owns token delivery.** Firebase, APNs and every OEM
channel hand the token to the application, not to a library, so this package takes no push plugin
dependency — use whichever one you already have:

```dart
// once at startup, and again whenever the vendor rotates it
await im.push.setToken(ImPushProvider.fcm, await FirebaseMessaging.instance.getToken() ?? '');
FirebaseMessaging.instance.onTokenRefresh.listen(
  (String t) => im.push.setToken(ImPushProvider.fcm, t),
);
```

- `setToken` registers immediately when connected, and again **on every successful connect** — not
  once at install. The vendor may replace a token while the process is frozen and the server has no
  other way to learn it. Re-registering an unchanged token costs no write; the server debounces it.
- **`im.logout()` sends `push.unregister` before closing the socket.** `im.disconnect()` never
  unregisters, and that is the entire point of a push token: a dead socket is precisely the state
  offline push exists to serve. Order matters — after the socket closes there is no authenticated
  channel and the token cannot be removed at all.
- **Android must always send `provider` explicitly.** It fragments across five OEM channels
  (`ImPushProvider.huawei` `xiaomi` `oppo` `vivo` `honor`) and the server cannot guess which one a
  token came from. Empty falls back to the platform default, which is only reliable on iOS.
- If a client dies without unregistering — force-quit, crash, uninstall — its token stays
  registered and the user gets notifications on a device that is gone. Only your backend can clean
  that up: `DELETE /v1/users/{userId}/push-tokens/{deviceId}`. Ship that call, or ship the bug.
- **Call `im.push.clicked()` from the tap handler.** APNs and FCM do not report delivery at all, so
  on most deployments the click is the only evidence a notification ever arrived, and the tenant's
  sent → delivered → clicked funnel is blank without it. Pass the payload's `msgId` when the tap
  gave you one; with nothing at all the server attributes this device's newest delivery. It is the
  one call in the package that swallows its own failure — best-effort statistics that nothing in
  your app waits on, and firing it without `await` must not become an unhandled asynchronous error.

**Notification text is set by your server, not by this SDK.** A message sent from here whose
`options.pushConfig` has a non-empty `title` or `body` is refused with `1103` (`ImErrorCode.forbidden`). That text
would replace the notification template that names the sender, and moderation never reads it.
Leave both empty and the recipient's notification is built from the message itself; `sound`,
`channelId`, `badgeCount` and `payload` stay open to clients. For custom text ("your order has
shipped"), send the message from your backend through `/v1` or the server SDK, which may set them.
The same rule, also `1103`, refuses an image, voice, video or file message with `persistent: false`
or `onlineOnly: true` while the app moderates content. See CONTRACT.md §2.

## What this SDK does that a hand-rolled client usually does not

**Reconnects without stampeding.** A gateway is stateful, so a rolling update drops every socket on
the node being replaced — and every one of those clients reconnects at the same instant. Delays here
use full jitter (a uniform random draw from `0..ceiling`, ceiling doubling to 30s) rather than a
fixed backoff, because that is what actually de-synchronises a fleet. A fixed or lightly-jittered
backoff reconnects the whole node's worth of clients in the same second, at the service that has
just come back up.

**Tells "you were kicked" apart from "the network died".** They look identical at the socket level
and need opposite responses. The server closes with a reason of `im-kick:{Reason}`; the SDK stops
reconnecting for terminal reasons (another device took over, banned, revoked) and asks
`onTokenExpired` for a fresh token when the reason is expiry. A refused handshake — a 401, a captive
portal — never produces a close frame at all, so it is caught separately and retried.

**Repairs gaps in the message stream, and pages while it does.** When an arriving message skips a
number the client pulls the missing range with `msg.sync` before delivering it, so a conversation
never jumps forward and then fills in behind. Both loops page properly: `conn.sync` until `hasMore`
is false (a user with more than 200 conversations otherwise gets gaps reported for the first page
only), and `msg.sync` until *it* says it is done (the server clamps a range to 500 messages and
computes `hasMore` on the raw window, so a page can be short — even empty — with more behind it).
`conversationCursor` only advances once a run has read every page and every repair it started has
settled. The acknowledgement of your own send counts as an arriving message: if it skips a number,
the messages below it are fetched and delivered first. A repair that fails is retried on the same
socket — after 1 s, doubling to 30 s, ±20 % — without waiting for a reconnect; one the server
refuses for good (you are no longer in the group, say) is skipped exactly like an oversized gap and
reported through `conversationNeedsReload`; one refused with `1100`–`1102`, `1201`, `2101` or
`2102` (a token, an operator or a payment cures it, and the messages are still there) is left for
the next connect. The retry has no attempt limit; when it reaches the 30 s ceiling `errors` hears
about it once. A cursor-store write that fails is retried on its own timer (and reported each
time) until it succeeds or the client disconnects.

**Knows when it gave up.** Past `maxAutoRepairSeq` (default 500) the SDK does not backfill: it
advances the cursor past the hole, commits, and raises `conversationNeedsReload`. Both halves
matter. Without the cursor advance every later message looks like a gap over a range you already
declined; without the event the UI keeps a hole nothing will ever mention. Listen to it.

**Renews a token without dropping the socket.** `conn.reauth` costs one frame; a reconnect costs a
handshake and a resume, on the flaky network where tokens tend to expire in the first place.

**Deduplicates sends.** `clientMsgId` is generated automatically if you do not supply one, so a
retry after a timeout returns the original result instead of sending twice. Check
`ImSendResult.deduplicated` if you want to know it happened; getting `true` back is idempotency
working, not a failure.

**Fails fast when offline.** A request issued on a closed socket throws
`ImException(ImErrorCode.connectionLost)` immediately instead of queueing. A chat client that
silently buffers sends produces messages that arrive minutes later with no explanation, by which
time the user has retyped them. You know whether a message is still worth sending; the SDK does not.

## The typed surface

Namespaces are named exactly for the endpoint prefix, and each method is the endpoint's method part
with no synonyms — so `im.group.memberList(…)` is `group.memberList` and a bug report naming an
endpoint greps straight to the call.

| Namespace | Methods |
|---|---|
| `im.conn` | `heartbeat` `reauth` `sync` |
| `im.msg` | `send` `sync` `history` `recall` `delete` `typing` `edit` `forward` `react` `receipt` · `pin` `unpin` `pins` `favourite` `unfavourite` `favourites` `burn` `search` `receiptDetail` — and T4's `streamBegin` `streamAppend` `streamComplete` `streamAbort`, `schedule` `scheduled` `cancelScheduled` and `translate` (see below) |
| `im.conv` | `list` `get` `read` `unreadTotal` `setting` `delete` `clear` · `markUnread` — and T4's `folders` `upsertFolder` `deleteFolder` (see below) |
| `im.user` | `me` `profile` `batchProfile` `updateProfile` `presence` `subscribePresence` `unsubscribePresence` · `setStatus` |
| `im.friend` | `list` `add` `handleRequest` `requestList` `delete` `blockList` `block` `unblock` · `setRemark` |
| `im.group` | `create` `info` `update` `dismiss` `memberList` `joined` `invite` `kick` `quit` `join` · `transfer` `applicationList` `handleApplication` `setRole` `mute` `muteMember` `setNickname` `announcement` |
| `im.media` | `uploadTicket` `downloadUrl` |
| `im.push` | `register` `unregister` `clicked` · plus `setToken` / `clearToken` for the lifecycle above |
| `im.moderation` | `report` |
| `im.diag` | `logRequests` `logUploaded` — the client drives both; ordinary applications never call them |
| `im.desk` | `request` `accept` `transfer` `close` `status` `queue` `rate` `canned` `suggest` — T4, the customer-service desk |
| `im.room` | `join` `quit` `send` `onlineCount` `memberList` `mute` `kick` — T4, chat rooms (see below) |
| `im.keys` | `publish` `upload` `remaining` `claim` `devices` `revoke` `safetyNumber` — T4, the end-to-end-encryption key directory (see below) |

That is contract tiers **T0, T1, T2 and T3 complete** — session floor, 1:1 chat MVP, social graph
and groups, and competitive parity — plus the nine `desk.*`, seven `room.*` and four `msg.stream*`
of T4, its three scheduled-message calls, three folder calls, `msg.translate` and the seven `keys.*`
of the key directory: all 107 of the server's endpoints. The names after the `·` are T3. Every
method takes exactly one request object named for the server DTO, so the
server adding an optional field stays additive instead of breaking your call sites.

The desk has two audiences and the session decides which one you are: `request` and `rate` are the
customer's, the rest an agent's, `close` either side's; the conversation itself is an ordinary chat
with the desk account. `ImDeskTransferRequest` has only the `.agent`, `.skill` and `.queue`
constructors, so exactly one target goes out; an `ImDeskCloseRequest` with `inviteRating` left null
still invites a rating; `ImDeskStatusRequest` is also the heartbeat, so send it on a timer;
`ImDeskSession.endReason` is a string where `state` is an integer. `im.deskEvents` decodes
`evt.desk` into `ImDeskEvent`.

### Desk notices (1801–1807) and the context keys

The notices a customer sees — queued, assigned, transferred, closed, requeued, abandoned, "please
rate us" — arrive as **ordinary messages** in `im.messages`, so they sit in history and in sync in
the right place. Ask `readDeskNotification` first and fall through to your chat rendering when it
answers null:

```dart
im.messages.listen((ImMessage message) {
  final ImDeskNotification? notice = readDeskNotification(message);
  if (notice == null) return renderChat(message);

  final String line = switch (notice) {
    ImDeskQueuedNotification() => 'You are in the queue',
    ImDeskAssignedNotification(:final String? agentId) => '$agentId is with you now',
    ImDeskTransferredNotification() => 'Handed to a colleague',
    ImDeskClosedNotification(:final String? resolution) => 'Closed${resolution == null ? '' : ': $resolution'}',
    ImDeskRequeuedNotification() => 'We are finding someone else for you',
    ImDeskAbandonedNotification(:final int waitedSeconds) => 'Nobody could take it after ${waitedSeconds}s',
    ImDeskRatingRequestedNotification() => 'How did we do?', // answer with im.desk.rate
  };
  renderNotice(line);
});
```

`ImDeskNotification` is sealed, so that `switch` needs no default; each subtype also carries its
`code` (`ImDeskNotificationCode`). The reader answers only when `contentType` is
`ImMessageContentType.notification` **and** `content['code']` is 1801–1807: the same seven numbers
are account error codes elsewhere on this platform, so a bare code check would one day draw "your
account is locked" onto a support transcript. It never throws, and reads as TypeScript's
`readDeskNotification` does: a member of the wrong kind reads as its default (an id as `''`, a
string as null, a count as 0, `askResolved` true only for the JSON `true`, non-string `starTags`
skipped), an empty `agentId` is none, and `code` / `waitedSeconds` / `windowHours` may arrive quoted.
The handover note of a transfer is internal and is never in the 1803 line.

`ImDeskContextKeys` names the keys the engine recognises in `ImDeskRequest.context` —
`desk.channel`, `desk.visitorId`, `desk.deskId`, `desk.groupId`, `origin` (`bot` for a bot handoff),
`desk.page`, `desk.visitorName`, `desk.visitorEmail`. It copies those out and leaves every other key
in the context for the workbench, so your own keys travel too:

```dart
await im.desk.request(const ImDeskRequest(
  skill: 'billing',
  context: <String, Object?>{ImDeskContextKeys.channel: 'app', ImDeskContextKeys.page: '/orders/42', 'orderId': '42'},
));
```

### Chat rooms — best-effort, `seq` 0, never repaired

A room (a live-stream room, a broadcast hall) trades persistence for scale, and the rule that
follows is the one an integrator cannot guess from the signatures: **a room message carries `seq`
0 and bypasses gap repair entirely.** It arrives on `im.messages` like any message, with
`conversationId` `r_<roomId>` and `conversationType` `ImConversationType.chatRoom`; it is never
stored, never fetched again by `msg.sync`, and never moves a cursor — this package does not enqueue
it behind a repair, does not mark it delivered, and `im.room.send` does not write a cursor from its
result, whose `seq` is always 0. A frame lost to a bad network is gone; deduplicate on `messageId`.

```dart
final ImRoomJoinResult joined = await im.room.join(const ImRoomIdRequest(roomId: 'live-1'));
render(joined.recent);                       // the ring buffer, oldest first; not replayed on messages

im.messages
    .where((ImMessage m) => ImRoom.roomIdOf(m.conversationId) == 'live-1')
    .listen(render);                         // seq 0, best-effort

await im.room.send(ImRoomSendRequest.text('live-1', '🌹', priority: ImMessagePriority.low));

im.roomEvents.listen((ImRoomEvent e) {       // room.muted / room.kicked / room.destroyed, from evt.system
  if (e.event == ImRoomEvent.kicked && e.userId == myUserId) leaveRoomScreen();
});
```

- **Membership belongs to the connection.** After a reconnect, call `room.join` again; the package
  does not rejoin by itself.
- **Rooms are created and destroyed by the tenant's backend** (`POST /v1/rooms`,
  `DELETE /v1/rooms/{id}`); there is no socket call for either. An unknown or destroyed room is
  `1600` from `room.join`, `room.send`, `room.mute` and `room.kick`; `room.onlineCount` answers 0
  and `room.memberList` an empty sample (the server skips the existence check on both), and
  `room.quit` never fails. A viewer counter that polls `onlineCount` will not notice a destroyed
  room — listen for `room.destroyed` instead.
- `room.send` takes an `ImRoomMessage`, nested under `message`: the members of `msg.send`'s
  request a room actually reads — `clientMsgId` (required; generated when omitted), `contentType`,
  `content`, the mentions, `sendTime`, `extensions` and a `priority` (sent as `options.priority`).
  There is no address, quote or thread member, as in the TypeScript and Kotlin SDKs. A room over its
  budget sheds `ImMessagePriority.low` first (`1003`), so send gifts and emotes low. Not joined (or
  kicked) is `1602`, a muted member `1506`, everyone but owner and admins during a room-wide mute
  `1603`.
- `ImRoomMuteRequest` both mutes and unmutes: a future `untilMs` mutes until then, null unmutes —
  which is why `untilMs` must be passed even though it is nullable, and why `.unmute` exists.
  `userId` null means the whole room. Only the owner or an admin may mute or kick (`1103`), and
  never the owner (`1511`).
- `room.memberList` returns a **sample** of user ids, one shard per page — not the roster.
- `im.roomEvents` keeps only `evt.system` events whose name starts with `room.`, so the device-log
  request on the same target is left to the client. A `room.` event this build does not type is
  delivered with its `body` intact.

### Streaming replies — fragments are not messages; the finished stream is

An AI assistant (or any generator) types its reply out while it produces it. The platform calls no
model: the producer opens a stream, appends fragments, and completes it. Anyone who may `msg.send`
in a conversation may stream into it, as themselves; there is no app setting or add-on behind it.
Single chats (self-chat included) and groups of up to 200 members only — a chat room, system or
assistant conversation is `1008`.

**Sender** — the four calls are `msg.*` endpoints, so they are on `im.msg` under their own names;
`ImStreamWriter` holds the stream id for you:

```dart
final ImStreamWriter writer = await ImStreamWriter.begin(im.msg, ImBeginStreamRequest(
  receiverId: 'bob',                                   // or conversationId / groupId, as for msg.send
  placeholder: <String, dynamic>{'name': 'Assistant'}, // drawn by the receivers before the first token
));
for (final String token in tokens) {
  await writer.append(token);                          // one at a time: the server numbers by arrival
}
final ImSendResult sent = await writer.complete();     // or writer.abort('the user pressed stop')
```

- `clientMsgId` is the idempotency key of the **finished message**, required by the server (`1001`)
  and generated here when you leave it out. Keep it: if complete is rejected, re-sending the text as
  an ordinary `msg.send` with the same key gives the one message, not a duplicate.
- `options` are checked at **begin**: a client may not set `pushConfig.title` / `body` (`1103`), nor
  stream unstored media (`persistent: false` / `onlineOnly` image, voice, video or file) while the app
  moderates (`1103`). The begin-time refusals are `msg.send`'s (`1104`, `1408`, `1303`, `1302`,
  `1500`, `1501`, `1503`, `1506`, `1505`); `1003` past 60 begins a minute.
- `append`: up to 4096 characters per fragment and 16384 in all (less on an app with a small
  message size), else `1401` — **and the stream stays open**, so abort or complete it. `1003` past
  100 appends a second. An empty fragment is accepted and dropped.
- `complete` with no `content` stores `{"text": <every fragment, joined>}`; with `content` it stores
  that instead. It returns `msg.send`'s result and can fail as `msg.send` does — the stream is over
  either way. A second complete or abort, or any call after the idle limit, is `1002`; another
  producer's stream id is `1103`.
- A stream with no append for `idleTimeoutSeconds` (30) is abandoned by the server 30–60 seconds
  after the last append: the receivers get an aborted frame and no message is stored. There is no
  limit on total length, only on pauses. Abort rather than going quiet.

**Receiver** — `im.streamEvents` decodes `evt.stream` into `ImStreamEvent`; `ImStreamAssembler`
puts the frames back together:

```dart
im.streamEvents.transform(ImStreamAssembler()).listen((ImStreamState s) {
  switch (s.status) {
    case ImStreamStatus.streaming: drawPlaceholder(s.streamId, s.placeholder, s.text);
    case ImStreamStatus.completed: replaceWithMessage(s.streamId, s.messageId!); // from im.messages
    case ImStreamStatus.aborted:   dropPlaceholder(s.streamId, s.abortReason);
  }
});
```

- Frames are numbered 0 (the opening frame: no text, the `placeholder`), 1, 2, … (fragments), and
  the terminal frame is one past the last fragment: done, with `messageId` and `seq` when the stream
  became a message, with `abortReason` when it did not (aborted, idle, or refused by the send
  pipeline). Every frame goes to the participants online at that moment, the producer's own
  connections included.
- **Fragments are not messages**: no seq, never stored, never repaired, never in `msg.sync`, and
  they move no cursor — `streamEvents` is a separate target and never touches the message path.
  Fragments travel at low priority, so the server drops them under backpressure, and the opening
  frame, terminal frame and finished message can overtake queued ones. The assembler orders by
  index, ignores duplicates, lets a late fragment fill in a finished stream, and counts holes
  (`hasGap`, `missingFragments`) **without repairing them**. On a hole, a midway join (no opening
  frame) or after being offline, wait for the message.
- **The finished stream is an ordinary message**: it arrives on `im.messages` with a real seq, the
  begin call's `clientMsgId` and `sendTime` = when the stream started, and goes through the normal
  cursor and gap-repair path like any other — the producer's own devices get it too. It may come
  before or after the terminal frame; match the two on `messageId`. Render the message, not the
  assembled text: a producer may have completed with different content.
- A stream whose terminal frame was lost with the connection stays `streaming` in the assembler (the
  server does not replay frames); call `forget` / `clear` when you stop drawing it.

### Scheduled messages, folders and translation

None of these calls is followed by an event: creating, cancelling or sending a schedule, and saving or
deleting a folder, push nothing to the caller's other devices — they see the change by listing
again. No add-on or app setting gates schedules or folders; translation is gated twice (below).

**Scheduled messages** — `im.msg.schedule` / `scheduled` / `cancelScheduled`.

```dart
final ImScheduledMessage s = await im.msg.schedule(ImScheduleRequest.text(
  'Stand-up in five',
  sendAt: DateTime.now().add(const Duration(minutes: 30)).millisecondsSinceEpoch,
  groupId: 'team',
));
// later, before it fires:
await im.msg.cancelScheduled(ImScheduleIdRequest(scheduleId: s.scheduleId));
```

- `ImScheduleRequest` is **flat** — the message's members beside `sendAt` — and carries no `options`
  and no `sendTime`: the server's `ScheduleRequest` has neither. Address it like `msg.send`
  (`conversationId`, else `groupId`, else `receiverId`). `clientMsgId` is optional and not generated
  here; without one the server uses `sch-<scheduleId>`.
- **Limits** (the deployment's `IM:Extras`, defaults): `sendAt` at least **10 seconds** and at most
  **90 days** ahead (`1001`); empty content `1001`; `1003` past **120** schedules per user per hour;
  `1006` with **100** already pending. **`msg.schedule` is not idempotent**: repeating one whose reply
  was lost makes a second schedule — list before retrying.
- **Firing granularity**: the scheduler sweeps every **15 seconds** by default, so the message goes
  out on the first sweep at or after `sendAt` — up to that much late, never early. The receiver gets
  an ordinary `evt.message` with a normal seq on `im.messages`; the sender's other devices get it
  through self-sync.
- **There is no state field.** `ImScheduledMessage.state` reads it: `pending` (no `messageId`, no
  `error`), `sent` (`messageId` set), `cancelled` (`error` is `"cancelled by sender"`), `failed` (any
  other `error`). Settled schedules **stay in `msg.scheduled` for about 48 hours** — a cancelled one is
  still listed, as cancelled. `msg.cancelScheduled` is `1002` for an unknown id and `1006` when
  nothing is left to cancel — already being sent, already cancelled, or already sent or failed (only
  the message differs); a sent one is taken back with `msg.recall`.

**Folders** — `im.conv.folders` / `upsertFolder` / `deleteFolder`. A folder holds **tags, not
conversations**: file a conversation by tagging it (`im.conv.setting` with
`ImConversationSetting(tags: …)`), and filter `conv.list` by the folder's `tags`, `unreadOnly` and
`types` yourself.

- Every tag in a folder must already be on one of your conversations, or the save is `1001` naming
  the unknown ones. At most **20** folders (`1006`), **16** tags each (`1001`), names up to **64**
  characters (longer is cut; blank is `1001`).
- **`upsertFolder` replaces the whole folder** — a rename that sends only the name clears the tags.
  `ImUpsertFolderRequest.edit(folder, name: …)` keeps every member you do not change.
- Without a `folderId` the server allocates one, so a retried create makes a second folder; choose
  the id yourself (1–64 letters, digits, `-`, `_`, `.`) and the create is safe to repeat.
- `conv.folders` is a plain list, already sorted by `order` then name. `deleteFolder` removes the
  folder only — its conversations keep their tags — and is `1002` for a folder you do not have.

**Translation** — `im.msg.translate`. Messages you can already read, in one conversation, into one
BCP-47 language; up to **50** ids a call, **60** calls a minute per user.

```dart
try {
  final ImTranslationResult r = await im.msg.translate(ImTranslateRequest(
    conversationId: conversationId,
    messageIds: <String>[message.messageId],
    targetLanguage: 'zh-CN',
  ));
  for (final ImTranslatedMessage item in r.items) {
    // item.text, or item.error for this one message
  }
} on ImException catch (e) {
  if (e.code == ImErrorCode.featureNotEnabled || e.code == ImErrorCode.planExpired) {
    // hide the button for now; do not latch it
  }
}
```

- **A deployment without translation answers with a refusal, not a crash**: `1204` when the plan
  lacks the translation add-on (Enterprise and up, or a trial), then `1203` when it has it but no
  translation provider is configured — each an `ImException` carrying the code and the server's
  message. Both can change at runtime, so do not remember them.
- **A success can carry failures**: each message stands alone in `items`, with `text` or with an
  `error`; the call fails as a whole only when not one message could be translated.

### Key directory (end-to-end encryption)

`im.keys` is the directory an end-to-end-encrypted client publishes its public keys to and fetches
a peer's from. **This SDK performs no cryptography**: generating keys, signing the signed prekey,
X3DH and encrypting messages are your crypto library's. Every key, prekey and signature is an
opaque string in **standard base64** (base64url is refused) that goes out and comes back
**unchanged** — the server compares identity keys and builds the safety number from the strings
themselves, so never re-encode one. Do not log them.

```dart
// This device, at first login (and again to rotate the signed prekey):
await im.keys.publish(ImPublishKeysRequest(
  identityKey: identityKeyB64,
  signedPreKey: ImSignedPreKey(keyId: 'spk-1', publicKey: spkB64, signature: spkSignatureB64),
  oneTimePreKeys: <ImOneTimePreKey>[for (final k in fresh) ImOneTimePreKey(keyId: k.id, publicKey: k.b64)],
));
if (await im.keys.remaining() < 20) await im.keys.upload(ImUploadOneTimeKeysRequest(keys: more));

// Opening a session with a peer: one ciphertext per device.
for (final ImDeviceKeyInfo device in await im.keys.devices(ImDeviceKeysRequest(userId: peer))) {
  final ImPreKeyBundle bundle =
      await im.keys.claim(ImClaimBundleRequest(userId: peer, deviceId: device.deviceId));
  // bundle.oneTimePreKey is null when that device's pool was empty
}

final String safety = await im.keys.safetyNumber(ImSafetyNumberRequest(peerUserId: peer));
```

- **`keys.claim` consumes a one-time prekey.** It is a write that looks like a read: each claim
  removes one key from the peer device's pool (oldest first), so `remaining` drops by one. Never
  prefetch it and never retry it after a timeout. On an empty pool the claim still succeeds, with
  `oneTimePreKey` null.
- **`keys.publish` replaces, `keys.upload` appends.** Publishing again replaces the identity key,
  signed prekey and algorithm and keeps the one-time pool, adding the new keys to it — unless the
  identity key changed, which deletes the old pool first. The device and platform are always the
  connection's; there is no field for them. `upload` adds to this device's pool, and is `1002` before
  the device has published.
- **Limits**: 100 one-time keys per call and per device (the oldest are kept), 10 devices per user
  (`1202` for an 11th), keys kept 180 days. One-time keys with a blank or repeated id, or a public
  key that is not base64, are dropped silently. A bad signature or an identity key that does not fit
  the algorithm is `1001`; an unknown algorithm `1008`.
- **`keys.revoke` needs a device id** (one of your own; blank is `1001`, never "this device"), and
  revoking an unknown device succeeds. Afterwards a claim on it is `1002`, it is gone from `devices`,
  and the safety number changes.
- **`keys.safetyNumber`** is 12 groups of 5 digits, the same from both sides; it changes when either
  side adds or revokes a device or changes an identity key. `1002` when either side has no keys.
- **No event follows any of these calls** — a revoke, an identity change or a low pool push nothing;
  call `devices`, `safetyNumber` or `remaining` again.
- **`keys.*` is callable whether or not the app's `e2ee.enabled` is set**: no add-on, plan or app
  setting gates the directory.

### Tier T3 — what the signatures do not say

Every T3 method carries its full list of refusals in its doc comment. These are the ones that bite:

- **Message ids leave as strings, and the server insists.** The T3 request bodies declare
  `messageId` as a string server-side, and the socket refuses a JSON number for one with an opaque
  `1000` rather than a `1001` naming the field. The id types here are `String` for that reason and
  for the older one — a snowflake does not survive a web `int`.
- **`msg.search` is off unless the tenant turned it on** (`1203`), needs the search add-on (`1204`),
  and is rate limited per user (`1003`, 30 a minute by default) **before** either check — so calls
  against a tenant with search off still spend the budget. Debounce search-as-you-type.
- **`msg.receiptDetail`'s `totalCount` includes the sender**; `readUserIds` never does. Fully read is
  `readCount == totalCount - 1`. The read itself has no size cap: in groups above the tenant's
  receipt limit it is `msg.receipt` that refuses, so nothing is recorded to read.
- **`group.mute` with an `untilMs` in the past mutes indefinitely**, while `group.muteMember` with one
  in the past unmutes. `mute` and `conv.markUnread`'s `unread` both default to `true`, and this
  package always sends them.
- **`group.setRole` asserts `member` or `admin`.** The server refuses `owner` but stores any other
  integer, and `0` or `4` are privilege bugs rather than roles.
- **`group.applicationList` returns every status**, not only pending — filter on `status` yourself.
  Called with no argument it lists across every group you manage.
- **`friend.setRemark` without `remark` clears the remark**, while leaving out `tags` keeps them.

Client-side members:

| Member | Purpose |
|---|---|
| `connect()` / `disconnect()` / `logout()` / `dispose()` | Lifecycle. `logout` unregisters push first |
| `messages` | `Stream<ImMessage>` — in seq order per conversation, gaps repaired |
| `commit(conversationId, seq)` | You stored it durably; advance the persisted cursor |
| `conversationNeedsReload` | `Stream<String>` — a gap the SDK deliberately did not backfill |
| `errors` | `Stream<ImException>` — session failures nothing else is awaiting |
| `states` / `kicks` | Connection state; server-ended sessions (`isTerminal`) |
| `events(target)` | `Stream<Map<String, dynamic>>` for any other server event (`evt.typing`, `evt.read`, `evt.group`, …) |
| `deliveredSeq` / `committedSeq` / `cursors` / `flushCursors()` | Cursor inspection and flushing |
| `invoke<T>(target, body, [cancel])` | Any endpoint not yet in the typed surface |

`events(target)` subscribes lazily and tears the subscription down when the last listener leaves, so
a screen that stops listening stops costing anything.

### `invoke` — the escape hatch

107 endpoints and five release trains mean the typed surface will always trail the server. `invoke`
is the difference between "wait for the next SDK release" and "ship on Friday". It shares one code
path with every typed method — same timeouts, same cancellation, same error mapping — and it never
touches a cursor.

```dart
// Any target by name, e.g. one the server gained after this release. Shown with
// keys.remaining, which im.keys.remaining() also covers:
final int left = await im.invoke<int>('keys.remaining', <String, Object?>{
  'deviceId': deviceId,
});
```

### Cancelling

Dart futures are not cancellable and this package takes no `package:async` dependency, so
cancellation is an explicit token — the trailing argument on every typed call.

```dart
final ImCancelToken token = ImCancelToken();
final Future<ImPage<ImMessage>> page = im.msg.history(request, token);
// …the user leaves the screen
token.cancel();
```

Cancelling abandons the reply and removes the pending entry. **It does not cancel the server-side
effect** — a cancelled `msg.send` may well have sent the message, which is what `clientMsgId`
idempotency is for. It raises `ImCancelledException`, never an `ImException` with an invented code,
so it does not land in the same `catch` as a rate limit.

### Single-chat ids

A single chat's id is fixed by its two users, so it can be built from them alone — to open the
chat's history or look it up with `conv.get` before you hold a message from it:

```dart
singleConversationId('bob', 'alice');     // 's_alice_bob'
singleConversationId('u_alice', 'u_bob'); // 's_u~1alice_u~1bob'
```

The rule is `'s_' + enc(A) + '_' + enc(B)`: the two **raw** user ids ordered by UTF-16 code unit,
each with `~` written `~0` and `_` written `~1`, so the one `_` after the prefix is the separator and
every id names exactly one pair. Which end you pass first does not matter. **Do not join the ids
yourself**: `'s_${a}_$b'` is right only while neither id contains `_` or `~`; past that, the id it
gives is malformed (the server answers `1001`) or names a different pair. The rule is shared with
the server and the other SDKs through `single-chat-id-vectors.json` at the root of the SDK
repository, which `test/single_chat_id_test.dart` reads.

## Errors

Every failure is an `ImException` carrying `code`, `message`, `traceId`, `target`, `isRetryable`
and `requiresReauth`. **Branch on `code`, never on message text.** Quote `traceId` and `target` in a
support ticket and the server-side log line can be found in one query.

```dart
try {
  await im.msg.send(request);
} on ImException catch (e) {
  switch (e.code) {
    case ImErrorCode.rateLimited:       // 1003 — back off and say so in the UI
    case ImErrorCode.quotaExceeded:     // 1202 — tenant billing; never retry
    case ImErrorCode.featureNotEnabled: // 1203 — switched off *right now*, may come back
    case ImErrorCode.moderationRejected:
  }
}
```

- `isRetryable` is exactly `1000` `1003` `1004` `1005`, and the same four in all five SDKs.
  Everything else is terminal. **The SDK never auto-retries a business call** — it retries the
  connection and its own gap repair, and lets you decide the rest.
- Never latch `1203 FeatureNotEnabled` locally. A tenant can flip the flag at runtime, and a client
  that remembers "typing is off" stays broken until the app restarts.
- `status: 2` — the deployment has no such endpoint — is `1008 UnsupportedOperation`, not
  `1002 NotFound`. That is the signal you get from an SDK newer than a private-deployment server.

## Notes

- **Never put an AppSecret in client code.** The client only ever holds a short-lived user token
  minted by your backend. This SDK never calls the `/v1` REST API; that is your backend's surface.
- `deviceId` must be stable for a given installation. The multi-device policy uses it to tell a
  reconnect apart from a second device, and a random value per launch will make users kick
  themselves offline.
- Order messages by `seq`, never by timestamp. Client clocks are wrong and arrival order is not
  send order. A `seq` of `0` means the message was never persisted (typing, presence, chat-room
  traffic) — deliver it, but never let it move a cursor.
- **On web, `messageId` is a JS double.** Ids beyond 2^53 lose precision there. Compare messages by
  `(conversationId, seq)` or by `clientMsgId` in code that must run in a browser.
- Unknown enum values keep their raw number rather than collapsing to a default member, so the
  server can ship a new content type without waiting for your app to update.
- Supply your own transport with `socketFactory` if the host app already multiplexes a socket, sits
  behind a proxy, or needs the WebSocket created on a particular isolate. It is also how the tests
  make a socket die on command.
- `ImSdk.contractVersion` is the client contract this build implements — the same number in all five
  SDKs — and `ImSdk.packageVersion` is this pub.dev release, which also goes on the wire as the
  handshake's `cv`. A support ticket carries both without anyone having to ask.

## Testing

```bash
dart pub get
dart test
```

282 cases, no Flutter toolchain required — the suite runs under the plain Dart SDK, which is worth
preserving. It drives a fake socket, because every behaviour worth testing here is defined by what
happens when a socket dies and a real one cannot be made to die on cue. The 26 conformance cases
from `sdk/CONTRACT.md` §10 are named and numbered in `test/cursor_test.dart`, `test/push_test.dart`,
`test/error_test.dart` and `test/ordering_test.dart`; K1–K11 and P1–P10 carry the same names as in
the other four SDKs, in `test/delivery_rules_test.dart` and `test/repair_outcomes_test.dart`; the backoff is checked statistically, because
5000 draws is the only honest way to tell full jitter from a fixed delay.

`test/t3_test.dart` pins every T3 request body on the wire — key set, values and JSON kind —
because a field of the wrong kind is what the server's socket binder turns into an unexplained
`1000`; it also drives all twenty T3 methods and compares the targets that reach the wire with the
inventory's own T3 list, so "T3 is complete" is something the suite can fail on.
