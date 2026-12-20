/// The typed surface, grouped into namespaces named exactly for the endpoint prefix.
///
/// 107 flat methods on one object is not an API, it is a scroll bar. `im.msg.recall(…)` is
/// `msg.recall`; `im.group.memberList(…)` is `group.memberList`. A reader who knows the endpoint
/// name knows the call without a lookup table, and — the part that matters at support time — a
/// bug report naming an endpoint can be grepped straight to the method.
///
/// **The method name is the endpoint's method part. No synonyms.** `msg.cancelScheduled` becomes
/// `cancelScheduled`, never `unschedule`, however much better that reads. See `sdk/CONTRACT.md`
/// §4.2. The nine flat convenience methods on [ImClient] are the only permitted exception, and
/// they are frozen legacy.
///
/// Every method here is a thin wrapper that builds a body and calls the same internal `request`
/// that [ImClient.invoke] does (§8.1). If they were not one code path they would drift on
/// timeouts, cancellation, error mapping and metrics — and the drift would be found by a customer.
///
/// 命名空间与端点前缀一一对应，方法名就是端点的方法部分，不取同义词；
/// 所有方法与 invoke() 走同一条内部请求路径。
library;

import 'dart:async';

import 'cancel.dart';
import 'desk.dart';
import 'device_logs.dart';
import 'extras.dart';
import 'json.dart';
import 'keys.dart';
import 'logging.dart';
import 'models.dart';
import 'protocol.dart';
import 'requests.dart';
import 'room.dart';
import 'streaming.dart';

/// What a namespace needs from the connection, and nothing more.
///
/// An interface rather than a direct dependency on `ImConnection` so the namespaces stay testable
/// on their own, and so the escape hatch and the typed surface provably share one implementation.
abstract interface class ImRequester {
  /// Sends [target] with [body] and returns the unwrapped `ApiResult.data`.
  ///
  /// Throws [ImException] for any non-zero business code and for a transport failure;
  /// [ImCancelledException] when [cancel] fires.
  Future<T> request<T>(String target, [Object? body, ImCancelToken? cancel]);
}

/// Shared plumbing: every namespace decodes `data` itself rather than casting, because the JSON
/// policy lets a `long` arrive as a string and a null field arrive as no field at all.
abstract base class _Namespace {
  const _Namespace(this.requester);

  final ImRequester requester;

  Future<Object?> rawData(String target, [Object? body, ImCancelToken? cancel]) =>
      requester.request<Object?>(target, body, cancel);

  /// An endpoint whose `ApiResult` carries no payload.
  Future<void> sendUnit(String target, [Object? body, ImCancelToken? cancel]) async {
    await requester.request<Object?>(target, body, cancel);
  }

  Future<T> decodeOne<T>(
    String target,
    Object? body,
    ImCancelToken? cancel,
    T Function(Map<String, dynamic>) decode,
  ) async =>
      decode(imMap(await rawData(target, body, cancel)));

  Future<List<T>> decodeList<T>(
    String target,
    Object? body,
    ImCancelToken? cancel,
    T Function(Map<String, dynamic>) decode,
  ) async =>
      imList<T>(await rawData(target, body, cancel), decode);

  Future<ImPage<T>> decodePage<T>(
    String target,
    Object? body,
    ImCancelToken? cancel,
    T Function(Map<String, dynamic>) decode,
  ) async =>
      ImPage<T>.fromJson(imMap(await rawData(target, body, cancel)), decode);
}

// ---------------------------------------------------------------------------- conn (T0)

/// `conn.*` — transport lifecycle. An SDK missing one of these is broken, not incomplete.
final class ImConnApi extends _Namespace {
  const ImConnApi(super.requester);

  /// `conn.heartbeat`. Keeps the session alive and, on the server side, heals it: a beat that
  /// finds no routing entry re-registers this connection and republishes presence.
  ///
  /// [ImClient] beats on its own at the cadence the server reports. Call this directly only for a
  /// diagnostics screen — [ImHeartbeatResult.connectionId] and [ImHeartbeatResult.nodeId] are what
  /// turn a support ticket into one query.
  Future<ImHeartbeatResult> heartbeat([ImCancelToken? cancel]) =>
      decodeOne('conn.heartbeat', null, cancel, ImHeartbeatResult.fromJson);

  /// `conn.reauth`. Swaps in a fresh token **without dropping the socket**.
  ///
  /// This is the whole point of T0: on a flaky network, a reconnect is precisely what you were
  /// trying to avoid, and a token expiry should not cost one. [ImClient] calls this itself when a
  /// request comes back [ImErrorCode.tokenExpired] and `ImOptions.onTokenExpired` can supply a new
  /// token; only if reauth fails does the session drop.
  Future<void> reauth(ImReauthRequest request, [ImCancelToken? cancel]) =>
      sendUnit('conn.reauth', request.toJson(), cancel);

  /// `conn.sync`. What changed while we were away, one page at a time.
  ///
  /// [ImClient] runs this itself on every connect and reconnect, with the cursor rules in
  /// `sdk/CONTRACT.md` §5.6 — including paging until `hasMore` is false, which is the step whose
  /// absence loses every conversation past the first page. Calling it by hand does not move any
  /// cursor.
  Future<ImResumeResult> sync(ImResumeRequest request, [ImCancelToken? cancel]) =>
      decodeOne('conn.sync', request.toJson(), cancel, ImResumeResult.fromJson);
}

// ---------------------------------------------------------------------------- msg

/// `msg.*` — sending, reading and operating on messages.
final class ImMsgApi extends _Namespace {
  /// [onSent] is how [ImClient] records the acknowledgement of its own send (CONTRACT §5.5). An
  /// instance built without it sends exactly the same and moves no cursor.
  const ImMsgApi(super.requester, {void Function(ImSendResult result)? onSent}) : _onSent = onSent;

  final void Function(ImSendResult result)? _onSent;

  /// `msg.send`. Idempotent on [ImSendMessageRequest.clientMsgId].
  ///
  /// On `ImClient.msg` the acknowledgement is also the client's only record of this message: the
  /// server delivers it to your other devices but **not back to the connection that sent it**
  /// (`MessageSender`: the origin connection is excluded). So the client takes its seq here, through
  /// the conversation's lane, as it would a pushed message — a first sight is adopted at `seq − 1`,
  /// and an acknowledgement above a hole repairs the hole first (§5.5, K11). The call does not wait
  /// for that.
  ///
  /// 服务端不把消息回显给发送它的那条连接，所以回执是客户端记下自己这条的唯一机会：首见按 seq−1 采纳，跳号先补洞（send 不等）。
  Future<ImSendResult> send(ImSendMessageRequest request, [ImCancelToken? cancel]) async {
    final ImSendResult result =
        await decodeOne('msg.send', request.toJson(), cancel, ImSendResult.fromJson);
    _onSent?.call(result);
    return result;
  }

  /// `msg.sync`. One page of a contiguous seq range.
  ///
  /// Note this does **not** deliver through [ImClient.messages] and does not move a cursor: the
  /// typed surface never mutates sequence state — only the SDK's own repair path does, and the
  /// acknowledgement of [send] (the one message the server does not push back to you). Loop on
  /// [ImSyncMessagesResult.hasMore], never on `messages.length`.
  Future<ImSyncMessagesResult> sync(ImSyncMessagesRequest request, [ImCancelToken? cancel]) =>
      decodeOne('msg.sync', request.toJson(), cancel, ImSyncMessagesResult.fromJson);

  /// `msg.history`. Pages backwards from a seq cursor.
  Future<ImPage<ImMessage>> history(ImHistoryRequest request, [ImCancelToken? cancel]) =>
      decodePage('msg.history', request.toJson(), cancel, ImMessage.fromJson);

  /// `msg.recall`. Withdraws a message for everyone, inside the tenant's recall window.
  Future<void> recall(ImRecallMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.recall', request.toJson(), cancel);

  /// `msg.delete`. Hides messages for the caller, or destroys them for everyone.
  Future<void> delete(ImDeleteMessagesRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.delete', request.toJson(), cancel);

  /// `msg.typing`.
  Future<void> typing(ImTypingRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.typing', request.toJson(), cancel);

  /// `msg.edit`.
  Future<void> edit(ImEditMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.edit', request.toJson(), cancel);

  /// `msg.forward`. Returns one result per message actually posted.
  Future<List<ImSendResult>> forward(
    ImForwardMessagesRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodeList('msg.forward', request.toJson(), cancel, ImSendResult.fromJson);

  /// `msg.react`.
  Future<void> react(ImReactRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.react', request.toJson(), cancel);

  /// `msg.receipt`. Per-message read acknowledgement.
  Future<void> receipt(ImReceiptRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.receipt', request.toJson(), cancel);

  // ---- T3: competitive parity
  //
  // Every message id below leaves as a **string**, and for these endpoints that is the server's
  // requirement, not only this package's caution: the request DTOs declare `messageId` as C#
  // `string`, and the socket binder refuses a JSON number for one with `1000`. See
  // ImConversationMessageRequest.
  // 下面每个消息 id 都以字符串出线：服务端 DTO 就是 string，给数字会被绑定器拒成 1000。

  /// `msg.pin` (T3). Pins a message to the conversation's shared board — something everyone in the
  /// conversation sees, as opposed to [favourite], which only the caller does.
  ///
  /// **Who may:** either side of a single chat; in a group, only the owner or an admin while the
  /// deployment's `IM:Extras:GroupPinRequiresAdmin` is on, which is the default
  /// ([ImErrorCode.noGroupPermission] otherwise). Chat rooms are
  /// [ImErrorCode.unsupportedOperation]; a system or assistant conversation is
  /// [ImErrorCode.forbidden] unless the caller has received something there.
  ///
  /// **Refusals:** [ImErrorCode.messageNotFound] for a message that is not there — including a
  /// `messageId` the server cannot parse — and for a recalled one;
  /// [ImErrorCode.unsupportedOperation] for an ephemeral message (sent with
  /// [ImMessageOptions.expireIn]); [ImErrorCode.conflict] once the board holds
  /// `IM:Extras:MaxPinsPerConversation` pins (20 by default) — unpin one first. Pinning what is
  /// already pinned succeeds and announces nothing.
  ///
  /// On success everyone gets a notification message (`contentType` 9, `content.code` 1514,
  /// `pinned: true`), which does not count as unread and raises no push. **Do not take the message
  /// id from that notification**: its `content.messageId` is a bare JSON number, which on the web
  /// has lost precision before this package sees it. Re-read [pins] instead.
  /// 置顶成功会发一条 1514 通知，但它的 content.messageId 是裸数字、在 web 上已经丢了精度——请重新读 pins。
  Future<void> pin(ImConversationMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.pin', request.toJson(), cancel);

  /// `msg.unpin` (T3). Takes a message off the board. Same permission rules as [pin].
  ///
  /// **Succeeds silently when nothing was pinned** — including for a `messageId` the server cannot
  /// parse — so it is safe to retry, and a success is not proof the id was right. The 1514
  /// notification (`pinned: false`) goes out only when a pin was actually removed and the message
  /// still exists.
  Future<void> unpin(ImConversationMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.unpin', request.toJson(), cancel);

  /// `msg.pins` (T3). The conversation's pinned board, newest pin first.
  ///
  /// **A plain list, not a page**: the board is capped (20 by default), so there is nothing to page
  /// through, and it is empty when nothing is pinned. Any participant may read it; a group
  /// non-member is [ImErrorCode.notGroupMember]. Pins whose message has since vanished are dropped
  /// from the answer and cleaned up server-side.
  Future<List<ImPinnedMessage>> pins(ImConversationIdRequest request, [ImCancelToken? cancel]) =>
      decodeList('msg.pins', request.toJson(), cancel, ImPinnedMessage.fromJson);

  /// `msg.favourite` (T3). Bookmarks a message for the caller alone. Private and silent: nobody
  /// else is told.
  ///
  /// **Refusals:** [ImErrorCode.messageNotFound] for a message that is not there (including an
  /// unparseable id); [ImErrorCode.unsupportedOperation] for an ephemeral message;
  /// [ImErrorCode.conflict] once the caller holds `IM:Extras:MaxFavouritesPerUser` (5000 by
  /// default) — counted *before* the write, so re-favouriting at the cap also fails. A recalled
  /// message is **not** refused. Repeating it is safe, but it moves the favourite back to the top.
  Future<void> favourite(ImConversationMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.favourite', request.toJson(), cancel);

  /// `msg.unfavourite` (T3). Removes a bookmark.
  ///
  /// **Always succeeds** — nothing to remove, an unparseable id, a conversation the caller has since
  /// left: all `0`. So it is safe to repeat, and a success proves nothing about the id.
  Future<void> unfavourite(ImConversationMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.unfavourite', request.toJson(), cancel);

  /// `msg.favourites` (T3). The caller's bookmarks across every conversation, newest favourite
  /// first, as whole messages. The request is optional; without one the first page of 20 comes back.
  ///
  /// **Page until [ImPage.nextCursor] is null, not until a page comes back short**: favourites in
  /// chats the caller can no longer read are hidden rather than returned, so a page can be short —
  /// even empty — with more behind it. Recalled messages *are* listed, with
  /// [ImMessage.recalled] set. The payload carries no favourite timestamp, and [ImPage.total] is
  /// always null.
  /// 翻到 nextCursor 为空为止，不要按「这页不满」停：读不到的会话里的收藏被隐藏，一页可以短甚至为空。
  Future<ImPage<ImMessage>> favourites([
    ImPageRequest request = const ImPageRequest(),
    ImCancelToken? cancel,
  ]) =>
      decodePage('msg.favourites', request.toJson(), cancel, ImMessage.fromJson);

  /// `msg.burn` (T3). Starts the countdown on a burn-after-reading message. **Call it when the
  /// message is actually shown**; it is safe to call for every rendered message.
  ///
  /// Only messages sent with [ImMessageOptions.expireIn] above zero burn
  /// ([ImErrorCode.unsupportedOperation] otherwise). The sender calling it on their own message
  /// succeeds and starts nothing. The first *reader* moves the message's `expireAt` from
  /// `createTime + expireIn` to `now + expireIn` — **conversation-wide**, so in a group the first
  /// reader starts everyone's clock — and later calls succeed silently. A message nobody reads
  /// still expires at `createTime + expireIn`.
  ///
  /// The only T3 message call that checks its id: a missing or unparseable `messageId` is
  /// [ImErrorCode.invalidArgument]; a message that is not there is [ImErrorCode.messageNotFound].
  /// Participants are told through `evt.messageUpdate` with `kind: "burn"` and the absolute
  /// `expireAt` — read it with `im.events('evt.messageUpdate')`; that frame is not typed yet.
  ///
  /// **A courtesy between cooperating clients, not a defence.** The server stops serving the
  /// message and tells clients to erase it; a recipient who already has the bytes can keep them.
  /// 阅后即焚是协作客户端之间的礼貌，不是防御：已经拿到字节的接收方可以留存。
  Future<void> burn(ImConversationMessageRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.burn', request.toJson(), cancel);

  /// `msg.search` (T3). Full-text search over what the caller can see, newest first. Recalled
  /// messages and ones the caller deleted for themselves are excluded.
  ///
  /// **Off unless the tenant turned it on**, and gated twice: [ImErrorCode.featureNotEnabled] while
  /// `EnableSearch` is off (the default, and forced off on end-to-end-encrypted apps), and
  /// [ImErrorCode.planExpired] when the plan lacks the search add-on. Latch neither — a tenant can
  /// change both at runtime (CONTRACT §7.4).
  ///
  /// **Rate limited per user, before either gate:** [ImErrorCode.rateLimited] past
  /// `MaxSearchPerMinutePerUser` (30 by default) in a sliding minute, with no retry hint. Because
  /// the limiter runs first, calls against a tenant with search off still spend the budget —
  /// **debounce search-as-you-type**.
  ///
  /// A blank keyword is [ImErrorCode.invalidArgument]. The filters apply after the index page, so
  /// short pages with [ImPage.hasMore] true are normal; page on [ImPage.nextCursor]. An index that
  /// takes longer than five seconds comes back [ImErrorCode.internalError], not
  /// [ImErrorCode.timeout] — it is retryable, and the SDK leaves the retry to you.
  /// 默认关闭；限速在开关检查之前执行，所以对关闭搜索的租户调用也会消耗额度——输入联想要做防抖。
  Future<ImPage<ImMessage>> search(ImSearchMessagesRequest request, [ImCancelToken? cancel]) =>
      decodePage('msg.search', request.toJson(), cancel, ImMessage.fromJson);

  /// `msg.receiptDetail` (T3). Who has read one message. Distinct from [receipt], which is how a
  /// reader *reports* a read.
  ///
  /// Returns the stored receipt when there is one. Otherwise [ImErrorCode.messageNotFound] for a
  /// message that is not there (including an unparseable id), [ImErrorCode.receiptDisabled] when it
  /// was not sent with [ImMessageOptions.needReceipt], and an **empty receipt** — no readers,
  /// `readCount` 0 — when nobody has read it yet. Access: [ImErrorCode.invalidArgument],
  /// [ImErrorCode.forbidden], [ImErrorCode.notGroupMember].
  ///
  /// **This read has no cap and truncates nothing.** The group-size limit belongs to the *write*:
  /// `msg.receipt` answers [ImErrorCode.receiptDisabled] in groups larger than the tenant's
  /// `ReceiptGroupMemberLimit` (100 by default), so in such a group nobody's read is ever recorded
  /// and this returns an empty — or frozen — receipt. Read [ImMessageReceipt.totalCount] with its
  /// note: it includes the sender.
  /// 这个读没有上限、不截断；群人数上限卡的是写入（msg.receipt），所以大群里这里读到的是空的或冻结的回执。
  Future<ImMessageReceipt> receiptDetail(
    ImReceiptDetailRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodeOne('msg.receiptDetail', request.toJson(), cancel, ImMessageReceipt.fromJson);

  // -------------------------------------------------------------------------- streaming (T4)
  //
  // A reply typed out while it is generated. The four calls are `msg.*` endpoints, so they live
  // here under their own names (CONTRACT §4.2); [ImStreamWriter] wraps them for a producer that
  // would rather hold a handle. The receivers' half is `ImClient.streamEvents`.
  // 流式回复的四个调用是 msg.* 端点，按 §4.2 原名放在这里；ImStreamWriter 是可选的句柄封装，
  // 接收方看 ImClient.streamEvents。

  /// `msg.streamBegin` (T4). Opens a stream and tells every participant online now to draw a
  /// placeholder (`evt.stream`, index 0, carrying [ImBeginStreamRequest.placeholder]).
  ///
  /// Anyone who may `msg.send` in the conversation may stream into it, as themselves; there is no
  /// app setting or add-on behind it. Single chats and groups only — a chat room, system or
  /// assistant conversation, or a group over 200 members, is `1008`. The begin-time refusals are
  /// `msg.send`'s; see [ImBeginStreamRequest]. The stream is abandoned after
  /// [ImStreamHandle.idleTimeoutSeconds] without an append.
  /// 能 msg.send 的人就能以自己的身份开流，没有任何开关；只限单聊与群（≤200 人），其余 1008。
  Future<ImStreamHandle> streamBegin(ImBeginStreamRequest request, [ImCancelToken? cancel]) =>
      decodeOne('msg.streamBegin', request.toJson(), cancel, ImStreamHandle.fromJson);

  /// `msg.streamAppend` (T4). Pushes the next fragment to the stream's audience. Await each append
  /// before the next: the server numbers fragments in the order they arrive. The refusals
  /// (`1401`, after which the stream stays open; `1003`; `1002`; `1103`) are on
  /// [ImStreamAppendRequest].
  Future<void> streamAppend(ImStreamAppendRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.streamAppend', request.toJson(), cancel);

  /// `msg.streamComplete` (T4). Finishes the stream into one ordinary stored message and returns
  /// `msg.send`'s result for it.
  ///
  /// The message reaches every participant — this connection included — on [ImClient.messages] with
  /// a real seq, and goes through the normal cursor and gap-repair path there; nothing here writes
  /// a cursor from this result. If the send pipeline refuses it, this throws what `msg.send` would
  /// and the stream is over anyway: the receivers get an aborted terminal frame.
  /// 最终消息照常经 messages 到达（含本连接），走正常的游标与补洞路径；这里不据结果写游标。
  Future<ImSendResult> streamComplete(ImCompleteStreamRequest request, [ImCancelToken? cancel]) =>
      decodeOne('msg.streamComplete', request.toJson(), cancel, ImSendResult.fromJson);

  /// `msg.streamAbort` (T4). Ends the stream without a message; the receivers get a terminal frame
  /// with the [ImStreamAbortRequest.reason]. `1002` once the stream is already over.
  Future<void> streamAbort(ImStreamAbortRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.streamAbort', request.toJson(), cancel);

  // -------------------------------------------------------------------------- scheduled (T4)
  //
  // A schedule is not a message until it is sent: no seq, no history, invisible to the receiver.
  // Nothing is pushed when one is created, cancelled or sent — the caller's other devices see the
  // change only by listing again. What does arrive is the message itself, an ordinary evt.message.
  // 定时消息在发出之前不是消息：不占 seq、不进历史、对方看不到。建、取消、发出都没有推送事件，
  // 其他设备只能重新列；会到达的只有发出后的那条普通消息。

  /// `msg.schedule` (T4). Queues a message to be sent at [ImScheduleRequest.sendAt] and returns the
  /// schedule — a schedule id, not a message id.
  ///
  /// **Firing granularity:** the server's scheduler sweeps every 15 seconds by default, so the message
  /// goes out on the first sweep at or after `sendAt`. The receiver gets it as an ordinary
  /// `evt.message` with a normal seq on [ImClient.messages]; the sender's other devices through
  /// self-sync. **Not idempotent** — see [ImScheduleRequest] for that and for the refusals
  /// (`1001` lead under 10 s, past 90 days, no content or no address; `1003`; `1006`; `msg.send`'s
  /// access refusals).
  /// 调度器默认每 15 秒扫一次；接收方收到的是一条普通 evt.message。本调用不幂等。
  Future<ImScheduledMessage> schedule(ImScheduleRequest request, [ImCancelToken? cancel]) =>
      decodeOne('msg.schedule', request.toJson(), cancel, ImScheduledMessage.fromJson);

  /// `msg.scheduled` (T4). The caller's schedules, one page at a time: pending ones **and** ones
  /// settled in about the last 48 hours — sent, cancelled or failed. Read
  /// [ImScheduledMessage.state]; a cancelled schedule stays listed with
  /// `error: "cancelled by sender"`. The request is optional; without one the first page of 20
  /// comes back (at most 100). Page on [ImPage.nextCursor]; [ImPage.total] is always null.
  /// 列出待发的与约 48 小时内已了结的（已发、已取消、失败）；取消的那条仍在列表里，error 为 "cancelled by sender"。
  Future<ImPage<ImScheduledMessage>> scheduled([
    ImPageRequest request = const ImPageRequest(),
    ImCancelToken? cancel,
  ]) =>
      decodePage('msg.scheduled', request.toJson(), cancel, ImScheduledMessage.fromJson);

  /// `msg.cancelScheduled` (T4). Cancels a pending schedule; it stays listed by [scheduled] as
  /// cancelled. `1002` for an id that is unknown or someone else's (or empty: `1001`). `1006` means
  /// nothing is left to cancel, for any of three reasons that differ only in the server's message:
  /// the scheduler is already sending it (the message will arrive), it was already cancelled, or it
  /// was already sent or failed. For one already sent, the remedy is `msg.recall`.
  /// 1006 表示已无可取消：正在发送（消息会照常到达）、已取消、已发出或已失败，三者只有服务端原话不同；
  /// 已发出的那条要撤回请用 msg.recall。
  Future<void> cancelScheduled(ImScheduleIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('msg.cancelScheduled', request.toJson(), cancel);

  // -------------------------------------------------------------------------- translate (T4)

  /// `msg.translate` (T4). Translates messages the caller can already read into one language.
  ///
  /// **On a deployment without translation this is a refusal, not a crash:** `1204`
  /// ([ImErrorCode.planExpired]) when the plan lacks the translation add-on, `1203`
  /// ([ImErrorCode.featureNotEnabled]) when no provider is configured — each an [ImException] with
  /// the code and the server's message. Hide the button on either; do not latch it.
  ///
  /// A success can carry per-message failures in [ImTranslatedMessage.error]; see
  /// [ImTranslationResult]. The other refusals are on [ImTranslateRequest].
  /// 没配翻译的部署答 1204（套餐不含）或 1203（没配服务），都是带码与原话的 ImException，不是崩溃；不要记死。
  Future<ImTranslationResult> translate(ImTranslateRequest request, [ImCancelToken? cancel]) =>
      decodeOne('msg.translate', request.toJson(), cancel, ImTranslationResult.fromJson);
}

// ---------------------------------------------------------------------------- conv

/// `conv.*` — the list a user opens the app to, and the per-user state attached to it.
final class ImConvApi extends _Namespace {
  const ImConvApi(super.requester);

  /// `conv.list`. Incremental: pass the largest `updatedAt` you hold.
  Future<ImPage<ImConversationView>> list(
    ImListConversationsRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodePage('conv.list', request.toJson(), cancel, ImConversationView.fromJson);

  /// `conv.get`.
  Future<ImConversationView> get(ImConversationIdRequest request, [ImCancelToken? cancel]) =>
      decodeOne('conv.get', request.toJson(), cancel, ImConversationView.fromJson);

  /// `conv.read`. Moves the read cursor, clearing the badge on every device of this user.
  ///
  /// Distinct from the *delivery* cursor [ImClient.commit] moves: this one is server-side and
  /// about what the human has seen; that one is client-side and about what the app has stored.
  Future<void> read(ImReadRequest request, [ImCancelToken? cancel]) =>
      sendUnit('conv.read', request.toJson(), cancel);

  /// `conv.unreadTotal`. The app badge.
  Future<int> unreadTotal([ImCancelToken? cancel]) async =>
      imIntOr(await rawData('conv.unreadTotal', null, cancel));

  /// `conv.setting`. Pin, mute, draft, tags — a patch, not a replacement.
  Future<void> setting(
    ImUpdateConversationSettingRequest request, [
    ImCancelToken? cancel,
  ]) =>
      sendUnit('conv.setting', request.toJson(), cancel);

  /// `conv.delete`. Removes the conversation from the caller's list. The messages survive for
  /// everyone else, and for the caller if it is re-created.
  Future<void> delete(ImConversationIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('conv.delete', request.toJson(), cancel);

  /// `conv.clear`. Clears the caller's own history. Clearing for everyone destroys other people's
  /// data and is a server-API operation, not a client one.
  Future<void> clear(ImConversationIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('conv.clear', request.toJson(), cancel);

  /// `conv.markUnread` (T3). Marks a conversation unread by hand — the "remind me later" swipe — or
  /// clears that mark with [ImMarkUnreadRequest.unread] false.
  ///
  /// The mark surfaces as [ImConversationView.manuallyUnread], and an `unreadCount` that would
  /// otherwise be 0 displays as 1. It does **not** move `readSeq`, so the other side's read
  /// receipts are unaffected; [read], [delete] and [clear] all clear it. Setting the value it
  /// already has succeeds and sends no event; a change goes to the caller's other devices as
  /// `evt.conversationUpdate` with kind `"unread"`. Access: [ImErrorCode.invalidArgument],
  /// [ImErrorCode.forbidden], [ImErrorCode.notGroupMember].
  /// 不移动 readSeq，对方的已读回执不受影响；conv.read / delete / clear 都会清掉这个标记。
  Future<void> markUnread(ImMarkUnreadRequest request, [ImCancelToken? cancel]) =>
      sendUnit('conv.markUnread', request.toJson(), cancel);

  // -------------------------------------------------------------------------- folders (T4)
  //
  // A folder is a named filter over the tags on the caller's conversations, not a container: filing
  // a conversation is tagging it with [setting], and the client filters [list] by the folder.
  // Nothing is pushed when a folder changes; other devices list again.
  // 文件夹是按会话标签过滤的具名视图，不是容器：归档 = 用 setting 打标签，客户端按文件夹过滤 list。
  // 文件夹变化没有推送，其他设备重新列。

  /// `conv.folders` (T4). Every folder the caller has (at most 20), **a plain list, not a page**,
  /// already sorted by [ImConversationFolder.order] and then by name — draw them in this order.
  /// 服务端已按 order、再按名字排好；直接照这个顺序画。
  Future<List<ImConversationFolder>> folders([ImCancelToken? cancel]) =>
      decodeList('conv.folders', null, cancel, ImConversationFolder.fromJson);

  /// `conv.upsertFolder` (T4). Creates a folder, or replaces one by id, and returns it as saved.
  /// **A replacement, not a patch** — use [ImUpsertFolderRequest.edit] to change one member. The
  /// retry rule and the refusals (`1001` blank name, malformed id, more than 16 tags or a tag on none
  /// of the caller's conversations; `1006` at 20 folders) are on [ImUpsertFolderRequest].
  Future<ImConversationFolder> upsertFolder(
    ImUpsertFolderRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodeOne('conv.upsertFolder', request.toJson(), cancel, ImConversationFolder.fromJson);

  /// `conv.deleteFolder` (T4). Deletes the folder only; its conversations keep their tags. `1002`
  /// for a folder the caller does not have.
  Future<void> deleteFolder(ImFolderIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('conv.deleteFolder', request.toJson(), cancel);
}

// ---------------------------------------------------------------------------- user

/// `user.*` — profiles and presence.
final class ImUserApi extends _Namespace {
  const ImUserApi(super.requester);

  /// `user.me`.
  Future<ImUserProfile> me([ImCancelToken? cancel]) =>
      decodeOne('user.me', null, cancel, ImUserProfile.fromJson);

  /// `user.profile`.
  Future<ImUserProfile> profile(ImUserIdRequest request, [ImCancelToken? cancel]) =>
      decodeOne('user.profile', request.toJson(), cancel, ImUserProfile.fromJson);

  /// `user.batchProfile`. Up to 200 ids. This is what stops a 50-row conversation list issuing 50
  /// profile calls.
  Future<List<ImUserProfile>> batchProfile(
    ImUserIdsRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodeList('user.batchProfile', request.toJson(), cancel, ImUserProfile.fromJson);

  /// `user.updateProfile`. Patches the caller's own profile.
  Future<void> updateProfile(ImUpdateProfileRequest request, [ImCancelToken? cancel]) =>
      sendUnit('user.updateProfile', request.toJson(), cancel);

  /// `user.presence`. Tenant-gated on `EnablePresence`; a disabled app answers
  /// [ImErrorCode.featureNotEnabled], which must not be latched locally.
  Future<List<ImPresenceState>> presence(ImUserIdsRequest request, [ImCancelToken? cancel]) =>
      decodeList('user.presence', request.toJson(), cancel, ImPresenceState.fromJson);

  /// `user.subscribePresence`. Updates then arrive on `evt.presence`.
  Future<void> subscribePresence(
    ImSubscribePresenceRequest request, [
    ImCancelToken? cancel,
  ]) =>
      sendUnit('user.subscribePresence', request.toJson(), cancel);

  /// `user.unsubscribePresence`.
  Future<void> unsubscribePresence(ImUserIdsRequest request, [ImCancelToken? cancel]) =>
      sendUnit('user.unsubscribePresence', request.toJson(), cancel);

  /// `user.setStatus` (T3). Sets the caller's own status line; `const ImSetStatusRequest()` clears
  /// it.
  ///
  /// **It expires after seven days, silently.** The server stores it with a TTL and nothing tells
  /// the user it went, so an application that wants it to persist sets it again on login.
  ///
  /// More than 64 characters is [ImErrorCode.invalidArgument]; [ImErrorCode.serviceUnavailable]
  /// when the presence store is down. Subscribers see it as [ImPresenceState.customStatus] on
  /// `evt.presence`. Like [subscribePresence], this call does **not** check `EnablePresence` while
  /// [presence] does, so a successful set does not mean anyone can read it.
  /// 七天后静默过期：服务端带 TTL 存储、不会通知任何人。要长期保留，就在每次登录时重新设置。
  Future<void> setStatus(ImSetStatusRequest request, [ImCancelToken? cancel]) =>
      sendUnit('user.setStatus', request.toJson(), cancel);
}

// ---------------------------------------------------------------------------- friend

/// `friend.*` — the contact list, applications and the blocklist.
final class ImFriendApi extends _Namespace {
  const ImFriendApi(super.requester);

  /// `friend.list`.
  Future<ImPage<ImFriend>> list(ImCursorRequest request, [ImCancelToken? cancel]) =>
      decodePage('friend.list', request.toJson(), cancel, ImFriend.fromJson);

  /// `friend.add`. Files an application; acceptance arrives on `evt.friend`.
  Future<void> add(ImAddFriendRequest request, [ImCancelToken? cancel]) =>
      sendUnit('friend.add', request.toJson(), cancel);

  /// `friend.handleRequest`.
  Future<void> handleRequest(ImHandleFriendRequest request, [ImCancelToken? cancel]) =>
      sendUnit('friend.handleRequest', request.toJson(), cancel);

  /// `friend.requestList`.
  Future<ImPage<ImFriendRequest>> requestList(
    ImFriendRequestListRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodePage('friend.requestList', request.toJson(), cancel, ImFriendRequest.fromJson);

  /// `friend.delete`.
  Future<void> delete(ImUserIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('friend.delete', request.toJson(), cancel);

  /// `friend.blockList`.
  Future<ImPage<ImBlockEntry>> blockList(ImCursorRequest request, [ImCancelToken? cancel]) =>
      decodePage('friend.blockList', request.toJson(), cancel, ImBlockEntry.fromJson);

  /// `friend.block`.
  ///
  /// Not optional product surface: app-store review treats user blocking as mandatory for any app
  /// carrying user-generated content. Ship the button.
  Future<void> block(ImBlockRequest request, [ImCancelToken? cancel]) =>
      sendUnit('friend.block', request.toJson(), cancel);

  /// `friend.unblock`.
  Future<void> unblock(ImUserIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('friend.unblock', request.toJson(), cancel);

  /// `friend.setRemark` (T3). Renames a contact and re-files their tags. Visible only to the
  /// caller: the `evt.friend` frame (`action: "updated"`) goes to the caller's own devices and never
  /// to the contact.
  ///
  /// **A null remark clears it; null tags keep them** — so to change only the tags, send the
  /// current remark along. [ImErrorCode.invalidArgument] for a remark over 64 characters (refused,
  /// not truncated), more than 20 tags, or a tag blank or over 32; [ImErrorCode.notFriend] when
  /// they are not a contact.
  /// remark 为空会清空备注，tags 为空则不动——只改标签时要把现有备注一起带上。
  Future<void> setRemark(ImSetRemarkRequest request, [ImCancelToken? cancel]) =>
      sendUnit('friend.setRemark', request.toJson(), cancel);
}

// ---------------------------------------------------------------------------- group

/// `group.*` — the ten calls that turn a 1:1 chat into a messenger (T2), and administration:
/// ownership, roles, mutes, nicknames, announcements and join requests (T3).
///
/// Most of the administration calls are owner-or-admin ([ImErrorCode.noGroupPermission]
/// otherwise); the group-level refusals are [ImErrorCode.groupNotFound],
/// [ImErrorCode.groupDismissed] and [ImErrorCode.notGroupMember] (the caller or the target is not
/// a member). Each method names what is specific to it. Every successful change is announced to
/// the group as a notification message (`contentType` 9) carrying its own code in `content.code`.
final class ImGroupApi extends _Namespace {
  const ImGroupApi(super.requester);

  /// `group.create`.
  Future<ImGroup> create(ImCreateGroupRequest request, [ImCancelToken? cancel]) =>
      decodeOne('group.create', request.toJson(), cancel, ImGroup.fromJson);

  /// `group.info`.
  Future<ImGroup> info(ImGroupIdRequest request, [ImCancelToken? cancel]) =>
      decodeOne('group.info', request.toJson(), cancel, ImGroup.fromJson);

  /// `group.update`.
  Future<void> update(ImUpdateGroupCommand request, [ImCancelToken? cancel]) =>
      sendUnit('group.update', request.toJson(), cancel);

  /// `group.dismiss`. Owner only. The history stays readable.
  Future<void> dismiss(ImGroupIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.dismiss', request.toJson(), cancel);

  /// `group.memberList`. Always paged.
  Future<ImPage<ImGroupMember>> memberList(
    ImGroupCursorRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodePage('group.memberList', request.toJson(), cancel, ImGroupMember.fromJson);

  /// `group.joined`. The caller's own groups.
  Future<ImPage<ImGroup>> joined(ImCursorRequest request, [ImCancelToken? cancel]) =>
      decodePage('group.joined', request.toJson(), cancel, ImGroup.fromJson);

  /// `group.invite`.
  Future<void> invite(ImGroupMembersRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.invite', request.toJson(), cancel);

  /// `group.kick`.
  Future<void> kick(ImGroupMembersRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.kick', request.toJson(), cancel);

  /// `group.quit`. The owner cannot quit; transfer ownership first.
  Future<void> quit(ImGroupIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.quit', request.toJson(), cancel);

  /// `group.join`. A `needApproval` group answers [ImErrorCode.joinNeedsApproval] — the
  /// application was filed, which is not a failure.
  Future<void> join(ImJoinGroupRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.join', request.toJson(), cancel);

  // ---- T3: administration

  /// `group.transfer` (T3). Hands the group to another member. **Owner only**
  /// ([ImErrorCode.noGroupPermission]), and not repeatable: a retry after it succeeded is
  /// [ImErrorCode.noGroupPermission] too, because the caller is no longer the owner.
  ///
  /// The outgoing owner becomes a plain **member**, not an admin — grant it back with [setRole] if
  /// that is what you want. Transferring to yourself is [ImErrorCode.invalidArgument]; to a
  /// non-member, [ImErrorCode.notGroupMember]. Announced as notification 1511.
  /// 原群主降为普通成员而不是管理员；成功后重试会得到 1504，因为调用者已不再是群主。
  Future<void> transfer(ImTransferOwnerRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.transfer', request.toJson(), cancel);

  /// `group.applicationList` (T3). Join requests awaiting — and already given — an answer, newest
  /// first.
  ///
  /// **The request is optional, and an empty `groupId` is meaningful**: without one it lists across
  /// every group the caller manages (only the first 200 groups they have joined are looked at).
  /// With a `groupId` the caller must be its owner or an admin
  /// ([ImErrorCode.noGroupPermission]).
  ///
  /// **It returns every status, not only pending**: filter on
  /// `status == ImApplicationStatus.pending` for a "waiting for you" list. A `limit` of 1–200 is
  /// kept; anything else becomes 50.
  /// 返回所有状态而不只是待处理的：「等你处理」要自己筛 pending。
  Future<ImPage<ImGroupApplication>> applicationList([
    ImGroupCursorRequest request = const ImGroupCursorRequest(groupId: ''),
    ImCancelToken? cancel,
  ]) =>
      decodePage(
        'group.applicationList',
        request.toJson(),
        cancel,
        ImGroupApplication.fromJson,
      );

  /// `group.handleApplication` (T3). Accepts or rejects one join request. Owner or admin
  /// ([ImErrorCode.noGroupPermission]).
  ///
  /// [ImErrorCode.applicationNotFound] when there is no such request, [ImErrorCode.conflict] when it
  /// was already handled. A rejection is stored with its reason and **tells nobody**. An acceptance
  /// adds the member and announces 1513 — unless the group is full ([ImErrorCode.groupFull]), in
  /// which case the request stays pending.
  Future<void> handleApplication(
    ImHandleApplicationRequest request, [
    ImCancelToken? cancel,
  ]) =>
      sendUnit('group.handleApplication', request.toJson(), cancel);

  /// `group.setRole` (T3). Promotes a member to admin or demotes an admin. **Owner only**
  /// ([ImErrorCode.noGroupPermission]).
  ///
  /// The role is asserted to be [ImGroupRole.member] or [ImGroupRole.admin] — see
  /// [ImSetRoleRequest.role] for why. Ownership moves only with [transfer]; [ImGroupRole.owner]
  /// here is [ImErrorCode.unsupportedOperation]. A non-member target is
  /// [ImErrorCode.notGroupMember]; the owner as target — including the owner naming themselves — is
  /// [ImErrorCode.cannotOperateOwner]. Setting the role somebody already has succeeds and announces
  /// nothing; otherwise 1507 announces a promotion to admin and 1508 anything else.
  Future<void> setRole(ImSetRoleRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.setRole', request.toJson(), cancel);

  /// `group.mute` (T3). Mutes or unmutes the whole group. Owner or admin
  /// ([ImErrorCode.noGroupPermission]); they can still send while it is on, and members get
  /// [ImErrorCode.groupMuted].
  ///
  /// **A past `untilMs` means indefinitely, not "unmute"** — see [ImMuteGroupRequest.untilMs];
  /// unmuting is `mute: false`. Every call writes and announces 1509, even when nothing changed.
  /// 过去的 untilMs 是「无限期」而不是「解除」；解除请发 mute: false。
  Future<void> mute(ImMuteGroupRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.mute', request.toJson(), cancel);

  /// `group.muteMember` (T3). Mutes one member until a time, or unmutes them. Owner or admin
  /// ([ImErrorCode.noGroupPermission]); an admin cannot mute another admin (the same code), nobody
  /// can mute the owner ([ImErrorCode.cannotOperateOwner]), and muting yourself is
  /// [ImErrorCode.unsupportedOperation].
  ///
  /// **No `untilMs`, or a past one, unmutes** — the opposite reading from [mute]. There is no
  /// indefinite member mute; send a far-future time. The muted member's sends fail
  /// [ImErrorCode.memberMuted]. Announced as 1510.
  Future<void> muteMember(ImMuteMemberRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.muteMember', request.toJson(), cancel);

  /// `group.setNickname` (T3). Sets somebody's nickname inside the group — the caller's own when
  /// `userId` is null, which any member may do. Anybody else's needs owner or admin and outranking
  /// them ([ImErrorCode.noGroupPermission] / [ImErrorCode.cannotOperateOwner]).
  ///
  /// Trimmed; blank clears it; **over 64 characters is truncated, not refused**. Announced as 1506
  /// with `fields: ["Nickname"]` — capitalised, as the server writes it.
  Future<void> setNickname(ImSetGroupNicknameRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.setNickname', request.toJson(), cancel);

  /// `group.announcement` (T3). Replaces the group's announcement. Owner or admin
  /// ([ImErrorCode.noGroupPermission]).
  ///
  /// Trimmed; null or blank clears it; **over 4096 characters is truncated, not refused**. Moves
  /// [ImGroup.announcementUpdatedAt]. Every call announces 1512 carrying the text, even when nothing
  /// changed.
  Future<void> announcement(ImAnnouncementRequest request, [ImCancelToken? cancel]) =>
      sendUnit('group.announcement', request.toJson(), cancel);
}

// ---------------------------------------------------------------------------- media

/// `media.*` — attachments. Bytes go straight to object storage, never through the gateway.
final class ImMediaApi extends _Namespace {
  const ImMediaApi(super.requester);

  /// `media.uploadTicket`. A chat app that cannot send a photo is not a chat app, and a photo
  /// cannot be sent without one of these.
  Future<ImMediaUploadTicket> uploadTicket(
    ImUploadTicketRequest request, [
    ImCancelToken? cancel,
  ]) =>
      decodeOne('media.uploadTicket', request.toJson(), cancel, ImMediaUploadTicket.fromJson);

  /// `media.downloadUrl`. Every reader signs their own short-lived link; that is what makes
  /// expiry and revocation possible at all.
  Future<String> downloadUrl(ImDownloadUrlRequest request, [ImCancelToken? cancel]) async =>
      imStringOr(await rawData('media.downloadUrl', request.toJson(), cancel));
}

// ---------------------------------------------------------------------------- push

/// `push.*` — offline notification registration.
///
/// **The host app owns token acquisition; the SDK owns token delivery.** Firebase, APNs and every
/// OEM channel hand the token to the application, not to a library, so this package takes no push
/// plugin dependency. Call [setToken] from whatever plugin the app already uses — once at startup
/// and again from the plugin's refresh callback — and the SDK does the rest:
///
/// 1. registers on **every** successful connect while a token is known (not once at install: the
///    vendor may replace a token while the process is frozen, and the server has no other way to
///    learn it — re-registering an unchanged token costs no write, the server debounces it);
/// 2. registers immediately on a refresh if connected, otherwise on the next connect;
/// 3. unregisters **before** the socket closes on logout — see [ImClient.logout]. After the socket
///    closes there is no authenticated channel and the token cannot be removed at all.
///
/// Disconnecting never unregisters. A dead socket is precisely the state offline push exists to
/// serve.
///
/// ```dart
/// FirebaseMessaging.instance.onTokenRefresh.listen(
///   (String t) => im.push.setToken(ImPushProvider.fcm, t),
/// );
/// im.push.setToken(ImPushProvider.fcm, await FirebaseMessaging.instance.getToken() ?? '');
/// ```
///
/// 宿主应用负责取 token，SDK 负责送 token：每次连接都注册，登出时先注销再断开。
final class ImPushApi extends _Namespace {
  ImPushApi(
    super.requester, {
    required bool Function() isConnected,
    required ImLogger logger,
  })  : _isConnected = isConnected,
        _logger = logger;

  final bool Function() _isConnected;
  final ImLogger _logger;

  String? _provider;
  String? _token;
  String? _language;
  bool _registered = false;
  bool _warned = false;

  /// The vendor token the SDK is holding, if any. Null until [setToken].
  String? get token => _token;

  /// The channel that token came from.
  String? get provider => _provider;

  /// True once a registration for the current token has succeeded on this connection.
  bool get isRegistered => _registered;

  /// `push.register`. Records or refreshes this device's vendor token.
  ///
  /// Identity comes from the socket; there is no `userId` or `deviceId` to pass. Prefer [setToken],
  /// which also handles rules 1 and 2 above; call this directly only when you are driving
  /// registration yourself.
  Future<void> register(ImRegisterPushTokenRequest request, [ImCancelToken? cancel]) async {
    await sendUnit('push.register', request.toJson(), cancel);
    _provider = request.provider;
    _token = request.token;
    _language = request.language;
    _registered = true;
  }

  /// `push.unregister`. Drops this device's registration; other devices of the same user are
  /// untouched.
  ///
  /// **Call this before disconnecting, not after** — [ImClient.logout] does. Once the socket is
  /// closed there is no authenticated channel to remove the token on, and the user keeps getting
  /// notifications on a handset they logged out of.
  Future<void> unregister([ImCancelToken? cancel]) async {
    await sendUnit('push.unregister', null, cancel);
    _registered = false;
  }

  /// `push.clicked`. Reports that the user tapped one of this device's notifications.
  ///
  /// **The call site is the tap handler, not the message render.** What it feeds is the delivery
  /// funnel on the tenant's push screen — sent → delivered → clicked. APNs and FCM do not report
  /// delivery at all, so on most deployments a click is the only evidence a notification ever
  /// arrived, and the server credits delivery from it.
  ///
  /// **This is the one call in the package that swallows its own failure**, and the only one that
  /// should: it is best-effort statistics, nothing in the app depends on the answer, and the
  /// natural way to call it is to fire and not await — which in Dart turns any rejection into an
  /// unhandled asynchronous error, i.e. a red screen in debug for a notification that was tapped
  /// successfully. Failures are logged through the client's logger instead. Do not retry it either;
  /// a click reported twice is worse than one reported never.
  ///
  /// The usual failure is `2401 PushDeliveryNotFound` — the delivery row expired after seven days,
  /// or the notification did not come from this platform. Neither is the caller's fault and neither
  /// is worth a word to the user.
  ///
  /// **Cancellation is the exception.** An [ImCancelledException] is rethrown rather than
  /// logged: it means the caller decided to stop, and the one thing a fire-and-forget call
  /// must not do is report success to somebody who asked it to quit.
  ///
  /// 调用点是点击处理器，不是消息渲染处：APNs 与 FCM 根本不回报送达，
  /// 多数部署上"点击"是这条通知确实到过的唯一证据。失败只记日志——
  /// 这个调用天然不会被 await，而 Dart 里未被 await 的失败 Future 是一次未捕获异步异常。
  Future<void> clicked([ImPushClickedRequest? request, ImCancelToken? cancel]) async {
    try {
      await sendUnit('push.clicked', (request ?? const ImPushClickedRequest()).toJson(), cancel);
    } on ImCancelledException {
      // Cancellation is not a server outcome (CONTRACT §7.5 rule 3) and it is not this call's to
      // absorb. "The caller cancelled it, so there is nobody left to tell" reads true and is not:
      // the caller is precisely who is still listening — a cancelled token means somebody upstream
      // decided to stop, and a future that completes normally tells them it finished instead.
      // 取消不是服务端结果，也不该由这个调用吞掉：「调用方取消了，已经没人听了」听着成立，实则相反——
      // 还在听的正是调用方。取消意味着上游决定停下，而一个正常完成的 Future 会告诉他「做完了」。
      rethrow;
    } catch (error) {
      _logger('push.clicked was not recorded: $error. The delivery funnel undercounts by one.');
    }
  }

  /// Caches the vendor token and applies §6.2.
  ///
  /// Registers immediately if the socket is open, otherwise on the next successful connect. Safe
  /// to call from a plugin callback on any turn of the event loop, and safe to call with the same
  /// token repeatedly — the server debounces an unchanged token to no write at all.
  ///
  /// Returns the registration future when one was started, so a caller that wants to await it can;
  /// callers that do not care may ignore it.
  Future<void> setToken(String provider, String token, {String? language}) {
    if (token.isEmpty) return Future<void>.value();

    final bool changed = token != _token || provider != _provider || language != _language;
    _provider = provider;
    _token = token;
    _language = language;
    if (changed) _registered = false;

    if (!_isConnected()) return Future<void>.value();
    return registerOnConnect();
  }

  /// Forgets the cached token without calling the server. Used by [ImClient.logout] after a
  /// successful [unregister], so a later reconnect does not re-register a token for an account
  /// that has logged out.
  void clearToken() {
    _provider = null;
    _token = null;
    _language = null;
    _registered = false;
    _warned = false;
  }

  /// Rule 1: register whatever token we hold, on every successful connect.
  ///
  /// Failures are logged rather than thrown — this runs on the connect path, where nobody is
  /// awaiting it, and a push registration that failed must not take the session down. The one
  /// warning §6.2 requires is emitted here: a device holding a token it has never registered is
  /// indistinguishable from a broken push provider, and that misdiagnosis costs a support cycle
  /// every time.
  /// The connect-time hook, not part of the public token-cache pair. `setToken` / `clearToken` is
  /// the pair, spelled that way in all five SDKs; this is what the client calls behind it.
  Future<void> registerOnConnect() async {
    final String? token = _token;
    if (token == null || token.isEmpty) return;

    try {
      await register(ImRegisterPushTokenRequest(
        provider: _provider ?? '',
        token: token,
        language: _language,
      ));
    } catch (error) {
      if (!_warned) {
        _warned = true;
        _logger(
          'push.register failed and this device is holding a token it has never registered: '
          '$error. Offline push will not reach it, which looks exactly like a broken push '
          'provider. See sdk/CONTRACT.md §6.2.',
        );
      }
    }
  }

  /// @nodoc
  @Deprecated('Renamed to registerOnConnect, matching the other four SDKs. Removed in 2.0.')
  Future<void> registerCachedToken() => registerOnConnect();
}

// ---------------------------------------------------------------------------- moderation

/// `moderation.*` — what an end user can do about content, as opposed to what a moderator does
/// about it.
///
/// The other half of what [ImFriendApi.block] is here for: app-store review requires both a way to
/// block an abusive user and a way to report objectionable content, and an app that ships only the
/// first still does not pass. Put the two behind the same long-press menu.
///
/// 与拉黑成对：应用商店审核要求「屏蔽」和「举报」两者都有，只做前者一样过不了。
final class ImModerationApi extends _Namespace {
  const ImModerationApi(super.requester);

  /// `moderation.report`. Reports another user, optionally naming a message.
  ///
  /// **The reporter is the connection**, so there is nothing to pass but who and what is being
  /// reported — see [ImSubmitReportRequest]. Reporting yourself is refused with
  /// [ImErrorCode.invalidArgument], and so is a category the server does not file.
  ///
  /// The receipt is not the stored report: [ImReportReceipt] is an id and a timestamp, because the
  /// reporter has no business reading back what a moderator decided.
  Future<ImReportReceipt> report(ImSubmitReportRequest request, [ImCancelToken? cancel]) =>
      decodeOne('moderation.report', request.toJson(), cancel, ImReportReceipt.fromJson);
}

/// `diag.*` — this device's half of troubleshooting.
///
/// **Ordinary applications never call these.** [ImClient] drives both: it asks once after every
/// connect and answers whatever is waiting. They are typed because this SDK's rule is that every
/// endpoint has a typed method — a capability reachable only through a raw invoke is one a support
/// engineer cannot find.
///
/// See `ADR-003` for why the log store belongs to the integrating application, and [ImLogStore] for
/// what an integrator who supplies none still gets.
final class ImDiagApi extends _Namespace {
  const ImDiagApi(super.requester);

  /// `diag.logRequests`. Open log requests for this device, each with a freshly signed upload
  /// target.
  ///
  /// **Once per connect, never on a timer.** Requests are raised by a person looking at a support
  /// ticket, so the rate is at most one every few days; polling would turn a human-paced feature
  /// into background traffic on every handset a tenant has.
  /// 每次连接一次，不要轮询：这是一件由人按工单节奏发起的事。
  Future<List<ImPendingDeviceLog>> logRequests([ImCancelToken? cancel]) =>
      decodeList('diag.logRequests', null, cancel, ImPendingDeviceLog.fromJson);

  /// `diag.logUploaded`. Reports what happened to one request — a bundle, or why there is none.
  ///
  /// **A refusal is an answer and must be sent.** Silence is indistinguishable from a device that
  /// never received the request, and the two send a support engineer in opposite directions: wait
  /// for the customer to open the app, or look at why this build cannot comply.
  /// 拒绝也是一种答复，必须发出去：沉默与「根本没收到」分不出区别，而两者要查的方向相反。
  Future<void> logUploaded(ImDeviceLogAnswer answer, [ImCancelToken? cancel]) =>
      sendUnit('diag.logUploaded', answer.toJson(), cancel);
}

// ---------------------------------------------------------------------------- desk (T4)

/// `desk.*` — the customer-service desk, from both sides of it (T4).
///
/// **Two audiences, one namespace, and which one you are is decided by the session rather than by
/// the method you call.** [request] and [rate] are the customer's; [accept], [transfer], [status],
/// [queue], [canned] and [suggest] are an agent's; [close] is either side's. The server checks the
/// caller against the session's holder on every one of them, so an agent-shaped call from a
/// customer is `1103`, not a privilege escalation.
///
/// **The conversation is not here.** Everything a customer and an agent say to each other is an
/// ordinary single chat between the customer and the desk account, sent with `msg.send` and read
/// with `msg.history`. These nine verbs only move the *assignment* around it — which is why an
/// in-app support screen is a chat screen plus [request] and [rate].
///
/// **A deployment older than this build answers `1008 UnsupportedOperation`** rather than a
/// desk-specific code; neither retrying nor re-authenticating changes it.
///
/// 两种角色共用一个命名空间，「你是谁」由会话判定。聊天不在这里：客户与坐席之间就是一条普通单聊，
/// 这九个动词只负责「谁来接」。
final class ImDeskApi extends _Namespace {
  const ImDeskApi(super.requester);

  /// `desk.request`. Asks for a person, and returns the session — a new one, or the caller's own
  /// open one. Idempotent, so the button needs no guard. [ImDeskSession.state] says what happened:
  /// [ImDeskSessionState.queued] means waiting, [ImDeskSessionState.assigned] means an idle agent
  /// took it in the same call.
  Future<ImDeskSession> request([ImDeskRequest? request, ImCancelToken? cancel]) => decodeOne(
        'desk.request',
        (request ?? const ImDeskRequest()).toJson(),
        cancel,
        ImDeskSession.fromJson,
      );

  /// `desk.accept`. Takes a session: the named one, or the next one waiting when no id is given.
  ///
  /// An empty queue is `1002`, which a workbench polling for work should read as "nothing waiting";
  /// being at capacity is `1205`, which is **not** retryable — finish a session first.
  /// 队列为空答 1002 而不是空成功；已满答 1205，解法是先结掉一个，不是重试。
  Future<ImDeskSession> accept([ImDeskAcceptRequest? request, ImCancelToken? cancel]) => decodeOne(
        'desk.accept',
        (request ?? const ImDeskAcceptRequest()).toJson(),
        cancel,
        ImDeskSession.fromJson,
      );

  /// `desk.transfer`. Hands a session on — to a named agent, a skill queue, or back to its own
  /// queue. Only an assigned session can be transferred (`1006` otherwise), and only by its holder
  /// or a supervisor (`1103`).
  Future<void> transfer(ImDeskTransferRequest request, [ImCancelToken? cancel]) =>
      sendUnit('desk.transfer', request.toJson(), cancel);

  /// `desk.close`. Ends a session; either side may. **Closing an already-closed session succeeds**,
  /// which is what makes a retry after a timeout safe. Leaving [ImDeskCloseRequest.inviteRating]
  /// null still invites.
  Future<void> close(ImDeskCloseRequest request, [ImCancelToken? cancel]) =>
      sendUnit('desk.close', request.toJson(), cancel);

  /// `desk.status`. Sets this agent's availability and renews their heartbeat. **Call it on a
  /// timer**, not only when the agent changes status: the roster drops an agent whose console has
  /// stopped saying anything.
  /// 要按心跳周期调用：名册会把不再说话的坐席回收并重排它的会话。
  Future<void> status(ImDeskStatusRequest request, [ImCancelToken? cancel]) =>
      sendUnit('desk.status', request.toJson(), cancel);

  /// `desk.queue`. The queue as a supervisor watches it. Takes no arguments — it is the whole
  /// desk. [ImDeskQueueView.avgFirstResponseSeconds] is null when nothing is measurable.
  Future<ImDeskQueueView> queue([ImCancelToken? cancel]) =>
      decodeOne('desk.queue', null, cancel, ImDeskQueueView.fromJson);

  /// `desk.rate`. The customer rates a finished session, 1–5, in reply to the 1807 notice.
  /// Accepted once, only inside the rating window (`1006` otherwise); `1203` when ratings are off.
  Future<void> rate(ImDeskRateRequest request, [ImCancelToken? cancel]) =>
      sendUnit('desk.rate', request.toJson(), cancel);

  /// `desk.canned`. The canned replies in this centre's phrasebook. Read-only here.
  ///
  /// **Pass your own member id as [ImDeskCannedRequest.ownerMemberId]** for "shared, plus mine":
  /// leaving it null lists every member's personal entries, because the server does not narrow by
  /// caller on this route.
  Future<List<ImDeskCannedReply>> canned([ImDeskCannedRequest? request, ImCancelToken? cancel]) =>
      decodeList(
        'desk.canned',
        (request ?? const ImDeskCannedRequest()).toJson(),
        cancel,
        ImDeskCannedReply.fromJson,
      );

  /// `desk.suggest`. Up to three model-written drafts for the session this agent holds. Nothing
  /// here reaches the customer. `1203` when the tenant has configured no LLM; `1005` when the model
  /// did not answer.
  Future<List<String>> suggest(ImDeskSuggestRequest request, [ImCancelToken? cancel]) async =>
      imStringList(await rawData('desk.suggest', request.toJson(), cancel));
}

// ---------------------------------------------------------------------------- room (T4)

/// `room.*` — chat rooms: live-stream rooms and broadcast halls, where thousands talk at once and
/// nobody needs yesterday's backlog (T4).
///
/// **A room message is not a conversation message.** It travels on `ImClient.messages` with `seq`
/// 0 and conversation id `r_<roomId>` ([ImRoom.conversationIdOf]), is never stored, never repaired
/// and never moves a cursor; a frame lost to a bad network is simply gone. That is the trade a room
/// makes for scale, and it is why [send] is here and not a `msg.send` with a different address:
/// its result's `seq` is always 0 and must not be read as a position.
///
/// **Membership belongs to this connection.** After a reconnect, [join] again — the server has
/// forgotten this socket and this package does not rejoin on its own. The `room.muted`,
/// `room.kicked` and `room.destroyed` events arrive on `ImClient.roomEvents`.
///
/// **Rooms are created and destroyed by the tenant's backend** (`POST /v1/rooms`,
/// `DELETE /v1/rooms/{id}`). A room id nobody created, or one destroyed, is `1600` from [join],
/// [send], [mute] and [kick] only: [onlineCount] answers 0 and [memberList] an empty sample, because
/// the server skips the existence check on those two, and [quit] never fails. A counter that polls
/// [onlineCount] will not notice a destroyed room; `room.destroyed` on `ImClient.roomEvents` does.
///
/// 聊天室消息 seq 恒为 0：不入库、不补洞、不动游标，丢了就是丢了——这是聊天室换取规模的代价。
/// 成员身份属于连接，重连后要重新 join。房间由租户后端经 REST 创建与销毁。
/// 不存在或已销毁的房间只有 join / send / mute / kick 回 1600；onlineCount 回 0、memberList 回空抽样，
/// quit 永不失败——靠轮询在线人数发现不了房间被销毁，要听 room.destroyed 事件。
final class ImRoomApi extends _Namespace {
  const ImRoomApi(super.requester);

  /// `room.join`. Enters the room on this connection and returns it, its online count, and its
  /// recent messages (oldest first). Joining again is harmless. `1601` when the room is at
  /// [ImChatRoom.maxOnline].
  Future<ImRoomJoinResult> join(ImRoomIdRequest request, [ImCancelToken? cancel]) =>
      decodeOne('room.join', request.toJson(), cancel, ImRoomJoinResult.fromJson);

  /// `room.quit`. Leaves the room on this connection. Never fails for a room-specific reason.
  Future<void> quit(ImRoomIdRequest request, [ImCancelToken? cancel]) =>
      sendUnit('room.quit', request.toJson(), cancel);

  /// `room.send`. Broadcasts one message to whoever is in the room right now.
  ///
  /// The caller must have joined (`1602` otherwise, including after being kicked); a muted member
  /// is `1506`, anyone but the owner and admins during a room-wide mute `1603`, a room over its
  /// budget `1003`. **The result's `seq` is always 0** and its `conversationId` is `r_<roomId>`;
  /// nothing here writes a cursor from it. A shadow-banned sender gets an ordinary success, and
  /// only they see the message.
  /// 结果的 seq 恒为 0，这里不会据此写任何游标。
  Future<ImSendResult> send(ImRoomSendRequest request, [ImCancelToken? cancel]) =>
      decodeOne('room.send', request.toJson(), cancel, ImSendResult.fromJson);

  /// `room.onlineCount`. How many are in the room, across the cluster. The server answers a bare
  /// number rather than an object. **An unknown or destroyed room answers 0, not `1600`**: this is
  /// polled for a viewer counter and the server skips the existence check.
  /// 不存在或已销毁的房间回 0，不回 1600。
  Future<int> onlineCount(ImRoomIdRequest request, [ImCancelToken? cancel]) async =>
      imIntOr(await rawData('room.onlineCount', request.toJson(), cancel));

  /// `room.memberList`. **A sample of user ids, one membership shard per page — not the roster.**
  /// Page on [ImPage.hasMore] / [ImPage.nextCursor] only; a page may be short, or empty, with
  /// more to come. An unknown or destroyed room is an empty sample, not `1600`.
  /// 返回的是抽样，不是全量名单；只按 hasMore / nextCursor 翻页。不存在的房间回空抽样，不回 1600。
  Future<ImPage<String>> memberList(ImRoomCursorRequest request, [ImCancelToken? cancel]) async {
    final Map<String, dynamic> json =
        imMap(await rawData('room.memberList', request.toJson(), cancel));
    return ImPage<String>(
      items: imStringList(json['items']),
      hasMore: imBool(json['hasMore']),
      nextCursor: imString(json['nextCursor']),
      total: imInt(json['total']),
    );
  }

  /// `room.mute`. Mutes or unmutes one member, or the whole room — see [ImRoomMuteRequest] for why
  /// `untilMs` decides which. Owner and admins only (`1103`); never the owner (`1511`). Everyone in
  /// the room hears `room.muted`.
  Future<void> mute(ImRoomMuteRequest request, [ImCancelToken? cancel]) =>
      sendUnit('room.mute', request.toJson(), cancel);

  /// `room.kick`. Removes a member from the room. Owner and admins only (`1103`); never the owner
  /// (`1511`). Everyone in the room hears `room.kicked`.
  Future<void> kick(ImRoomKickRequest request, [ImCancelToken? cancel]) =>
      sendUnit('room.kick', request.toJson(), cancel);
}

// ---------------------------------------------------------------------------- keys (T4)

/// `keys.*` — the end-to-end-encryption key directory (T4): publish, upload, remaining, claim,
/// devices, revoke, safetyNumber.
///
/// **The directory stores and hands out public keys; this package performs no cryptography.** Every
/// key, prekey and signature is an opaque standard-base64 string the application's own crypto
/// library produced, sent and returned unchanged (see `keys.dart`). Generating keys, signing the
/// signed prekey, running X3DH and encrypting messages are the application's.
///
/// **`keys.claim` is a write:** it consumes one of the peer device's one-time prekeys. Never call it
/// speculatively, and never retry it as if it were idempotent.
///
/// **Not gated:** no add-on, plan or app setting — `e2ee.enabled` included — switches these calls
/// off, and no event follows any of them (a revoke, an identity change, a low pool push nothing).
///
/// 密钥目录只存取公钥，本包不做任何加密运算：生成密钥、给签名预密钥签名、X3DH、加密消息都是应用自己的事。
/// keys.claim 是写操作（消耗对方一个一次性密钥），不要预取、不要当幂等请求重试。不受 e2ee.enabled 等任何设置
/// 约束；这些调用之后都没有推送事件。
final class ImKeysApi extends _Namespace {
  const ImKeysApi(super.requester);

  /// `keys.publish`. Publishes **this device's** identity key, signed prekey and, optionally, a
  /// first batch of one-time prekeys — at first login on a device, and again to rotate the signed
  /// prekey. The device and platform are the connection's. Publishing again **replaces** the
  /// identity, signed prekey and algorithm and **keeps** the one-time pool (appending to it) unless
  /// the identity key changed. Refusals and limits are on [ImPublishKeysRequest].
  /// 再次发布替换身份与签名预密钥、保留并追加一次性密钥池（身份密钥变了则旧池先删）。
  Future<void> publish(ImPublishKeysRequest request, [ImCancelToken? cancel]) =>
      sendUnit('keys.publish', request.toJson(), cancel);

  /// `keys.upload`. **Appends** one-time prekeys to this device's pool (100 at most per call and per
  /// device). Call it when [remaining] runs low. `1002` before this device has published.
  /// 追加到当前设备的一次性密钥池；余量低时调用。没发布过是 1002。
  Future<void> upload(ImUploadOneTimeKeysRequest request, [ImCancelToken? cancel]) =>
      sendUnit('keys.upload', request.toJson(), cancel);

  /// `keys.remaining`. How many one-time prekeys one of the caller's own devices has left — the
  /// connected one without a request. The server answers a bare number; an unknown device is 0,
  /// not an error.
  /// 不带请求即当前设备；服务端回一个裸数字，不存在的设备回 0。
  Future<int> remaining([
    ImRemainingKeysRequest request = const ImRemainingKeysRequest(),
    ImCancelToken? cancel,
  ]) async =>
      imIntOr(await rawData('keys.remaining', request.toJson(), cancel));

  /// `keys.claim`. One device's bundle, to open a session with it.
  ///
  /// **Not idempotent: it consumes** one of that device's one-time prekeys (oldest first), so its
  /// [remaining] drops by one. Never prefetch, never retry after a timeout — a second claim takes a
  /// second key. When the pool is empty the claim still succeeds, with
  /// [ImPreKeyBundle.oneTimePreKey] null. Claiming one's own device is allowed and drains one's own
  /// pool. `1002` ("device has published no keys") for a device with no keys — unknown, never
  /// published, or revoked; `1005` when the directory is unavailable.
  /// 不幂等：每次领取消耗对方一个一次性密钥，不要预取、超时后不要重试。池空了照样成功，oneTimePreKey 为 null。
  Future<ImPreKeyBundle> claim(ImClaimBundleRequest request, [ImCancelToken? cancel]) =>
      decodeOne('keys.claim', request.toJson(), cancel, ImPreKeyBundle.fromJson);

  /// `keys.devices`. Every device a user has keys published for — the caller's own without a
  /// request. **A bare list in no particular order**; an unknown user is an empty list, not an
  /// error. An encrypted message is one ciphertext per device on this list.
  /// 不带请求即自己的设备；裸数组、顺序不定；不存在的用户回空列表。
  Future<List<ImDeviceKeyInfo>> devices([
    ImDeviceKeysRequest request = const ImDeviceKeysRequest(),
    ImCancelToken? cancel,
  ]) =>
      decodeList('keys.devices', request.toJson(), cancel, ImDeviceKeyInfo.fromJson);

  /// `keys.revoke`. Forgets one of the caller's own devices' keys — typically a lost one, so it is
  /// named rather than defaulted (`1001` when blank). Revoking an unknown device succeeds; revoking
  /// the connected one is allowed. Afterwards a claim on it is `1002` and the safety number changes;
  /// no event says so.
  /// 吊销自己的某台设备；deviceId 必填。不存在的设备照样成功；之后领取是 1002、安全码随之改变，没有事件。
  Future<void> revoke(ImRevokeDeviceRequest request, [ImCancelToken? cancel]) =>
      sendUnit('keys.revoke', request.toJson(), cancel);

  /// `keys.safetyNumber`. The fingerprint two users compare out of band to confirm nobody is in the
  /// middle — 12 groups of 5 digits separated by single spaces, the server's bare string, and the
  /// same in both directions. It is built from both user ids and every identity key of each side, so
  /// it changes when either adds or revokes a device or changes an identity key (not on prekey
  /// rotation or use). `1002` when either side has no devices.
  /// 两端各自算出的安全码相同；任何一方增删设备或换身份密钥都会变。任一方没有设备是 1002。
  Future<String> safetyNumber(ImSafetyNumberRequest request, [ImCancelToken? cancel]) async =>
      imStringOr(await rawData('keys.safetyNumber', request.toJson(), cancel));
}
