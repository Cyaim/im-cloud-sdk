import 'dart:async';
import 'dart:math';

import 'api.dart';
import 'backoff.dart';
import 'cancel.dart';
import 'connection.dart';
import 'cursor_store.dart';
import 'cursors.dart';
import 'desk.dart';
import 'device_logs.dart';
import 'log_store.dart';
import 'models.dart';
import 'options.dart';
import 'protocol.dart';
import 'requests.dart';
import 'room.dart';
import 'streaming.dart';

/// The client applications use.
///
/// Beyond wrapping commands, this owns the one thing every correct IM client must do and most
/// hand-rolled ones do not: it keeps two cursors per conversation, notices when an arriving message
/// skips a number, pulls the missing range before delivering it, and — the part four of the five
/// Cyaim SDKs used to get wrong — **remembers those cursors across a process restart.**
///
/// A client that cold-starts with no cursors reports nothing in `conn.sync`, gets no gap back
/// (the server can only diff against what you tell it), adopts the server's newest `maxSeq`, and
/// silently skips every message that arrived while the app was closed. No error, no log line,
/// nothing later that corrects it. [ImOptions.cursorStore] is a required argument because that is
/// the only fix that cannot be forgotten.
///
/// 客户端必须做、而多数自研客户端没做的事：按会话记录游标并跨进程持久化。
/// 冷启动时不上报游标，服务端就报不出空洞，客户端会直接采纳最新 seq——离线期间的消息全部静默丢失。
///
/// Delivery is **at-least-once**. The application must be idempotent on
/// [ImMessage.messageId], and must call [commit] once a message is durably in its own store.
class ImClient {
  ImClient(this.options)
      : _connection = ImConnection(options),
        _cursors = ImCursors(
          options.cursorStore,
          scope: ImCursorScope.of(
            endpoint: options.endpoint,
            appId: options.appId,
            userId: options.userId,
          ),
          debounce: options.cursorSaveDebounce,
          onWarning: options.logger,
        ) {
    conn = ImConnApi(_connection);
    msg = ImMsgApi(_connection, onSent: _rememberOwnSend);
    conv = ImConvApi(_connection);
    user = ImUserApi(_connection);
    friend = ImFriendApi(_connection);
    group = ImGroupApi(_connection);
    media = ImMediaApi(_connection);
    push = ImPushApi(
      _connection,
      isConnected: () => _connection.state == ImConnectionState.open,
      logger: options.logger,
    );
    moderation = ImModerationApi(_connection);
    diag = ImDiagApi(_connection);
    desk = ImDeskApi(_connection);
    room = ImRoomApi(_connection);
    keys = ImKeysApi(_connection);

    // Defaulted rather than required, unlike the cursor store, and the asymmetry is deliberate:
    // losing cursors loses a user's messages, while losing logs loses a diagnostic (ADR-003).
    // 与游标存储不同这里有默认值：丢游标丢的是用户的消息，丢日志丢的是一次排障。
    log = ImLog(options.logStore ?? ImLogStore.inMemory(), options.logger);
    _deviceLogs = ImDeviceLogs(
      diag: diag,
      log: log,
      deviceId: options.deviceId,
      upload: options.deviceLogUploader,
    );

    _cursors.onSaveError = (Object error) => _raise(ImException(
          ImErrorCode.serviceUnavailable,
          'the cursor store failed to save ($error). Cursors are correct in memory but will not '
          'survive a restart, which is the state that loses messages.',
        ));

    _connection.on(ImPushTarget.message, _handleMessage);

    // A log request arrives inside evt.system rather than on a target of its own, so a client built
    // before this feature existed receives an action it does not recognise and ignores it. A new
    // target would instead be silently dropped by every existing build, and there would be no way
    // to tell that apart from a device that was offline (ADR-003).
    // 走 evt.system 里的一个 action 而不是新事件名：旧版本收到不认识的 action 会忽略它，那是对的。
    _connection.on(ImPushTarget.system, (ImFrame frame) {
      unawaited(_deviceLogs.onSystemEvent(frame.body?.data));
    });
    _states = _connection.states.listen((ImConnectionState state) {
      if (state == ImConnectionState.open) {
        // A new connection: a repair retry armed on the previous one never fires on this one.
        _connectionEpoch++;
        unawaited(_onConnected());
      } else {
        // Leaving open: every pending same-connection retry belongs to the socket that is gone. The
        // next run takes them over (CONTRACT §5.6 step 9 keeps those conversations listed).
        _dropRepairRetries();
      }
    });
  }

  /// `conn.sync` returns at most 200 conversations per page and clamps anything outside 1…500 to
  /// 200, so asking for 200 is asking for what you will get.
  static const int _resumePageLimit = 200;

  /// `MessageService.SyncAsync` clamps `limit` to 500. Asking for more silently returns 500 and an
  /// SDK that ignored `hasMore` would leave the rest as a permanent hole.
  static const int _msgSyncPageLimit = 500;

  /// A `conn.sync` run that pages this many times has met a server bug, not a large account:
  /// 200 conversations a page is 40,000 conversations. Stopping is right, and stopping *without*
  /// advancing `conversationCursor` is what makes the next run re-read rather than skip.
  static const int _maxResumePages = 200;

  final ImOptions options;
  final ImConnection _connection;
  final ImCursors _cursors;

  /// `conn.*` — heartbeat, reauth, sync.
  late final ImConnApi conn;

  /// `msg.*` — send, sync, history, recall, delete, typing, edit, forward, react, receipt; and
  /// pin, unpin, pins, favourite, unfavourite, favourites, burn, search, receiptDetail (T3); and
  /// streamBegin, streamAppend, streamComplete, streamAbort (T4) — see [streamEvents].
  late final ImMsgApi msg;

  /// `conv.*` — list, get, read, unreadTotal, setting, delete, clear, markUnread.
  late final ImConvApi conv;

  /// `user.*` — me, profile, batchProfile, updateProfile, presence, subscribe/unsubscribe,
  /// setStatus.
  late final ImUserApi user;

  /// `friend.*` — contacts, applications, blocklist, remarks.
  late final ImFriendApi friend;

  /// `group.*` — create, info, update, dismiss, memberList, joined, invite, kick, quit, join; and
  /// the administration calls of T3: transfer, applicationList, handleApplication, setRole, mute,
  /// muteMember, setNickname, announcement.
  late final ImGroupApi group;

  /// `media.*` — upload tickets and download URLs.
  late final ImMediaApi media;

  /// `push.*` — offline notification registration and the tap that closes the funnel. See
  /// [ImPushApi] for the token lifecycle.
  late final ImPushApi push;

  /// `moderation.*` — reporting a user or a message. The other half of [friend]'s blocklist, and
  /// app-store review wants both.
  late final ImModerationApi moderation;

  /// `diag.*` — this device's half of troubleshooting. Driven by the client; see [ImDiagApi].
  late final ImDiagApi diag;

  /// `desk.*` — the customer-service desk (T4): a customer asking for a person and rating them, an
  /// agent taking, transferring and closing sessions. The conversation itself is an ordinary chat;
  /// see [ImDeskApi].
  late final ImDeskApi desk;

  /// `room.*` — chat rooms (T4): join, quit, send, onlineCount, memberList, mute, kick. A room's
  /// messages arrive on [messages] with `seq` 0 and never touch a cursor; see [ImRoomApi].
  late final ImRoomApi room;

  /// `keys.*` — the end-to-end-encryption key directory (T4): publish, upload, remaining, claim,
  /// devices, revoke, safetyNumber. This package carries the keys and performs no cryptography; see
  /// [ImKeysApi].
  late final ImKeysApi keys;

  /// The SDK's own runtime log: written here, read when the server asks this device for it.
  ///
  /// Exposed so an application can add its own lines — the ones that explain what the *user* was
  /// doing when it went wrong, which the SDK cannot see and which are usually the half that makes a
  /// log worth reading.
  /// 公开出来是为了让应用写自己的行：SDK 看不见用户当时在做什么，而那往往是让日志值得读的那一半。
  late final ImLog log;

  late final ImDeviceLogs _deviceLogs;

  /// One in-flight worker per conversation. This is what guarantees the ordering rule: for a given
  /// conversation, messages reach the application in seq order and never concurrently, a live
  /// message arriving during a repair is held and delivered after it, and two repairs for one
  /// conversation never run at once.
  final Map<String, Future<void>> _lanes = <String, Future<void>>{};

  final StreamController<ImMessage> _messages = StreamController<ImMessage>.broadcast();
  final StreamController<ImException> _errors = StreamController<ImException>.broadcast();
  final StreamController<String> _reloads = StreamController<String>.broadcast();

  StreamSubscription<ImConnectionState>? _states;
  Future<void>? _loading;
  bool _loadInFlight = false;

  /// The connection ([_connectionEpoch]) the latest load attempt was made for. A failed load is
  /// retried once per connection, not twice for the one [connect] has just loaded for.
  int _loadAttemptEpoch = -1;
  bool _closed = false;

  /// Bumped every time the connection opens. A repair retry belongs to the connection it failed on
  /// and is checked against this when it is armed, when its timer fires and when its request
  /// returns (CONTRACT §5.10).
  int _connectionEpoch = 0;

  /// Bumped by every `conn.sync` run. A run overtaken by a newer one (a reconnect while it was in
  /// flight) must not move `conversationCursor` from pages the newer run has already passed.
  int _resumeGeneration = 0;

  /// One pending same-connection repair retry per conversation (CONTRACT §5.10).
  final Map<String, _RepairRetry> _repairRetries = <String, _RepairRetry>{};

  /// The most recent repair failure per conversation, for the one report at the backoff ceiling.
  final Map<String, Object> _lastRepairError = <String, Object>{};

  /// The jitter of the repair retry. Not injectable: tests pin the range, not one draw.
  final Random _random = Random();

  ImConnectionState get state => _connection.state;

  Stream<ImConnectionState> get states => _connection.states;

  Stream<ImKickEvent> get kicks => _connection.kicks;

  /// Every message, in seq order per conversation, gaps already repaired.
  ///
  /// Delivery is at-least-once: a cold start redelivers anything the application received but never
  /// [commit]ted, and a repair can hand a seq above a hole over a second time. Within one process a
  /// reconnect does not replay what was already handed over. Deduplicate on [ImMessage.messageId].
  Stream<ImMessage> get messages => _messages.stream;

  /// Session-level failures that no single call is waiting on: a cursor store that would not load
  /// or save, a `conn.sync` run that was interrupted, a gap repair still failing when its
  /// same-connection retry reaches the 30 s ceiling (CONTRACT §5.10, reported once per retry).
  ///
  /// These are surfaced rather than logged because §5.8 requires it — a store that failed to load
  /// looks exactly like a fresh install to the adoption branch, and only the application can decide
  /// whether to re-derive its cursors from its own database or accept a re-download.
  Stream<ImException> get errors => _errors.stream;

  /// A conversation the SDK deliberately did **not** backfill: the gap was wider than
  /// [ImOptions.maxAutoRepairSeq], or a repair loop hit its iteration cap.
  ///
  /// The cursor has been advanced past the hole and committed, so no later message will look like
  /// a gap — which means **nothing else will ever mention this**. Reload the conversation from
  /// `msg.history`. Both halves are mandatory and this event is the half an application cannot
  /// reconstruct for itself.
  /// 这段消息 SDK 主动不补，游标已经推过去了；不重新拉取就是 UI 上一个永远没人提起的洞。
  Stream<String> get conversationNeedsReload => _reloads.stream;

  /// Any other server event, decoded from the frame's payload.
  ///
  /// The underlying subscription is created when the stream is first listened to and torn down
  /// when the last listener leaves, so a caller that stops listening stops costing anything —
  /// a controller wired up eagerly would keep the connection callback alive forever.
  Stream<Map<String, dynamic>> events(String target) {
    late final StreamController<Map<String, dynamic>> controller;
    void Function()? unsubscribe;

    controller = StreamController<Map<String, dynamic>>.broadcast(
      onListen: () {
        unsubscribe = _connection.on(target, (ImFrame frame) {
          final Object? data = frame.body?.data;
          if (data is Map<String, dynamic> && !controller.isClosed) controller.add(data);
        });
      },
      onCancel: () async {
        unsubscribe?.call();
        unsubscribe = null;
        await controller.close();
      },
    );

    return controller.stream;
  }

  /// `evt.desk`, decoded: what happened to a desk session, or to this agent's workbench.
  ///
  /// Not an endpoint, so it lives here rather than on [desk]. Frames arrive for **agents**; a
  /// customer's half of the desk is the 1801–1807 notices in [messages], which
  /// [readDeskNotification] tells apart from chat. A frame whose `event` this
  /// build does not know is dropped here rather than delivered half-built.
  ///
  /// 坐席侧的 evt.desk。event 不认识的帧在这里丢掉，而不是半成品地交给应用。
  Stream<ImDeskEvent> get deskEvents => events(ImPushTarget.desk)
      .map(ImDeskEvent.tryParse)
      .where((ImDeskEvent? event) => event != null)
      .cast<ImDeskEvent>();

  /// The `room.*` events, decoded: `room.muted`, `room.kicked`, `room.destroyed`, and any `room.`
  /// name a newer server adds (delivered with its body rather than dropped).
  ///
  /// They arrive inside `evt.system`, which also carries events that are not about rooms — the
  /// device-log request this client answers by itself. This stream is a second listener on that
  /// target and keeps only names starting with `room.`; it never consumes or reorders anything
  /// another listener needs. A room's *messages* are not here: they arrive on [messages] with
  /// `seq` 0.
  ///
  /// 聊天室事件经 evt.system 到达。这里是该目标上的另一个监听者，只保留 `room.` 开头的事件，
  /// 不影响设备日志等其他处理；聊天室消息本身在 messages 里（seq 为 0）。
  Stream<ImRoomEvent> get roomEvents => events(ImPushTarget.system)
      .map(ImRoomEvent.tryParse)
      .where((ImRoomEvent? event) => event != null)
      .cast<ImRoomEvent>();

  /// `evt.stream`, decoded: the opening frame, each fragment, and the terminal frame of every
  /// streamed reply in a conversation this user is in — including the ones this user produces, on
  /// every one of their connections.
  ///
  /// **These frames are not messages and never go near the message path**: no seq, no cursor, no
  /// gap repair, no `msg.sync`, and nothing replays them after a reconnect. Put them together with
  /// [ImStreamAssembler]; on a hole, a midway join or a missed terminal frame, do not repair —
  /// the completed stream arrives on [messages] as an ordinary message with a real seq, through the
  /// normal cursor and repair path, before or after its terminal frame. Match the two on
  /// [ImStreamEvent.messageId].
  ///
  /// 流式回复的帧不是消息，完全不进消息路径：没有 seq、不动游标、不补洞、重连后也不重放。
  /// 用 ImStreamAssembler 拼；遇到洞、中途加入或漏了终帧都不要修——收流后的普通消息会经 messages
  /// 照常到达（早于或晚于终帧），按 messageId 对上。
  Stream<ImStreamEvent> get streamEvents => events(ImPushTarget.stream)
      .map(ImStreamEvent.tryParse)
      .where((ImStreamEvent? event) => event != null)
      .cast<ImStreamEvent>();

  /// Loads the cursor store, then opens the socket. Idempotent.
  Future<void> connect() async {
    // A load is made for the connection about to open — or for this one, if it is already open.
    await _loadCursors(_connection.state == ImConnectionState.open
        ? _connectionEpoch
        : _connectionEpoch + 1);
    _cursors.resumeWriteRetries();
    await _connection.connect();
  }

  /// Closes the socket and flushes cursors. The client stays usable — call [connect] again.
  ///
  /// **Disconnecting never unregisters the push token**, and that is the entire point of a push
  /// token: a dead socket is precisely the state offline push exists to serve. Use [logout] when
  /// the user is actually leaving.
  Future<void> disconnect() async {
    _dropRepairRetries();
    // Stop retrying failed writes first, then try this last flush once (a failure is still
    // reported): a disconnected instance must not keep writing its old snapshot over what a newer
    // instance on the same store writes later (CONTRACT §5.5).
    _cursors.dispose();
    await _cursors.flush();
    await _connection.close();
  }

  /// Ends the session properly: `push.unregister` **first**, then close.
  ///
  /// The order is not stylistic. After the socket closes there is no authenticated channel and the
  /// SDK cannot remove the token at all — the user keeps getting notifications on a handset they
  /// logged out of, and only the tenant backend can clean that up afterwards with
  /// `DELETE /v1/users/{userId}/push-tokens/{deviceId}`.
  ///
  /// [clearCursors] defaults to false, matching the lifetime rule in §5.3: **the cursor store and
  /// the application's message store have exactly one lifetime.** Pass true only if this logout
  /// also clears the local messages. An app that keeps messages for a fast re-login keeps the
  /// cursors too — clearing one and not the other leaves either an empty conversation that never
  /// refills, or a full re-download.
  ///
  /// 登出必须先 push.unregister 再断开：断开之后没有已鉴权的通道，token 就再也删不掉了。
  Future<void> logout({bool clearCursors = false}) async {
    if (_connection.state == ImConnectionState.open && push.token != null) {
      try {
        await push.unregister();
      } catch (error) {
        options.logger(
          'push.unregister failed on logout: $error. The token stays registered until the tenant '
          'backend removes it with DELETE /v1/users/{userId}/push-tokens/{deviceId}.',
        );
      }
    }

    push.clearToken();

    // The in-memory received marks describe what this signed-in session was shown; they are not
    // part of the cursor store and do not survive the user leaving, whichever way the store goes.
    _cursors.forgetReceived();
    _dropRepairRetries();
    _cursors.dispose();

    if (clearCursors) {
      await _cursors.clear();
    } else {
      await _cursors.flush();
    }

    await _connection.close();
  }

  /// Final teardown. Closes the event streams; the client cannot be reused afterwards.
  ///
  /// Separate from [disconnect] because closing the message stream on an ordinary disconnect would
  /// mean a reconnect delivers nothing — connect and disconnect are meant to be a pair you can run
  /// as often as the network requires.
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;

    await _states?.cancel();
    _states = null;
    _dropRepairRetries();
    _cursors.dispose();
    await _connection.close();
    await _messages.close();
    await _errors.close();
    await _reloads.close();
  }

  // ---------------------------------------------------------------- cursors

  /// Tells the SDK that everything up to [seq] in [conversationId] is **durably stored by the
  /// application**. Monotonic: a lower seq is ignored, not an error.
  ///
  /// Call it after your own write completes, not when the listener returns. A callback returning
  /// means the message reached your process's memory, which is exactly the state a crash loses,
  /// and the SDK will not infer durability from it — a cursor that is confidently wrong is worse
  /// than one that is behind.
  ///
  /// A commit never carries the stored cursor over a hole (CONTRACT §5.2(4)): one above what this
  /// process received contiguously is held, and lands when the hole below it has been repaired. For
  /// a conversation the SDK has no record of at all (no stored entry, nothing received — say, before
  /// the first [connect]), the commit establishes the position, and the next run repairs from above
  /// it; it is written once the store has been read, never before.
  ///
  /// 请在自己写库成功之后调用，而不是在回调返回时。回调返回只说明消息进了内存，崩溃就没了。
  Future<void> commit(String conversationId, int seq) => _cursors.commit(conversationId, seq);

  /// Highest seq handed to the application in this process. In memory only; resets on every
  /// connect to `max(committedSeq, what this process received contiguously)` (CONTRACT §5.2(2)) —
  /// so a reconnect does not hand over again what was already handed over, while a cold start
  /// replays everything above [committedSeq].
  int deliveredSeq(String conversationId) => _cursors.deliveredOf(conversationId);

  /// Highest seq the application has [commit]ted. This, and only this, is reported to the server.
  int committedSeq(String conversationId) => _cursors.committedOf(conversationId);

  /// The cursors as they stand, for a diagnostics screen or an export.
  ImCursorSnapshot get cursors => _cursors.snapshot;

  /// True when [ImOptions.cursorStore] failed to load and every cursor is frozen, until a later
  /// load — tried again on every connect — succeeds.
  ///
  /// The SDK will not adopt, advance anything by itself, or write the store while this is true,
  /// because a failed load and a fresh install are indistinguishable to the adoption branch
  /// (adopting destroys history sitting intact in the application's own database), and a write
  /// would replace every stored position with the few this session has seen. Re-derive your
  /// cursors with [commit] — it is monotonic precisely so you can; it is kept in memory and
  /// written once the store loads — or accept a re-download.
  bool get cursorsFrozen => _cursors.loadFailed;

  /// True when the store held cursors for a different `(host, appId, userId)` and the SDK discarded
  /// them rather than replaying another account's position into this one (§5.3).
  ///
  /// Worth surfacing: it means this account re-downloads, and it means the store is shared across
  /// logins where it should be keyed per account with [ImCursorScope.storageKey].
  bool get cursorScopeRejected => _cursors.foreignScopeRejected;

  /// Writes any debounced commit through now. **Call this from the platform's background/suspend
  /// signal** (`AppLifecycleState.paused`), where a mobile OS may stop the process without warning.
  Future<void> flushCursors() => _cursors.flush();

  /// Drops every cursor and empties the store. Use it only alongside clearing the application's
  /// own messages — see [logout].
  Future<void> clearCursors() => _cursors.clear();

  // ---------------------------------------------------------------- legacy flat surface
  //
  // These nine predate the namespaced surface and appear in every README and sample, so they stay
  // and delegate. They are the only permitted deviation from "the method name is the endpoint's
  // method part" (sdk/CONTRACT.md §4.2) — and note that four of them (setTyping, conversations,
  // markRead, totalUnread) already drifted from their endpoint names, which is the drift that rule
  // exists to stop. New code should use im.msg / im.conv.
  // 这九个是历史遗留的扁平方法，保留并转发；新代码请用命名空间。

  @Deprecated('Use im.msg.send(ImSendMessageRequest(…)). Removed in 2.0.')
  Future<ImSendResult> send({
    String? conversationId,
    String? receiverId,
    String? groupId,
    ImMessageContentType contentType = ImMessageContentType.text,
    required Map<String, dynamic> content,
    String? clientMsgId,
    List<String>? mentionedUserIds,
    bool mentionAll = false,
    String? quoteMessageId,
    Map<String, dynamic>? messageOptions,
  }) =>
      sendRequest(ImSendMessageRequest(
        conversationId: conversationId,
        receiverId: receiverId,
        groupId: groupId,
        contentType: contentType,
        content: content,
        clientMsgId: clientMsgId,
        mentionedUserIds: mentionedUserIds,
        mentionAll: mentionAll,
        quoteMessageId: quoteMessageId,
        options: messageOptions == null ? null : ImMessageOptions.fromJson(messageOptions),
      ));

  @Deprecated('Use im.msg.send(ImSendMessageRequest.text(…)). Removed in 2.0.')
  Future<ImSendResult> sendText({
    String? conversationId,
    String? receiverId,
    String? groupId,
    required String text,
  }) =>
      sendRequest(ImSendMessageRequest.text(
        text,
        conversationId: conversationId,
        receiverId: receiverId,
        groupId: groupId,
      ));

  @Deprecated('Use im.msg.history(ImHistoryRequest(…)). Removed in 2.0.')
  Future<ImPage<ImMessage>> history(
    String conversationId, {
    int? beforeSeq,
    int limit = 20,
  }) =>
      msg.history(ImHistoryRequest(
        conversationId: conversationId,
        beforeSeq: beforeSeq,
        limit: limit,
      ));

  @Deprecated('Use im.msg.recall(ImRecallMessageRequest(…)). Removed in 2.0.')
  Future<void> recall(String conversationId, String messageId, {String? reason}) =>
      msg.recall(ImRecallMessageRequest(
        conversationId: conversationId,
        messageId: messageId,
        reason: reason,
      ));

  @Deprecated('Use im.msg.react(ImReactRequest(…)). Removed in 2.0.')
  Future<void> react(String conversationId, String messageId, String emoji, {bool add = true}) =>
      msg.react(ImReactRequest(
        conversationId: conversationId,
        messageId: messageId,
        emoji: emoji,
        add: add,
      ));

  @Deprecated('Use im.msg.typing(ImTypingRequest(…)). Removed in 2.0.')
  Future<void> setTyping(String conversationId, {bool typing = true}) =>
      msg.typing(ImTypingRequest(conversationId: conversationId, typing: typing));

  @Deprecated('Use im.conv.list(ImListConversationsRequest(…)). Removed in 2.0.')
  Future<ImPage<ImConversationView>> conversations({
    int updatedAfter = 0,
    String? cursor,
    int limit = 50,
  }) =>
      conv.list(ImListConversationsRequest(
        updatedAfter: updatedAfter,
        cursor: cursor,
        limit: limit,
      ));

  @Deprecated('Use im.conv.read(ImReadRequest(…)). Removed in 2.0.')
  Future<void> markRead(String conversationId, int readSeq) =>
      conv.read(ImReadRequest(conversationId: conversationId, readSeq: readSeq));

  @Deprecated('Use im.conv.unreadTotal(). Removed in 2.0.')
  Future<int> totalUnread() => conv.unreadTotal();

  /// Exactly `im.msg.send`, which records the acknowledgement of your own send (CONTRACT §5.5).
  ///
  /// Public because the deprecated `send` and `sendText` both need it and neither may call a
  /// deprecated member. Prefer `im.msg.send`. Your own message does **not** come back on
  /// [messages] on the connection that sent it — the server excludes it — so the acknowledgement is
  /// where the client records it, once, inside `msg.send`.
  Future<ImSendResult> sendRequest(
    ImSendMessageRequest request, [
    ImCancelToken? cancel,
  ]) =>
      msg.send(request, cancel);

  /// Escape hatch for any endpoint the typed surface does not cover yet — the difference between
  /// "wait for the next SDK release" and "ship on Friday".
  ///
  /// It shares one code path with every typed method, so timeouts, cancellation and error mapping
  /// behave identically. It **never** participates in cursor logic: `invoke('msg.sync', …)`
  /// returns messages and moves nothing.
  ///
  /// ```dart
  /// // Any target by name, e.g. one the server gained after this release. Shown with
  /// // keys.remaining, which im.keys.remaining() also covers:
  /// final int left = await im.invoke<int>('keys.remaining', <String, Object?>{
  ///   'deviceId': deviceId,
  /// });
  /// ```
  Future<T> invoke<T>(String target, [Object? body, ImCancelToken? cancel]) =>
      _connection.request<T>(target, body, cancel);

  // ------------------------------------------------------------------ internals

  /// Reads the cursor store exactly once, before the first connect.
  ///
  /// A failure here is surfaced on [errors] and freezes every cursor (§5.8): nothing is adopted,
  /// advanced by the SDK, or **written to the store** until a load succeeds. It does **not** stop
  /// the connect: live delivery still works, and refusing to connect would turn a recoverable
  /// storage problem into a dead app.
  ///
  /// A failed load is tried again once per connection ([epoch]) — on the next [connect] and on
  /// every reconnect — before that connection's `conn.sync`. When one succeeds, the snapshot is
  /// merged with what the application committed meanwhile (`max`) and written at once.
  ///
  /// 加载失败：本连接内不采纳、不自行推进、不写存储；每次连接（含自动重连）在 conn.sync 之前重试一次，
  /// 成功后与期间的 commit 取 max 合并再落盘。
  Future<void> _loadCursors(int epoch) {
    final Future<void>? loading = _loading;
    if (loading != null &&
        (_loadInFlight || !_cursors.loadFailed || _loadAttemptEpoch >= epoch)) {
      return loading;
    }
    _loadAttemptEpoch = epoch;
    _loadInFlight = true;
    return _loading = _cursors.load().catchError((Object error) {
      _raise(ImException(
        ImErrorCode.serviceUnavailable,
        'the cursor store failed to load ($error). Until it loads no cursor will be adopted, '
        'advanced or written, because a failed load is indistinguishable from a fresh install: '
        'adopting would discard history you still hold, and writing would replace every stored '
        'position with the few this session has seen. The load is tried again on the next '
        'connect. Re-derive cursors with commit() — kept in memory, written once the store '
        'loads — or accept a re-download.',
      ));
    }).whenComplete(() => _loadInFlight = false);
  }

  Future<void> _onConnected() async {
    // §6.2 rule 1: register on every successful connect, not once at install — the vendor may
    // replace a token while the process is frozen and the server has no other way to learn it.
    // Deliberately not awaited before the resume: a slow push registration must never delay the
    // one path that repairs missing messages.
    unawaited(push.registerOnConnect());

    // Least urgent of the three and never awaited before the resume, for the same reason: a device
    // that cannot answer a log request is still a device that can chat, and gap repair is the one
    // path that must not wait for anything.
    // 三件里最不紧急，也同样不在补洞前面 await：答不出日志请求的设备仍然是能聊天的设备。
    unawaited(_deviceLogs.check());

    // A store that failed to load is tried again before this connection's conn.sync (once per
    // connection; the first connect has just tried). Not awaited when it has loaded: a resolved
    // `_loading` would still cost the resume a turn.
    if (_cursors.loadFailed) await _loadCursors(_connectionEpoch);

    await _resume();
  }

  /// The `conn.sync` run, exactly as `sdk/CONTRACT.md` §5.6 specifies it.
  ///
  /// Three things here are easy to get wrong and each is its own silent loss:
  ///
  /// - **The reset.** `deliveredSeq := max(committedSeq, mark)` first, for every conversation, or
  ///   the repair we are about to ask for is dropped as duplicate by the very cursor that was too
  ///   far ahead — and not back to `committedSeq`, or what was handed over is handed over again.
  /// - **Paging (step 7).** `conn.sync` returns at most 200 conversations a page. A user with more
  ///   gets gaps reported only for the first page; the rest are never repaired.
  /// - **Advancing `conversationCursor` only after a completed run whose every repair settled
  ///   (steps 8–9, rule C).** The list is sorted by `updatedAt` *descending*, so page 1 holds the
  ///   newest timestamp, and `ListUserConversationsAsync` filters `UpdatedAt > updatedAfter` — a
  ///   cursor pushed past a conversation whose repair failed means the server never lists it again
  ///   while it stays quiet. Re-reading a page is free; skipping one is permanent.
  ///
  /// 分页必须做完，`conversationCursor` 只能在整轮跑完、且本轮发起的每个补洞都 settle 之后推进。
  Future<void> _resume() async {
    // Runs even when the store failed to load. Nothing is adopted in that state — [ImCursors.adopt]
    // is a no-op — so the run cannot silently baseline anything; and if the application has
    // re-derived cursors with [commit], this is what repairs the gaps they describe.
    final int generation = ++_resumeGeneration;

    // §5.2(2), rule A: every conversation back to max(committedSeq, mark) before conn.sync.
    _cursors.resetDeliveredToBaseline();
    await _cursors.flush();

    String? cursor;
    int maxUpdatedAt = _cursors.conversationCursor;
    bool completed = false;
    // Rule C (§5.6 steps 8–9): one repair of this run that did not settle keeps
    // `conversationCursor` where it was, so the next run lists that conversation again.
    bool everyRepairSettled = true;
    int pages = 0;

    try {
      while (true) {
        final ImResumeResult result = await conn.sync(ImResumeRequest(
          convSeqs: _cursors.convSeqs,
          conversationCursor: _cursors.conversationCursor,
          cursor: cursor,
          limit: _resumePageLimit,
        ));

        // A reconnect that started a newer run while this one was in flight wins.
        if (generation != _resumeGeneration) return;

        final Map<String, int> maxSeqByConversation = <String, int>{};
        final Map<String, int> repairs = <String, int>{};
        bool adopted = false;

        for (final ImConversationView view in result.conversations) {
          final String conversationId = view.conversationId;
          maxSeqByConversation[conversationId] = view.maxSeq;
          if (view.updatedAt > maxUpdatedAt) maxUpdatedAt = view.updatedAt;

          if (!_cursors.knows(conversationId)) {
            // First sight: take the server's maxSeq rather than replaying a whole history into a
            // UI that has never shown it.
            _cursors.adopt(conversationId, view.maxSeq);
            adopted = true;
          } else if (!_cursors.loadFailed) {
            // Known: the range is ours to compute, from the baseline (§5.6 step 3, rule A).
            // `ConnController.Sync` diffs against `convSeqs` — committedSeq — and only for a
            // position above zero, so its `gapsFrom` is absent for a never-committed conversation
            // and too low for one this process has received past its commit. Recorded even when
            // the range is empty, so a lower `gapsFrom` cannot win in step 4.
            // Not while the store is frozen: then the SDK moves nothing by itself (§5.8).
            // 已知会话一律自算起点 baseline+1；空区间也记下，免得服务端更低的 gapsFrom 顶上来。
            repairs[conversationId] = _cursors.baselineOf(conversationId) + 1;
          }
        }

        // Adoption is a commit, and **its write is not debounced**. If an adoption write is lost,
        // the next cold start sees no entry, adopts a *newer* maxSeq, and silently drops
        // everything in between — the original bug, re-created by the optimisation.
        if (adopted) await _cursors.flush();

        // Step 4: for the same conversation the self-computed range wins.
        for (final MapEntry<String, int> gap in result.gapsFrom.entries) {
          repairs.putIfAbsent(gap.key, () => gap.value);
        }

        for (final MapEntry<String, int> repair in repairs.entries) {
          final String conversationId = repair.key;
          final int fromSeq = repair.value;
          final int toSeq = maxSeqByConversation[conversationId] ?? 0;
          if (toSeq - fromSeq + 1 <= 0) continue; // step 4: nothing owed

          // Not settled unless the repair says so — a step that threw inside the lane counts as
          // failed.
          _RepairOutcome outcome = _RepairOutcome.retry;
          await _enqueue(conversationId, () async {
            outcome = await _repair(conversationId, fromSeq, toSeq);
          });
          if (outcome != _RepairOutcome.settled) everyRepairSettled = false;
        }

        if (!result.hasMore) {
          completed = true;
          break;
        }

        final String? next = result.nextCursor;
        if (next == null || next == cursor) {
          // hasMore with no usable cursor is a server fault. Stopping is right; pretending the run
          // finished is not, so conversationCursor stays where it was and the next run re-reads.
          _raise(const ImException(
            ImErrorCode.internalError,
            'conn.sync reported hasMore with no usable nextCursor; the resume run is incomplete',
            target: 'conn.sync',
          ));
          break;
        }

        cursor = next;

        if (++pages >= _maxResumePages) {
          _raise(const ImException(
            ImErrorCode.internalError,
            'conn.sync paged past the safety limit; the resume run is incomplete',
            target: 'conn.sync',
          ));
          break;
        }
      }
    } catch (error) {
      // An interrupted run — disconnect, error, cancellation — must leave conversationCursor
      // untouched. Anything already repaired and committed stays committed; that is safe, because
      // commits are per conversation and monotonic.
      _raise(_asImException(error, 'conn.sync'));
      return;
    }

    // A same-connection retry that later succeeds does not move it either: the run is over, and
    // the next one re-reads the same pages for free (K10).
    if (completed && everyRepairSettled && generation == _resumeGeneration) {
      await _cursors.setConversationCursor(maxUpdatedAt);
    }
  }

  void _handleMessage(ImFrame frame) {
    final Object? data = frame.body?.data;
    if (data is! Map<String, dynamic>) return;

    final ImMessage message = ImMessage.fromJson(data);

    // seq 0 means the message was never persisted (typing, presence, chat-room traffic). It
    // bypasses the cursor machinery *and* the ordering lane: it carries no position, so it cannot
    // be ordered against anything, and holding it behind a repair would only deliver it late.
    if (message.seq == 0) {
      _emit(message);
      return;
    }

    unawaited(_enqueue(message.conversationId, () => _processLive(message)));
  }

  /// The live path. Shares its repair with the resume path — see [_repairRange].
  Future<void> _processLive(ImMessage message) async {
    if (await _advanceTo(message.conversationId, message.seq)) _emit(message);
  }

  /// Our own send's acknowledgement moves `deliveredSeq`. It does **not** commit: only the
  /// application knows when it has stored it.
  ///
  /// Wired into `msg.send` itself ([ImMsgApi]'s `onSent`), so every way of sending — `im.msg.send`,
  /// [sendRequest], the deprecated `send` / `sendText` — records it exactly once. It is the only
  /// record this connection gets: `MessageSender` excludes the sending connection from the fan-out,
  /// so there is no echo to fall back on. Without it a send into a new conversation followed by a
  /// reconnect lists that conversation as first sight, adopts its `maxSeq`, and what others wrote
  /// in between is lost for good. `msg.forward` and `msg.streamComplete` need nothing here: the
  /// server sends those without an origin connection, so they arrive on this one as pushes.
  ///
  /// It goes through the conversation's lane and [_advanceTo], exactly like a pushed message
  /// (CONTRACT §5.5): an acknowledgement above `deliveredSeq + 1` means other people's messages
  /// landed below ours, and they are repaired and handed over **before** the cursor moves.
  /// Advancing first, as this did until 2026-12-20, made the next live message look contiguous and
  /// left the hole for a reconnect that might be hours away. First sight is adopted at `seq − 1`
  /// here too. The send does not wait for this: the server has accepted the message, and a commit
  /// of the sent seq that arrives first is held until the mark reaches it (§5.2(4)).
  ///
  /// 自己发送的回执跳号：先补下面的洞、再推进（走会话队列，send 不等）。
  void _rememberOwnSend(ImSendResult result) {
    final String conversationId = result.conversationId;
    final int seq = result.seq;
    if (seq <= 0 || conversationId.isEmpty) return;
    unawaited(_enqueue(conversationId, () async {
      await _advanceTo(conversationId, seq);
    }));
  }

  /// Brings a conversation up to a seq learned live — a pushed message, or the acknowledgement of
  /// this device's own send — and says whether that seq is new. One implementation for both, so
  /// the two cannot drift (CONTRACT §5.5, §5.7):
  ///
  /// - **First sight** (no snapshot entry, nothing received by this process): adopt at `seq − 1`
  ///   and flush that write **before** anything is handed over (rule B). Without the entry the next
  ///   cold start adopts a newer `maxSeq` and drops whatever landed while the process was away. Not
  ///   done while the store is unusable (§5.8) — then the seq simply starts the mark.
  /// - **Known, and above `deliveredSeq + 1`**: repair the hole first, hand it over, then advance.
  ///   "Known" is not "`deliveredSeq > 0`" — a conversation adopted at 0 whose first live seq is 3
  ///   owes 1 and 2.
  ///
  /// 实时首见：先按 seq−1 采纳并刷盘，再交出；已知会话跳号：先补下面的洞，再推进。
  Future<bool> _advanceTo(String conversationId, int seq) async {
    if (!_cursors.knows(conversationId) && !_cursors.loadFailed) {
      _cursors.adopt(conversationId, seq - 1);
      await _cursors.flush();
    }

    final int delivered = _cursors.deliveredOf(conversationId);

    // Already seen. Reconnect replay makes this routine and it must be silent.
    if (seq <= delivered) return false;

    if (_cursors.knows(conversationId) && seq > delivered + 1) {
      // Whatever the outcome, this message is handed over: a failed repair is retried on this
      // connection (§5.10) and the mark — not `deliveredSeq` — keeps the hole owed (§5.2(2)).
      await _repair(conversationId, delivered + 1, seq - 1);

      // The repair may have skipped past this message (an oversized gap moves the cursor to the
      // far end), in which case it is now a duplicate.
      if (seq <= _cursors.deliveredOf(conversationId)) return false;
    }

    _cursors.markDelivered(conversationId, seq);
    return true;
  }

  /// Backfills `[fromSeq, toSeq]`, paging `msg.sync` until it says it is done, and says what it
  /// came to ([_RepairOutcome]) rather than swallowing a failure: the resume run needs it to decide
  /// whether `conversationCursor` may move (§5.6 steps 8–9), and [_repair] to decide whether to
  /// retry on this connection (§5.10).
  ///
  /// Must be called from inside the conversation's lane. The live path, the own-send path, the
  /// resume path and the retry deliberately share this one implementation: a live gap and a resume
  /// gap are the same defect and must get the same treatment, including the oversized case.
  Future<_RepairOutcome> _repairRange(String conversationId, int fromSeq, int toSeq) async {
    final int span = toSeq - fromSeq + 1;
    if (span <= 0) return _RepairOutcome.settled;

    if (span > options.maxAutoRepairSeq) {
      _skipAndReload(conversationId, toSeq);
      return _RepairOutcome.settled;
    }

    int cursor = fromSeq;

    for (int iteration = 0; cursor <= toSeq; iteration++) {
      if (iteration >= _maxRepairIterations) {
        // A server that never says `hasMore: false` must not spin a client forever. Falling
        // through to the oversized behaviour keeps the cursor honest and tells the app to reload.
        _skipAndReload(conversationId, toSeq);
        return _RepairOutcome.settled;
      }

      // The server clamps to 500 whatever we ask, so asking for more is asking for silence.
      final int limit = min(toSeq - cursor + 1, _msgSyncPageLimit);
      final ImSyncMessagesResult page;
      try {
        page = await msg.sync(ImSyncMessagesRequest(
          conversationId: conversationId,
          fromSeq: cursor,
          toSeq: toSeq,
          limit: limit,
          ascending: true,
        ));
      } catch (error) {
        // Leave the gap rather than stalling the conversation — but say what kind of failure it
        // was. Pages already handed over stay handed over; the mark kept them contiguous or did
        // not move.
        return _classifyRepairFailure(conversationId, cursor, toSeq, error);
      }

      int highest = 0;
      for (final ImMessage repaired in page.messages) {
        if (repaired.seq > highest) highest = repaired.seq;
        // The duplicate test is the contiguous received mark, never `deliveredSeq`, for every
        // conversation — committed or not (CONTRACT §5.2(2), rule A). The live path can push
        // `deliveredSeq` past a hole whose own repair failed; judging this window against it would
        // drop the hole as "already seen", and the window mark below would then step over it for
        // good. Against the mark, everything above it is handed over — the hole once, the seqs
        // above the hole a second time (at-least-once). With no record at all, nothing returned
        // is a duplicate.
        // 判重一律按「连续已收到」（mark），而不是 deliveredSeq：后者可能已越过一个补洞失败的洞。
        final int? mark = _cursors.markOf(conversationId);
        if (mark == null || repaired.seq > mark) {
          _cursors.markDelivered(conversationId, repaired.seq);
          _emit(repaired);
        }
      }

      // `hasMore` is computed on the raw window before per-user hidden messages are filtered out,
      // so `messages` can be shorter than `limit` — even empty — while the range is not finished.
      // Loop on `hasMore`, never on `messages.length` (CONTRACT §5.9).
      if (!page.hasMore) {
        // The server answered the whole window: seqs in it that did not come back are hidden from
        // this user, not missing, so the contiguous received mark may step over them.
        _cursors.markRangeReceived(conversationId, cursor, toSeq);
        return _RepairOutcome.settled;
      }

      if (highest == 0) {
        // Every row of the page was hidden from this user, and there is more. The server sets
        // `hasMore` only when the raw window held `limit` rows, ascending from `cursor` with unique
        // seqs — so every seq in `[cursor, cursor + limit - 1]` that exists was in it and is hidden:
        // nothing there is owed, and the next page starts right after it (CONTRACT §5.9). Jumping
        // to `page.maxSeq + 1` instead ended the loop and skipped the rest of the range for good.
        // 整页隐藏且 hasMore：[cursor, cursor+limit−1] 里存在的都在原始窗口里、都被隐藏，从 cursor+limit 续翻。
        _cursors.markRangeReceived(conversationId, cursor, cursor + limit - 1);
        cursor += limit;
        continue;
      }

      if (highest < cursor) {
        // No forward progress: `hasMore` is true but the page told us nothing new. Same treatment
        // as the iteration cap.
        _skipAndReload(conversationId, toSeq);
        return _RepairOutcome.settled;
      }

      _cursors.markRangeReceived(conversationId, cursor, highest);
      cursor = highest + 1;
    }

    // `hasMore` on a page that already reached `toSeq`: the window has been read to its end.
    return _RepairOutcome.settled;
  }

  /// The three-way split of a failed `msg.sync` (CONTRACT §5.6 step 9, §5.10, §7.3–7.4).
  ///
  /// - [_repairHeldCodes] (`1100`–`1102`, `1201`, `2101`, `2102`) → held: not settled, not retried
  ///   here. Checked first: `1201`, `2101` and `2102` are terminal for a business call, but the
  ///   application comes back and the messages are still on the server.
  /// - `isRetryable`, or no error code at all (a transport failure) → retry.
  /// - anything else is terminal → exactly the oversized treatment: both cursors and the mark to
  ///   `toSeq`, commit, `conversationNeedsReload` → settled. Otherwise one conversation the user
  ///   was removed from would hold `conversationCursor` back for ever.
  ///
  /// held 码（1100–1102、1201、2101、2102）：不 settle、不在本连接重试；可重试或无错误码（传输失败）：重试；其余终局码：按超限处理并 settle。
  _RepairOutcome _classifyRepairFailure(
    String conversationId,
    int fromSeq,
    int toSeq,
    Object error,
  ) {
    final int? code = error is ImException ? error.code : null;
    final String range = '$conversationId [$fromSeq, $toSeq]';

    _lastRepairError[conversationId] = error;

    if (code != null && _repairHeldCodes.contains(code)) {
      log.warn('repair $range refused with $code; left for the next conn.sync run');
      return _RepairOutcome.held;
    }

    if (code == null || ImErrorCode.isRetryable(code)) {
      log.warn('repair $range failed${code == null ? '' : ' with $code'}; retrying on this '
          'connection');
      return _RepairOutcome.retry;
    }

    log.warn('repair $range refused with terminal $code; skipped as oversized');
    _skipAndReload(conversationId, toSeq);
    return _RepairOutcome.settled;
  }

  /// [_repairRange], plus the same-connection retry when it failed retryably (CONTRACT §5.10).
  /// Every repair goes through here — live gap, own-send acknowledgement, resume run — so the
  /// three cannot differ in what happens after a failure. Called from inside the conversation's
  /// lane.
  Future<_RepairOutcome> _repair(String conversationId, int fromSeq, int toSeq) async {
    final int epoch = _connectionEpoch;
    final _RepairOutcome outcome = await _repairRange(conversationId, fromSeq, toSeq);
    if (outcome == _RepairOutcome.retry) _scheduleRepairRetry(conversationId, toSeq, epoch);
    return outcome;
  }

  /// Arms (or widens) the conversation's retry. One entry per conversation: a second failure while
  /// one is pending only raises its `toSeq`, so two failed repairs cost one retry request, and the
  /// schedule is not pushed back by the second failure.
  void _scheduleRepairRetry(String conversationId, int toSeq, int epoch) {
    // A repair that failed because its socket went away belongs to that socket. The next run takes
    // over; a retry armed now would fire on a connection that never saw the failure.
    if (epoch != _connectionEpoch || _connection.state != ImConnectionState.open) return;

    final _RepairRetry? existing = _repairRetries[conversationId];
    if (existing != null && existing.epoch == epoch) {
      if (toSeq > existing.toSeq) existing.toSeq = toSeq;
      return;
    }
    existing?.timer?.cancel();

    final _RepairRetry entry = _RepairRetry(
      toSeq: toSeq,
      epoch: epoch,
      lastError: _lastRepairError[conversationId],
    );
    _repairRetries[conversationId] = entry;
    _armRepairRetry(conversationId, entry);
  }

  void _armRepairRetry(String conversationId, _RepairRetry entry) {
    // No cap on attempts (§5.10): the retry ends when it settles or the socket goes. But once the
    // backoff reaches its 30 s ceiling the integrator hears about it — once per entry, not every
    // 30 s — because "this conversation cannot be repaired" is otherwise invisible to it.
    // 不设次数上限；退避到达 30 秒上限时经 errors 报一次（每条重试一次）。
    if (!entry.reportedCeiling && repairRetryBase(entry.attempt) >= repairRetryCeiling) {
      entry.reportedCeiling = true;
      final Object? cause = entry.lastError;
      final int code = cause is ImException ? cause.code : ImErrorCode.internalError;
      final String detail = cause is ImException ? cause.message : '$cause';
      _raise(ImException(
        code,
        'gap repair of $conversationId up to seq ${entry.toSeq} still failing after '
        '${entry.attempt} attempts ($detail); retrying every '
        '${repairRetryCeiling.inSeconds} s on this connection',
        target: 'msg.sync',
      ));
    }

    entry.timer = Timer(repairRetryDelay(entry.attempt, _random.nextDouble), () {
      entry.timer = null;
      unawaited(_enqueue(conversationId, () => _runRepairRetry(conversationId, entry)));
    });
  }

  /// The retry itself, on the conversation's lane (so never concurrently with another repair of
  /// it). The range is taken **now**: `[mark + 1, max(deliveredSeq, toSeq)]` — a live message that
  /// moved `deliveredSeq` meanwhile widens it, and the `toSeq` term reaches a hole a resume run
  /// failed on, which lies entirely above the just-reset `deliveredSeq`. Calls [_repairRange]
  /// directly, not [_repair], so a failure is not registered twice.
  Future<void> _runRepairRetry(String conversationId, _RepairRetry entry) async {
    if (!_isLiveRetry(conversationId, entry)) return;

    final int? mark = _cursors.markOf(conversationId);
    if (mark == null) {
      _repairRetries.remove(conversationId);
      return;
    }

    final int fromSeq = mark + 1;
    final int delivered = _cursors.deliveredOf(conversationId);
    final int toSeq = delivered > entry.toSeq ? delivered : entry.toSeq;
    // Empty: something else (a live repair, a wider window, a skip) closed the hole meanwhile.
    final _RepairOutcome outcome = toSeq < fromSeq
        ? _RepairOutcome.settled
        : await _repairRange(conversationId, fromSeq, toSeq);

    // Dropped while the request was out (socket closed, logout): the next run owns it now.
    if (!_isLiveRetry(conversationId, entry)) return;

    if (outcome == _RepairOutcome.retry && _connection.state == ImConnectionState.open) {
      entry.lastError = _lastRepairError[conversationId];
      entry.attempt++;
      _armRepairRetry(conversationId, entry);
      return;
    }

    // Settled, or held for re-authentication / re-enabling: either way not retried on this socket.
    _repairRetries.remove(conversationId);
    _lastRepairError.remove(conversationId);
  }

  bool _isLiveRetry(String conversationId, _RepairRetry entry) =>
      identical(_repairRetries[conversationId], entry) &&
      entry.epoch == _connectionEpoch &&
      _connection.state == ImConnectionState.open;

  /// Cancels every pending retry and its timer. On leaving `open`, on [disconnect], [logout] and
  /// [dispose].
  void _dropRepairRetries() {
    for (final _RepairRetry entry in _repairRetries.values) {
      entry.timer?.cancel();
      entry.timer = null;
    }
    _repairRetries.clear();
    _lastRepairError.clear();
  }

  /// Too far behind to backfill, or refused for good. **Both halves of this are mandatory.**
  ///
  /// Advancing and committing the cursor stops every later message looking like a gap and
  /// re-requesting a range we have already declined; raising the event is the only way the
  /// application ever learns there is a hole to refill.
  void _skipAndReload(String conversationId, int toSeq) {
    unawaited(_cursors.skipTo(conversationId, toSeq));
    if (!_reloads.isClosed) _reloads.add(conversationId);
  }

  /// Serialises work per conversation.
  ///
  /// Different conversations run in parallel; the same one never does. That is what keeps seq
  /// order true across a repair and stops two repairs for one conversation racing each other. A
  /// step that throws is surfaced and does not poison the lane for every later message.
  Future<void> _enqueue(String conversationId, Future<void> Function() work) {
    final Future<void> previous = _lanes[conversationId] ?? Future<void>.value();

    final Future<void> next = previous.then((_) => work()).catchError((Object error) {
      _raise(_asImException(error, null));
    });

    _lanes[conversationId] = next;
    unawaited(next.whenComplete(() {
      if (identical(_lanes[conversationId], next)) _lanes.remove(conversationId);
    }));

    return next;
  }

  void _emit(ImMessage message) {
    if (!_messages.isClosed) _messages.add(message);
  }

  void _raise(ImException error) {
    if (_errors.isClosed) return;
    if (_errors.hasListener) {
      _errors.add(error);
      return;
    }

    // An error nobody is listening for still has to be visible; the alternative is the silence
    // this whole section exists to remove.
    options.logger('$error');
  }

  static ImException _asImException(Object error, String? target) {
    if (error is ImException) return error;
    return ImException(ImErrorCode.internalError, '$error', target: target);
  }
}

/// Refusals that neither settle a repair nor are retried on the same connection (CONTRACT §7.3,
/// "held for the SDK's own repair"): `1100`–`1102` (a fresh token cures them), `1201` AppDisabled,
/// `2101` AppSuspended and `2102` AppDeleted (an operator, a payment or a restore within the
/// protection period brings the application back, and its messages are still on the server).
/// Settling on any of them would step the cursors over those messages for good. `2101` / `2102`
/// are literals on purpose: no client SDK's error table names them yet, and the parity guard
/// requires a code two SDKs name to be named by all five.
///
/// 补洞的 held 码（契约 §7.3 一处定义）：1100–1102、1201、2101、2102——既不 settle、也不在本连接重试。
const Set<int> _repairHeldCodes = <int>{
  ImErrorCode.unauthorized,
  ImErrorCode.tokenExpired,
  ImErrorCode.tokenInvalid,
  ImErrorCode.appDisabled,
  2101, // AppSuspended
  2102, // AppDeleted
};

/// A server that never says `hasMore: false` gets this many `msg.sync` pages per repair, then the
/// oversized treatment.
const int _maxRepairIterations = 64;

/// What a repair came to — three outcomes, not two (CONTRACT §5.6 step 9, §5.10):
///
/// - [settled] — the server answered the window in full, the range was declined as oversized, or
///   the server refused it with a terminal code (handled exactly as oversized). Nothing is owed.
/// - [retry] — a retryable code (`1000`/`1003`/`1004`/`1005`) or a transport failure. Not settled;
///   retried on this connection with backoff.
/// - [held] — a code in [_repairHeldCodes]. Not settled and **not** retried on this connection:
///   the next `conn.sync` run takes it over.
///
/// 补洞三种结果：settled（答完整 / 超限放弃 / 终局错误码按超限处理）、retry（可重试或传输失败，同连接退避重试）、held（交给下一轮）。
enum _RepairOutcome { settled, retry, held }

/// One conversation's pending same-connection retry (CONTRACT §5.10).
class _RepairRetry {
  _RepairRetry({required this.toSeq, required this.epoch, this.lastError});

  /// 1-based number of the retry this entry will run next.
  int attempt = 1;

  /// Highest `toSeq` of the failed repairs folded into this entry.
  int toSeq;

  /// The connection it belongs to; a retry never outlives its socket.
  final int epoch;

  /// Pending timer, or null while the retry waits in (or runs on) the conversation's lane.
  Timer? timer;

  /// The most recent failure, for the one report at the backoff ceiling.
  Object? lastError;

  /// Whether this entry has reported reaching the 30 s ceiling — once per entry, not every 30 s.
  bool reportedCeiling = false;
}
