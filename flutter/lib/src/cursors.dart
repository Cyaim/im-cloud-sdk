import 'dart:async';

import 'cursor_store.dart';
import 'logging.dart';

/// The two cursors, per conversation, and the rules that keep them honest.
///
/// This is the whole of `sdk/CONTRACT.md` §5 that is not I/O, kept in one object so the resume
/// path and the live path cannot drift into two different interpretations of it — five
/// interpretations is how the data-loss bug this replaces came to exist.
///
/// - **`deliveredSeq`** — highest seq handed to the application *in this process*. In memory only.
///   Drives gap detection and duplicate suppression.
/// - **`committedSeq`** — highest seq the application has said it durably stored, or the SDK's own
///   adoption value, and never above the mark. Written through to the [ImCursorStore], and the only
///   value ever reported in `convSeqs`.
/// - **the mark** (contiguous received mark) — highest seq this process received *contiguously*.
///   In memory only, never reported, never reset on reconnect.
///
/// Invariants, enforced here rather than at each call site:
///
/// 1. `committedSeq <= deliveredSeq`, always.
/// 2. Before every `conn.sync`, [resetDeliveredToBaseline] runs: `deliveredSeq := max(committedSeq,
///    mark)` for every conversation (CONTRACT §5.2(2), rule A).
/// 3. [convSeqs] is built from `committedSeq`, never from `deliveredSeq`.
/// 4. `committedSeq <= mark`: a commit above the mark is held and lands, whole, when the mark
///    reaches it (§5.2(4), rule E).
///
/// Delivery is therefore **at-least-once**, and the application must be idempotent on `messageId`.
///
/// 两个游标：deliveredSeq 只在内存里，committedSeq 由应用确认落库后写入存储、且不越过 mark；
/// 上报给 conn.sync 的永远是后者。因此投递是至少一次，应用需按 messageId 幂等。
class ImCursors {
  ImCursors(
    this.store, {
    required this.scope,
    Duration debounce = const Duration(milliseconds: 1000),
    void Function(String message)? onWarning,
  })  : _debounce = debounce,
        _warn = onWarning ?? defaultImLogger;

  /// After a failed write the retry starts here when the debounce is off (CONTRACT §5.5).
  static const Duration _writeRetryFloor = Duration(seconds: 1);

  /// …and doubles per consecutive failure up to this.
  static const Duration _writeRetryCeiling = Duration(seconds: 30);

  final ImCursorStore store;

  /// Who this session is. Stamped onto every snapshot written, checked against every one read.
  final ImCursorScope scope;

  final void Function(String message) _warn;

  /// Where a failed [ImCursorStore.save] goes. A write that fails silently is the same defect as
  /// a write that never happened, and nothing is awaiting the debounced ones. Assigned by
  /// [ImClient] after construction, because a closure over the client cannot be built before the
  /// client exists.
  void Function(Object error)? onSaveError;

  /// How long ordinary commits may be coalesced before they must reach the store.
  ///
  /// The asymmetry with adoption is deliberate and worth stating where it is implemented: **a lost
  /// debounced commit costs one duplicate delivery; a lost adoption costs silent permanent data
  /// loss.** That is the entire reason one is allowed to be lossy and the other is not.
  /// 丢一次去抖后的 commit = 一条重复投递；丢一次 adopt = 永久静默丢消息。
  final Duration _debounce;

  // All maps are only ever touched synchronously from this isolate's event loop — no method here
  // awaits between reading one and writing another — so they share the one guard Dart has: a reset
  // and the read of the mark cannot interleave with a delivery.
  final Map<String, int> _delivered = <String, int>{};
  final Map<String, int> _committed = <String, int>{};

  /// What this process has received, per conversation, as a **contiguous** high-water mark. Memory
  /// only: never written to the store, never reported in [convSeqs], and — unlike `_delivered` —
  /// never cleared by [resetDeliveredToBaseline] (CONTRACT §5.2(2)).
  ///
  /// 本进程已收到的连续高水位（mark）：只在内存、不写存储、不进 convSeqs，也不被重连的重置清掉。
  final Map<String, int> _received = <String, int>{};

  /// Commits the application asked for above the mark, waiting for it (CONTRACT §5.2(4)).
  final Map<String, int> _pendingCommits = <String, int>{};

  int _conversationCursor = 0;
  bool _loaded = false;

  /// True once [load] has *finished* — read, rejected as foreign, or failed. Distinct from
  /// [_loaded], which is set as load begins. Nothing is written before this: a commit made before
  /// the first connect would otherwise write a snapshot holding only that one entry over every other
  /// conversation's stored position (CONTRACT §5.2(4)).
  /// 加载结束之前不写存储：否则连接前的一次 commit 会用只含它一条的快照盖掉存储里其它会话的位置。
  bool _loadSettled = false;

  /// Set by [dispose]: a failed write is no longer retried on a timer. An instance that has been
  /// disconnected or logged out must not keep writing its old snapshot over what a newer instance on
  /// the same store wrote since (CONTRACT §5.5). Cleared by [resumeWriteRetries] on the next connect.
  /// 实例断开 / 登出 / 释放之后，写失败不再自己重试——旧实例的迟到重试会把旧快照盖到新实例写的内容上。
  bool _writeRetriesStopped = false;
  bool _loadFailed = false;
  bool _foreignScopeRejected = false;
  bool _dirty = false;
  int _failedWrites = 0;

  /// The debounce timer, and after a failed write the retry timer — one at a time.
  Timer? _debounceTimer;
  Future<void> _writing = Future<void>.value();

  /// True when the last [load] threw, until a later one succeeds.
  ///
  /// The SDK then refuses to move a cursor **by itself**: [adopt] and [setConversationCursor]
  /// become no-ops. §5.8 — a failed load and a fresh install are indistinguishable to the adoption
  /// branch, and adopting on a failed load discards history that is sitting intact in the
  /// application's own database.
  ///
  /// **Nothing is written to the store** either ([flush] and the write retry both stop here), as
  /// in TypeScript. The store is read and written whole, and memory holds only what this session
  /// touched: a write now would replace every other conversation's stored position, and the next
  /// cold start would adopt those conversations at a newer `maxSeq` and lose what lies between —
  /// the very thing §5.2(4) "nothing is written before the snapshot has been read" forbids.
  ///
  /// [commit] and [skipTo] keep working **in memory**: re-deriving cursors from the application's
  /// own store is the sanctioned recovery, and this session's repairs follow it. A later [load]
  /// that succeeds merges them with the snapshot (`max`) and writes the result at once.
  ///
  /// 加载失败：SDK 不自行推进游标，也不写存储（整份写会抹掉存储里其它会话的位置）；commit / skipTo 只改内存，
  /// 之后某次 load 成功时与快照取 max 合并并立即落盘。
  bool get loadFailed => _loadFailed;

  /// True once [load] has completed, successfully or not.
  bool get isLoaded => _loaded;

  /// True when the store held cursors belonging to a different `(host, appId, userId)` and they
  /// were discarded rather than replayed into this account (§5.3).
  ///
  /// Distinct from both "fresh install" and "the store is broken": it means the store is shared
  /// across logins when it should be keyed per account, and that this account will re-download.
  bool get foreignScopeRejected => _foreignScopeRejected;

  /// `committedSeq` per conversation — what `conn.sync` reports, and nothing else.
  Map<String, int> get convSeqs => Map<String, int>.unmodifiable(_committed);

  /// The current in-memory view, for an application that wants to inspect or export it.
  ImCursorSnapshot get snapshot => ImCursorSnapshot(
        convSeqs: Map<String, int>.of(_committed),
        conversationCursor: _conversationCursor,
        scope: scope.key,
      );

  int get conversationCursor => _conversationCursor;

  int deliveredOf(String conversationId) => _delivered[conversationId] ?? 0;

  int committedOf(String conversationId) => _committed[conversationId] ?? 0;

  /// Highest seq this process has received **without a hole below it** (since the first one it
  /// received, or since the committed / adopted / declined position). Memory only. Not reset on
  /// reconnect. Zero when this process has received nothing contiguous for the conversation.
  int receivedOf(String conversationId) => _received[conversationId] ?? 0;

  /// Where the mark stands, or `null` when there is no record at all.
  ///
  /// Its own value, else the committed position (an entry of zero included — an adoption at zero
  /// means "everything from 1 is owed"), else nothing. "No record" and "a record of 0" are different
  /// answers and must not collapse into one default of 0 (CONTRACT §5.2(2)): with no record the
  /// first seq received starts the mark, with a record of 0 only seq 1 can move it.
  int? markOf(String conversationId) => _received[conversationId] ?? _committed[conversationId];

  /// A commit the application asked for that is still waiting for the mark (§5.2(4)); 0 if none.
  int pendingCommitOf(String conversationId) => _pendingCommits[conversationId] ?? 0;

  /// The position a reconnect resumes this conversation from, for **every** conversation:
  /// `max(committedSeq, mark)` (CONTRACT §5.2(2), rule A). Within one process, what was handed over
  /// is not handed over again merely because the socket reconnected; a cold start has no mark
  /// beyond the snapshot entry, so there it is `committedSeq` and everything uncommitted is
  /// replayed.
  ///
  /// 所有会话的重连基线都是 max(committedSeq, mark)：同一进程内交给过应用的不因重连再交一次；
  /// 冷启动没有 mark，基线就是 committedSeq。
  int baselineOf(String conversationId) {
    final int committed = committedOf(conversationId);
    final int mark = markOf(conversationId) ?? 0;
    return committed > mark ? committed : mark;
  }

  /// Whether this conversation is *not* first sight — the exact question the adoption branch asks
  /// (§5.5): the loaded snapshot, or this session, has an entry for it, **or** this process has
  /// received something in it.
  ///
  /// The second half is what keeps a conversation the application has been shown but has never
  /// committed from being adopted on reconnect. Adopting it there takes the server's newest
  /// `maxSeq` and silently drops everything that landed while the socket was down — measured on a
  /// rolling gateway restart as 151 sent / 150 received, seq 76 missing for good.
  ///
  /// A known conversation's repair range is computed by the resume run itself, from [baselineOf]
  /// — `ConnController.Sync` diffs against `committedSeq`, and only for a position above zero, so
  /// its `gapsFrom` is either absent or too low.
  ///
  /// False is what triggers adoption, so it must never be true for a conversation the store failed
  /// to tell us about — which is why [loadFailed] blocks adoption outright instead of relying on
  /// this.
  bool knows(String conversationId) =>
      _committed.containsKey(conversationId) || _received.containsKey(conversationId);

  /// Reads the store — once, or again after a load that failed. Rethrows whatever the store
  /// threw, after marking the cursors frozen ([loadFailed]), so the caller can surface it to the
  /// application. The caller does not run two at once.
  Future<void> load() async {
    if (_loaded && !_loadFailed) return;
    _loaded = true;

    if (store is ImInMemoryCursorStore) {
      _warn(
        'ImCursorStore.inMemory(): cursors are NOT persisted. On the next cold start this client '
        "will adopt the server's newest seq for every conversation and every message that arrived "
        'while the app was closed will be skipped, silently. See sdk/CONTRACT.md §5.3.',
      );
    }

    try {
      final ImCursorSnapshot loaded = await store.load();

      // The account-switch guarantee, §5.3. The snapshot carries the identity the SDK stamped on
      // it, so a store that does nothing to keep two accounts apart still cannot hand one user the
      // other's position. The worst a shared store can do is cost the earlier account a
      // re-download — loud, in the log, and recoverable; inherited cursors are silent, permanent
      // and look exactly like a working client.
      // 快照自带身份：即使存储没有按账号隔离，也不会把上一个账号的游标交给下一个账号。
      final String? stamped = loaded.scope;
      if (stamped != null && stamped != scope.key) {
        _foreignScopeRejected = true;
        _loadFailed = false;
        _warn(
          'the cursor store holds cursors for "$stamped" but this session is "${scope.key}"; '
          "starting clean rather than replaying another account's position. Key the store per "
          'account with ImCursorScope.storageKey. See sdk/CONTRACT.md §5.3.',
        );
        _settleLoad();
        return;
      }

      // `max`, not overwrite: a commit made before the first connect (an app re-deriving its
      // cursors from its own database) is the newer fact, and commits are monotonic (§5.2(4)).
      // 取 max 而不是覆盖：连接之前的 commit 是更新的事实，不被快照压低。
      for (final MapEntry<String, int> entry in loaded.convSeqs.entries) {
        final int seq = entry.value;
        final int committed = _committed[entry.key] ?? seq;
        final int delivered = _delivered[entry.key] ?? seq;
        _committed[entry.key] = committed > seq ? committed : seq;
        _delivered[entry.key] = delivered > seq ? delivered : seq;
      }
      if (loaded.conversationCursor > _conversationCursor) {
        _conversationCursor = loaded.conversationCursor;
      }
      // After a failed load: the snapshot has now been read, so what this session committed in
      // memory meanwhile is merged and may be written.
      _loadFailed = false;
      _settleLoad();
    } catch (_) {
      _loadFailed = true;
      _settleLoad();
      rethrow;
    }
  }

  /// Load is over: whatever changed before it (a commit before the first connect, or while an
  /// earlier load had failed) is now merged with the snapshot, and is written at once. After a
  /// failed load [flush] writes nothing.
  void _settleLoad() {
    _loadSettled = true;
    if (_dirty) unawaited(flush());
  }

  /// `deliveredSeq := max(committedSeq, mark)`, for **every** conversation (CONTRACT §5.2(2), rule
  /// A). Runs before every `conn.sync`, including the first.
  ///
  /// Without it the repaired messages are dropped as duplicates by the very cursor that was too far
  /// ahead: the live path can carry `deliveredSeq` past a hole whose repair failed, and the repair
  /// of that hole after the reconnect would be thrown away as "already seen".
  ///
  /// The baseline is the mark and not `committedSeq` for a committed conversation too: going back
  /// to the commit would hand over again, on every reconnect, everything shown but not yet
  /// committed. Going back to the mark (never past a hole) costs nothing in safety: what lies below
  /// it was handed over, and only `commit` decides what a cold start replays.
  ///
  /// 重连前把 deliveredSeq 重置到 max(committedSeq, mark)，对所有会话都一样。
  void resetDeliveredToBaseline() {
    final Set<String> known = <String>{..._committed.keys, ..._received.keys};
    _delivered.clear();
    for (final String conversationId in known) {
      _delivered[conversationId] = baselineOf(conversationId);
    }
  }

  /// Records that [seq] reached the application. Never written to the store.
  void markDelivered(String conversationId, int seq) {
    if (seq <= 0) return;
    if (seq > (_delivered[conversationId] ?? 0)) _delivered[conversationId] = seq;
    _noteReceived(conversationId, seq);
  }

  /// A `msg.sync` answer covered `[fromSeq, throughSeq]` completely. Seqs inside it that did not
  /// come back (hidden from this user, deleted) are not holes, so the contiguous mark may step over
  /// them — but only if the range starts at or below the mark's next seq; a range above a real hole
  /// leaves the mark where it is.
  void markRangeReceived(String conversationId, int fromSeq, int throughSeq) {
    if (throughSeq <= 0 || throughSeq < fromSeq) return;
    final int? base = markOf(conversationId);
    if (base == null) return;
    if (fromSeq <= base + 1 && throughSeq > base) {
      _received[conversationId] = throughSeq;
      // Everything up to the new mark was handed over or is hidden from this user, so the delivered
      // position is at least there — keeps `mark <= deliveredSeq`, and with it the commit the mark
      // now allows within `committedSeq <= deliveredSeq` (invariants 1 and 4).
      if (throughSeq > deliveredOf(conversationId)) _delivered[conversationId] = throughSeq;
      _applyPendingCommit(conversationId);
    }
  }

  /// Forgets the received marks — and only them. For a session that is ending (logout): the marks
  /// describe what *this* signed-in user was shown in this process, and must not make a
  /// conversation look known to whoever connects next.
  void forgetReceived() => _received.clear();

  void _noteReceived(String conversationId, int seq) {
    final int? base = markOf(conversationId);
    if (base == null) {
      // First seq this process has for a conversation it holds no position in (only reachable when
      // the store is unusable, so there was no live first-sight adoption): that is where the mark
      // starts. Whatever came before it was never shown here, exactly as with an adoption.
      _received[conversationId] = seq;
      _applyPendingCommit(conversationId);
      return;
    }
    // Contiguous only. A seq past a hole does not move the mark — taking the maximum would step
    // over the hole, and the next reconnect would resume from beyond a message nobody received.
    if (seq == base + 1) {
      _received[conversationId] = seq;
      _applyPendingCommit(conversationId);
    }
  }

  /// `received := max(received, seq)` — for a position the SDK itself declared the conversation
  /// to be at (adoption, a declined repair), which is the contiguous base from there on.
  void _liftReceived(String conversationId, int seq) {
    final int current = receivedOf(conversationId);
    _received[conversationId] = seq > current ? seq : current;
  }

  /// The application has durably stored everything up to [seq]. Monotonic: a lower seq is ignored
  /// rather than an error, so an app re-deriving cursors from its own database can call this in
  /// any order.
  ///
  /// **Never past the mark** (CONTRACT §5.2(4), rule E). A commit above it is remembered and lands,
  /// whole, when the mark reaches it; until then the stored and reported value does not move at
  /// all — not even partway up to the mark. Without this: a repair fails, the messages above the
  /// hole are handed over and committed, the process dies before the hole is repaired, and the
  /// next cold start reports a position above the hole. Nothing can ask for it again.
  ///
  /// A commit for a conversation with **no record at all** (no snapshot entry, nothing received —
  /// say, before the first `connect()`) establishes the position, the way an adoption does.
  ///
  /// The SDK never calls this on its own from the fact that a listener returned. A callback
  /// returning means the message reached the app's *memory*, which is precisely the state a crash
  /// loses; inferring durability from it is how you get a cursor that is confidently wrong.
  ///
  /// 提交不越过洞：高于 mark 的提交先记下，mark 追上之后整笔落下；没有任何记录的会话直接确立位置。
  Future<void> commit(String conversationId, int seq) {
    if (seq <= 0) return Future<void>.value();
    if (seq <= committedOf(conversationId)) return Future<void>.value();

    final int? mark = markOf(conversationId);
    if (mark == null) {
      // No record at all — no snapshot entry, nothing received by this process. There is no mark
      // for the commit to be above and no hole the SDK knows of, so it establishes the position the
      // way an adoption does (§5.2(4)). Holding it instead lets the resume run treat the
      // conversation as first sight, adopt the server's `maxSeq` and drop everything between.
      // 没有任何记录的会话：commit 直接确立位置（像一次采纳），不挂起。
      _committed[conversationId] = seq;
      if (seq > deliveredOf(conversationId)) _delivered[conversationId] = seq;
      _pendingCommits.remove(conversationId);
      return _scheduleSave();
    }

    if (seq > mark) {
      if (seq > pendingCommitOf(conversationId)) _pendingCommits[conversationId] = seq;
      return Future<void>.value();
    }

    _committed[conversationId] = seq;
    if (seq >= pendingCommitOf(conversationId)) _pendingCommits.remove(conversationId);
    return _scheduleSave();
  }

  /// The mark moved: a held commit it now covers lands, whole (§5.2(4)).
  void _applyPendingCommit(String conversationId) {
    final int? pending = _pendingCommits[conversationId];
    if (pending == null) return;
    final int? mark = markOf(conversationId);
    if (mark == null || pending > mark) return;

    _pendingCommits.remove(conversationId);
    if (pending <= committedOf(conversationId)) return;
    _committed[conversationId] = pending;
    unawaited(_scheduleSave());
  }

  /// A gap too wide to backfill, or a repair the server refused for good (§5.6 steps 5 and 9):
  /// both cursors and the mark to [seq]. The range is handed to the application as "reload", not
  /// as a hole to resume from.
  Future<void> skipTo(String conversationId, int seq) {
    if (seq <= 0) return Future<void>.value();

    if (seq > deliveredOf(conversationId)) _delivered[conversationId] = seq;
    _liftReceived(conversationId, seq);
    Future<void> saved = Future<void>.value();
    if (seq > committedOf(conversationId)) {
      _committed[conversationId] = seq;
      saved = _scheduleSave();
    }
    _applyPendingCommit(conversationId);
    return saved;
  }

  /// First sight of a conversation: take [seq] as both cursors rather than replaying a whole
  /// history into a UI that has never shown it — the server's `maxSeq` on the resume path, `seq − 1`
  /// on the live path (§5.5).
  ///
  /// Adoption is a commit the SDK makes on the application's behalf, and **its write must not be
  /// debounced** — the caller flushes before requesting the next `conn.sync` page, or before the
  /// live message is handed over. A lost adoption write means the next cold start sees no entry,
  /// adopts a *newer* `maxSeq`, and silently drops everything in between: the original bug,
  /// re-created by the optimisation.
  void adopt(String conversationId, int seq) {
    if (_loadFailed) return;

    final int position = seq < 0 ? 0 : seq;
    _committed[conversationId] = position;
    _delivered[conversationId] = position;
    // Everything up to the adopted position counts as received: it is the contiguous base from
    // here. An adoption at zero leaves a mark of 0, so seq 1 is still owed.
    _liftReceived(conversationId, position);
    _applyPendingCommit(conversationId);
    _dirty = true;
  }

  /// §5.6 step 8. Only ever called after a `conn.sync` run reached `hasMore == false` with every
  /// repair it started settled.
  ///
  /// Monotonic for the same reason [commit] is: an interrupted run must leave this untouched, and
  /// "untouched" has to survive a later run that saw fewer conversations.
  Future<void> setConversationCursor(int updatedAt) {
    // SDK-driven, so it stops with everything else the SDK drives when the store would not load.
    if (_loadFailed) return Future<void>.value();
    if (updatedAt <= _conversationCursor) return Future<void>.value();

    _conversationCursor = updatedAt;
    return _scheduleSave();
  }

  /// Writes any pending change through now and waits for it.
  ///
  /// Called before every `conn.sync`, after every adoption, and on the host app's
  /// background/suspend signal — see [ImClient.flushCursors].
  Future<void> flush() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    // Before the store has been read — or after a read that failed — memory holds only what changed
    // in this session; writing that would erase every other stored entry. It stays dirty and a
    // [load] that succeeds writes it once merged (CONTRACT §5.2(4); TypeScript's `failed`).
    if (!_dirty || !_loadSettled || _loadFailed) return _writing;

    _dirty = false;
    final ImCursorSnapshot pending = snapshot;
    _writing = _writing.then((_) => store.save(pending)).then(
          (_) => _failedWrites = 0,
          onError: _onWriteFailed,
        );
    return _writing;
  }

  /// Drops every cursor. Used by a logout that also clears the application's messages — the two
  /// stores have one lifetime, and this half goes first.
  Future<void> clear() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _delivered.clear();
    _committed.clear();
    _received.clear();
    _pendingCommits.clear();
    _conversationCursor = 0;
    _dirty = false;

    _writing =
        // Stamped, like every other write: a cleared store still belongs to this account, and an
        // unstamped empty snapshot would be adopted by the next account to sign in on this device.
        _writing.then((_) => store.save(ImCursorSnapshot(scope: scope.key))).then(
              (_) => _failedWrites = 0,
              onError: _onWriteFailed,
            );
    return _writing;
  }

  /// Stops the debounce / write-retry timer, and stops a failed write from being retried on a
  /// timer until [resumeWriteRetries]. Does not write — [flush] first if the state matters; that
  /// flush is still attempted, and still reported if it fails. A pending change stays dirty, so the
  /// next flush (before the next `conn.sync`) still writes it.
  void dispose() {
    _writeRetriesStopped = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }

  /// The client is connecting again after [dispose]: a failed write is retried on a timer again.
  void resumeWriteRetries() => _writeRetriesStopped = false;

  /// A failed write: leave it pending, retry on a timer of its own, and say so (CONTRACT §5.5).
  ///
  /// A store that silently stopped saving looks exactly like one that is working until the next
  /// cold start. "The next flush retries" is not enough: a live first-sight adoption may be the only
  /// write for a long time, and a process killed before any other write cold-starts with no entry,
  /// adopts a newer `maxSeq`, and loses what landed in between. It must not become an unhandled
  /// async error either — nothing is awaiting a debounced write.
  ///
  /// 写失败：保持待写、自己安排重试（不等下一次无关的写），并照样报出。
  void _onWriteFailed(Object error) {
    _dirty = true;
    _failedWrites++;
    _scheduleWriteRetry();
    onSaveError?.call(error);
  }

  /// After [_failedWrites] consecutive failures: the debounce interval (1 s when it is off),
  /// doubling per failure, capped at 30 s. Shares the debounce timer — a pending one already
  /// covers it.
  void _scheduleWriteRetry() {
    if (_loadFailed || _writeRetriesStopped || _debounceTimer != null) return;
    final Duration base = _debounce > Duration.zero ? _debounce : _writeRetryFloor;
    final int doublings = _failedWrites - 1 > 16 ? 16 : _failedWrites - 1;
    final int micros = base.inMicroseconds * (1 << doublings);
    final Duration delay = micros >= _writeRetryCeiling.inMicroseconds
        ? _writeRetryCeiling
        : Duration(microseconds: micros);
    _debounceTimer = Timer(delay, () {
      _debounceTimer = null;
      unawaited(flush());
    });
  }

  Future<void> _scheduleSave() {
    _dirty = true;
    // Kept in memory, written by the load that succeeds (see [loadFailed]); no timer to arm.
    if (_loadFailed) return Future<void>.value();

    // A floor of zero is legal and means "write through": Timer(Duration.zero) still defers to the
    // next event-loop turn, which is what coalesces a burst of commits from one delivered page.
    if (_debounce <= Duration.zero) return flush();

    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounce, flush);
    return Future<void>.value();
  }
}
