package com.cyaim.im.client

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.CoroutineContext
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/**
 * The two cursors, per conversation, and the invariants between them (CONTRACT.md §5.2).
 *
 * - **`delivered`** — the highest seq handed to the application *in this process*. Memory only.
 *   Gap detection and duplicate suppression both read it.
 * - **`committed`** — the highest seq the application has told us it has **durably stored**, or
 *   the SDK's own adoption value, and never above the received mark (rule 4). Written through to
 *   the [ImCursorStore]. This is the value reported in `convSeqs`.
 *
 * Four rules hold at all times:
 *
 * 1. `committed <= delivered`.
 * 2. On every connect and reconnect, before `conn.sync`, `delivered := max(committed, mark)` for
 *    **every** conversation ([resetDeliveredToBaseline]). Without that reset the repaired messages
 *    are dropped as duplicates by the very cursor that was too far ahead; and it is the mark, not
 *    `committed`, so that within one process what was handed over is not handed over again merely
 *    because the socket reconnected. A cold start has no mark beyond the snapshot entry, so there
 *    it is `committed` and everything uncommitted is replayed.
 * 3. `convSeqs` is built from `committed`, never from `delivered`.
 * 4. `committed <= mark`. A commit above the mark is held and lands, whole, when the mark reaches
 *    it: a commit carried over a hole is how a failed repair becomes permanent loss on the next
 *    cold start.
 *
 * Delivery is therefore at-least-once and the application must be idempotent on `messageId`.
 *
 * 两个游标：delivered 是本进程投递到应用的最高 seq（仅内存），committed 是应用声明"已落库"的
 * 最高 seq（持久化，且是上报给 conn.sync 的那个，永不超过 mark）。每次连接前把 delivered 复位到
 * max(committed, mark)——所有会话一律如此：同一进程内交出过的不因重连再交一次，冷启动没有 mark，就从 committed 重放。
 *
 * A third, per-conversation value sits beside them — the **received mark**, the highest seq this
 * process has received *contiguously* (or stepped over because a window the server answered in
 * full did not return it). Memory only, never written to the store, never reported in `convSeqs`,
 * never cleared by the reconnect reset. With `committed` it makes the reconnect baseline, and it
 * is what a repair judges duplicates against (CONTRACT.md §5.2(2)).
 *
 * 第三个值：本进程已收到的连续高水位（mark）。只在内存、不写存储、不进 convSeqs、不被重连的重置清掉；
 * 重连基线是 max(committed, mark)，补洞一律按它判重。
 *
 * Every method is safe from any thread. Each conversation is mutated from its own inbox coroutine,
 * but the reconnect reset runs on the resume coroutine while those inboxes are live, so all four
 * maps share one lock: a reset and the read of the received mark cannot interleave with a delivery.
 *
 * [onCommitMoved] is called (under the lock, so it must only schedule) whenever a held commit lands
 * because the mark caught up with it — the one way `committed` moves without a caller asking.
 */
internal class CursorBook(private val onCommitMoved: () -> Unit = {}) {

    /** Guards [committed], [delivered], [received] and [pendingCommits] together. Never held across a suspension. */
    private val lock = Any()

    private val committed = ConcurrentHashMap<String, Long>()
    private val delivered = ConcurrentHashMap<String, Long>()

    /**
     * The contiguous received mark, per conversation. See the class comment. Absent and 0 are
     * different answers: absent means this process holds no mark, 0 means "everything from 1 is
     * owed" (an adoption of an empty conversation).
     */
    private val received = HashMap<String, Long>()

    /**
     * Commits the application asked for above the mark (CONTRACT.md §5.2(4)). Held, not clamped: the
     * stored value stays where it was until the mark reaches the requested seq, and then the whole
     * request lands at once.
     *
     * 高于 mark 的提交先记下、不落盘，mark 追上之后整笔落下——提交越过洞，冷启动就从洞上方报，洞永久丢。
     */
    private val pendingCommits = HashMap<String, Long>()

    @Volatile
    var conversationCursor: Long = 0
        private set

    /**
     * Set when [ImCursorStore.load] failed. While it is set nothing is adopted and no cursor
     * advances, because a failed load is indistinguishable from a fresh install to the adoption
     * branch — and adopting on a failed load destroys history sitting intact in the app's own
     * database. See CONTRACT.md §5.8.
     */
    @Volatile
    var frozen: Boolean = false
        private set

    fun freeze() {
        frozen = true
    }

    /**
     * Replaces everything with the loaded snapshot. Called exactly once, from the load — and nothing
     * mutates this book before the load has finished (every inbox command and [ImClient.commit] waits
     * for it), so there is no earlier state for it to merge with.
     */
    fun restore(snapshot: ImCursorSnapshot): Unit = synchronized(lock) {
        committed.clear()
        delivered.clear()
        received.clear()
        pendingCommits.clear()
        for ((conversationId, seq) in snapshot.convSeqs) {
            if (seq >= 0) {
                committed[conversationId] = seq
                delivered[conversationId] = seq
            }
        }
        conversationCursor = snapshot.conversationCursor
    }

    fun committedOf(conversationId: String): Long = committed[conversationId] ?: 0L

    fun deliveredOf(conversationId: String): Long = delivered[conversationId] ?: 0L

    /**
     * Highest seq this process has received **without a hole below it** — since the first one it
     * received, or since the committed / adopted / skipped-to position. Memory only. Not reset on
     * reconnect. 0 when this process holds no mark (or a mark of 0).
     */
    fun receivedOf(conversationId: String): Long = synchronized(lock) { received[conversationId] ?: 0L }

    /**
     * Where the mark stands, or null when there is no record at all — "no record" and "a record of
     * 0" are different answers (CONTRACT.md §5.2(2)) and must not be collapsed into one default.
     */
    fun markOf(conversationId: String): Long? = synchronized(lock) { receivedBase(conversationId) }

    /** A commit the application asked for that is still waiting for the mark (§5.2(4)); 0 if none. */
    fun pendingCommitOf(conversationId: String): Long = synchronized(lock) { pendingCommits[conversationId] ?: 0L }

    /**
     * The position a reconnect resumes this conversation from, for **every** conversation:
     * `max(committed, mark)` (CONTRACT.md §5.2(2), rule A).
     *
     * 所有会话的重连基线都是 max(committed, mark)。
     */
    fun baselineOf(conversationId: String): Long = synchronized(lock) {
        maxOf(committedOf(conversationId), receivedBase(conversationId) ?: 0L)
    }

    /**
     * Whether this conversation is *not* first sight — the exact question the adoption branch asks
     * (§5.5): the snapshot, or this session, has an entry for it, **or** this process has received
     * something in it. False is what triggers adoption, so it has to answer "was it in the snapshot,
     * or has it been adopted since, or have we been shown it" — not "is its seq above zero". An empty
     * conversation legitimately sits at 0 and must not be adopted twice.
     *
     * A known conversation's repair range is computed by the resume run itself, from [baselineOf]:
     * `ConnController.Sync` diffs against `committed`, and only for a position above zero, so its
     * `gapsFrom` is either absent or too low.
     */
    fun isKnown(conversationId: String): Boolean = synchronized(lock) {
        committed.containsKey(conversationId) || received.containsKey(conversationId)
    }

    /**
     * §5.2 rule 2, rule A: `delivered := max(committed, mark)` for **every** conversation. Runs
     * before every `conn.sync`, including the first.
     *
     * The baseline is the mark and not `committed` for a committed conversation too: going back to
     * the commit would hand over again, on every reconnect, everything shown but not yet committed.
     * Going back to the mark (never past a hole) costs nothing in safety: what lies below it was
     * handed over, and only `commit` decides what a cold start replays.
     */
    fun resetDeliveredToBaseline(): Unit = synchronized(lock) {
        delivered.clear()
        for (conversationId in committed.keys + received.keys) {
            delivered[conversationId] = maxOf(committedOf(conversationId), receivedBase(conversationId) ?: 0L)
        }
    }

    /** Monotonic. Returns true when the cursor actually moved. Feeds the received mark too. */
    fun markDelivered(conversationId: String, seq: Long): Boolean {
        if (seq <= 0) return false
        synchronized(lock) {
            noteReceived(conversationId, seq)
            val known = delivered[conversationId] ?: 0L
            if (seq <= known) return false
            delivered[conversationId] = seq
            return true
        }
    }

    /**
     * Whether a message a **repair** returned goes to the application, and if so marks it
     * delivered — one atomic step, so the reconnect reset cannot land between the test and the mark.
     *
     * Judged against the mark, never against `delivered`, for **every** conversation (CONTRACT.md
     * §5.2(2), rule A). The live path can push `delivered` past a hole whose own repair failed;
     * judging the repair against it would drop exactly the seqs the repair was asked for, and the
     * window would then step the mark over them for good. Against the mark, every returned seq above
     * it is handed over — those above the hole a second time, which is at-least-once doing its job.
     * With no record at all, nothing returned is a duplicate.
     *
     * 补洞返回的消息一律按「连续已收到」（mark）判重，而不是按 delivered：后者可能已越过一个补洞失败的洞。
     */
    fun takeRepaired(conversationId: String, seq: Long): Boolean {
        if (seq <= 0) return false
        synchronized(lock) {
            val mark = receivedBase(conversationId)
            val fresh = mark == null || seq > mark
            if (fresh) markDelivered(conversationId, seq)
            return fresh
        }
    }

    /**
     * A `msg.sync` answer covered `[fromSeq, throughSeq]` completely. Seqs inside it that did not
     * come back (hidden from this user, deleted) are not holes, so the contiguous mark may step over
     * them — but only when the range starts at or below the mark's next seq; a range above a real
     * hole leaves the mark where it is.
     *
     * Moving the mark also lifts `delivered` to it (everything up to it was handed over or is hidden),
     * which keeps `mark <= delivered` and with it rule 1 for the commit the mark may now let land.
     */
    fun markRangeReceived(conversationId: String, fromSeq: Long, throughSeq: Long) {
        if (throughSeq <= 0 || throughSeq < fromSeq) return
        synchronized(lock) {
            val base = receivedBase(conversationId) ?: return
            if (fromSeq <= base + 1 && throughSeq > base) {
                received[conversationId] = throughSeq
                if (throughSeq > deliveredOf(conversationId)) delivered[conversationId] = throughSeq
                applyPendingCommit(conversationId)
            }
        }
    }

    /**
     * A declined repair (§5.6 step 5): everything up to [seq] is handed to the application as
     * "reload", not as a hole to resume from, so the received mark moves with the cursors.
     * Returns true when the committed cursor moved and the store therefore needs writing.
     */
    fun skipTo(conversationId: String, seq: Long): Boolean {
        if (frozen || seq <= 0) return false
        synchronized(lock) {
            if (seq > deliveredOf(conversationId)) delivered[conversationId] = seq
            liftReceived(conversationId, seq)
            var moved = false
            if (seq > committedOf(conversationId) || !committed.containsKey(conversationId)) {
                committed[conversationId] = seq
                moved = true
            }
            applyPendingCommit(conversationId)
            return moved
        }
    }

    /**
     * First sight (§5.5), atomically: if this conversation is not known (no snapshot entry, nothing
     * received by this process), [seq] becomes both cursors and the received mark, and true is
     * returned — the caller then flushes the store **before** anything is handed over. Not while the
     * store is frozen (§5.8).
     *
     * One check-and-set under the lock, because the resume run and the conversation's own inbox (a
     * live first sight, the acknowledgement of our own send) can both ask at once: two adoptions of
     * one conversation would let the second take a newer position over what the first handed over.
     */
    fun adoptIfUnknown(conversationId: String, seq: Long): Boolean {
        if (frozen) return false
        synchronized(lock) {
            if (committed.containsKey(conversationId) || received.containsKey(conversationId)) return false
            adoptLocked(conversationId, maxOf(seq, 0L))
            return true
        }
    }

    /**
     * Adoption without the "unknown" check. An adoption at zero leaves a mark of 0, so seq 1 is still
     * owed. Kept for the unit tests of the mark; the client adopts through [adoptIfUnknown].
     */
    fun adopt(conversationId: String, seq: Long): Unit = synchronized(lock) {
        if (frozen) return
        adoptLocked(conversationId, maxOf(seq, 0L))
    }

    private fun adoptLocked(conversationId: String, seq: Long) {
        committed[conversationId] = seq
        if (seq > deliveredOf(conversationId)) delivered[conversationId] = seq
        // Everything up to the adopted position counts as received: it is the contiguous base from here.
        liftReceived(conversationId, seq)
        applyPendingCommit(conversationId)
    }

    /**
     * Drops the received marks — and only them. For a session that is ending (logout, close): the
     * marks describe what *this* signed-in user was shown, and must not make a conversation look
     * known to whoever connects next.
     */
    fun forgetReceived(): Unit = synchronized(lock) { received.clear() }

    /**
     * Where the contiguous mark currently stands: its own value, else the committed entry (an entry
     * of 0 included — an adoption at 0 means "everything from 1 is owed"), else nothing.
     *
     * Nullable on purpose. "No record" and "a record of 0" must never collapse into one default of
     * 0: with no record the first seq received starts the mark, with a record of 0 only seq 1 can
     * move it. Reading both as 0 makes a first seq of 3 the start of an adopted-at-0 conversation,
     * and 1 and 2 are lost for good.
     */
    private fun receivedBase(conversationId: String): Long? = received[conversationId] ?: committed[conversationId]

    private fun noteReceived(conversationId: String, seq: Long) {
        val base = receivedBase(conversationId)
        if (base == null) {
            // First seq this process has for a conversation it holds no position in (only reachable
            // when the store is unusable, so there was no live first-sight adoption): that is where
            // the mark starts, exactly as an adoption would start it.
            received[conversationId] = seq
            applyPendingCommit(conversationId)
            return
        }
        // Contiguous only. Taking the maximum would step over a hole, and the next reconnect would
        // resume from beyond a message nobody received.
        if (seq == base + 1) {
            received[conversationId] = seq
            applyPendingCommit(conversationId)
        }
    }

    /** `received := max(received, seq)`, for a position the SDK itself declared (adopt, skip). */
    private fun liftReceived(conversationId: String, seq: Long) {
        if (seq < 0) return
        val current = received[conversationId]
        if (current == null || seq > current) received[conversationId] = seq
    }

    /**
     * Monotonic; a lower seq is ignored rather than an error, which is what lets an application
     * re-derive cursors from its own store by replaying them in any order.
     *
     * **Never past the mark** (CONTRACT.md §5.2(4), rule E). A commit above it is remembered and
     * lands, whole, when the mark reaches it; until then the stored and reported value does not move
     * at all — not even partway up to the mark. **With no record at all** (no snapshot entry, nothing
     * received — an application re-deriving its cursors before the first connect) there is no mark
     * for it to be above and no hole the SDK knows of, so it establishes the position the way an
     * adoption does: holding it instead let the resume run treat the conversation as first sight,
     * adopt `maxSeq` and drop everything between.
     *
     * Does not move `delivered` for a known conversation: the commit is not a delivery.
     *
     * Returns true when something changed and the store therefore needs writing.
     *
     * 提交不越过洞：高于 mark 的提交先记下，mark 追上之后整笔落下；没有任何记录的会话，commit 直接确立位置。
     */
    fun commit(conversationId: String, seq: Long): Boolean {
        if (frozen) return false
        if (seq <= 0) return false
        synchronized(lock) {
            if (seq <= committedOf(conversationId)) return false

            val mark = receivedBase(conversationId)
            if (mark == null) {
                committed[conversationId] = seq
                if (seq > deliveredOf(conversationId)) delivered[conversationId] = seq
                pendingCommits.remove(conversationId)
                return true
            }
            if (seq > mark) {
                if (seq > (pendingCommits[conversationId] ?: 0L)) pendingCommits[conversationId] = seq
                return false
            }

            committed[conversationId] = seq
            if (seq >= (pendingCommits[conversationId] ?: 0L)) pendingCommits.remove(conversationId)
            return true
        }
    }

    /** The mark moved: a held commit it now covers lands (§5.2(4)). Called under [lock]. */
    private fun applyPendingCommit(conversationId: String) {
        val pending = pendingCommits[conversationId] ?: return
        val mark = receivedBase(conversationId)
        if (mark == null || pending > mark) return

        pendingCommits.remove(conversationId)
        if (frozen || pending <= committedOf(conversationId)) return
        committed[conversationId] = pending
        onCommitMoved()
    }

    /** Monotonic. Only a completed `conn.sync` run may call this; see CONTRACT.md §5.6 step 8. */
    fun advanceConversationCursor(updatedAt: Long): Boolean {
        if (frozen) return false
        if (updatedAt <= conversationCursor) return false
        conversationCursor = updatedAt
        return true
    }

    fun snapshot(scope: String?): ImCursorSnapshot =
        ImCursorSnapshot(
            convSeqs = HashMap(committed),
            conversationCursor = conversationCursor,
            scope = scope,
        )

    /** What goes in `ResumeRequest.convSeqs`: committed, never delivered. */
    fun committedSeqs(): Map<String, Long> = HashMap(committed)
}

/**
 * Writes the snapshot out, coalescing ordinary commits and never coalescing an adoption.
 *
 * The asymmetry is the whole design and is worth stating where someone might "simplify" it away:
 * **a lost debounced commit costs one duplicate delivery; a lost cursor entry costs silent,
 * permanent data loss.** An adoption is the only write of the second kind — if it is lost, the
 * next cold start sees no entry for that conversation, adopts a *newer* `maxSeq`, and drops
 * everything in between. So [flushNow] is called before every `conn.sync` page and directly after
 * every adoption, while [schedule] is allowed to be lazy.
 *
 * Three more rules (CONTRACT.md §5.2(4), §5.5):
 *
 * - **Nothing is written before the snapshot has been read** ([loadSettled]). A write made earlier
 *   would carry only what this process set before the load and replace every other conversation's
 *   entry in the store with nothing.
 * - **A failed write is retried on a timer of its own** — after the debounce interval (1 s when it
 *   is off), doubling per consecutive failure to 30 s, until one succeeds — and every failure is
 *   surfaced through [onWriteFailed]. "The next flush will retry" is not enough: a live first-sight
 *   adoption may be the only write for a long time.
 * - **A disposed writer retries nothing** ([dispose], on close / logout). Its late write would
 *   overwrite what a newer client on the same store has written since.
 *
 * 普通提交可以合并，采纳（adoption）不可以：丢一次合并写只会多投一条重复消息，
 * 丢一条采纳记录会让下次冷启动采纳一个更新的 maxSeq，中间的消息永久静默丢失。
 * 加载完成前不写；写失败自己按定时器退避重试并照样报出；关闭之后不再重试。
 */
internal class CursorWriter(
    private val store: ImCursorStore,
    private val scope: CoroutineScope,
    private val storeContext: CoroutineContext,
    private val flushInterval: Duration,
    private val logger: ImLogger,
    private val snapshot: () -> ImCursorSnapshot,
    /** Every failed write, surfaced to the application (CONTRACT.md §5.5, §5.8's rule). */
    private val onWriteFailed: (ImException) -> Unit = {},
) {
    private val dirty = AtomicBoolean(false)
    private val writing = Mutex()

    @Volatile
    private var timer: Job? = null

    /** Consecutive failed writes; drives the retry backoff in [scheduleWriteRetry]. */
    @Volatile
    private var failedWrites = 0

    /**
     * True once the store's `load()` has **finished and been read**. Nothing is written before —
     * "load started" is not "load finished" — and nothing for the whole session after a failed load
     * (§5.8): that snapshot was never read, so a write would replace every entry it holds.
     */
    @Volatile
    var loadSettled: Boolean = false

    /** Set by [dispose]. A disposed writer schedules no write retries. */
    @Volatile
    private var disposed = false

    /** Whether a write retry (or a debounce) timer is pending. For tests. */
    val timerPending: Boolean get() = timer?.isActive == true

    /** Whether there is something not yet written. For tests. */
    val isDirty: Boolean get() = dirty.get()

    /** Marks the snapshot dirty without arming a timer. For a write that flushes immediately. */
    fun markDirty() {
        dirty.set(true)
    }

    /** Marks the snapshot dirty and arms the debounce timer if one is not already running. */
    fun schedule() {
        dirty.set(true)
        if (flushInterval <= Duration.ZERO) {
            scope.launch { flushNow() }
            return
        }
        if (timer?.isActive == true) return
        arm(flushInterval)
    }

    /**
     * Arms the debounce / retry timer. Its body **first lets go of [timer]**, before it writes: a write
     * the timer itself makes can fail, and [scheduleWriteRetry] must then see no pending timer — not
     * this one, still running — or a write retried by its own timer would be retried exactly once.
     * Lazy, so [timer] holds the job before the body can run and compare itself against it.
     *
     * 定时器体先放开 timer 再写：定时器自己做的那次写失败时，scheduleWriteRetry 不能把正在运行的自己当成「还有定时器」，否则只重试一次。
     */
    private fun arm(wait: Duration) {
        val job = scope.launch(start = CoroutineStart.LAZY) {
            delay(wait)
            val self = this.coroutineContext[Job]
            if (timer === self) timer = null
            flushNow()
        }
        timer = job
        job.start()
    }

    /**
     * Writes now, if anything changed since the last write. Suspends until the store returns.
     *
     * Always through [writing], and [dirty] is cleared only once the lock is held, right before the
     * snapshot is taken. Two consequences:
     * - a flush that waits for the lock has consumed nothing, so a [flushBlocking] or a cancellation in
     *   that window loses no change;
     * - a flush whose change an earlier, still-running write already carries does not return before
     *   that write has landed — an adoption is never handed over ahead of its write (rule B).
     *
     * 一律经写锁；dirty 在拿到锁之后、取快照之前才清。等锁的 flush 什么都没吃掉；改动已被在途写带走的 flush 也要等那次写落地才返回。
     */
    suspend fun flushNow() {
        // Before the load has finished, stay dirty: the load writes the state when it is done.
        if (!loadSettled) return
        writing.withLock { writeLocked() }
    }

    /** One write attempt; the caller holds [writing]. */
    private suspend fun writeLocked() {
        if (!dirty.getAndSet(false)) return
        // Taken inside the lock, after dirty was cleared: a change made from here on sets it again,
        // and two flushes racing cannot land an older snapshot last.
        val pending = snapshot()
        try {
            withContext(storeContext) { store.save(pending) }
            failedWrites = 0
        } catch (cancellation: CancellationException) {
            dirty.set(true)
            throw cancellation
        } catch (failure: Throwable) {
            // Leave it dirty, retry on a timer of its own, and say so — a store that silently
            // stopped saving looks exactly like one that is working until the next cold start.
            // 写失败：保持待写、自己安排重试（不等下一次无关的写），并照样报出。
            dirty.set(true)
            failedWrites += 1
            scheduleWriteRetry()
            surface(failure, "cursor store save failed; retrying, and a cold start may re-deliver messages")
        }
    }

    /**
     * After a failed write: try again after the debounce interval (1 s when that is 0), doubling per
     * consecutive failure to 30 s, until a write succeeds. Shares the debounce timer — a pending one
     * already covers it. Never on a disposed writer: the check is here, at the moment of scheduling,
     * because the write [ImClient.close] makes can fail after [dispose].
     */
    private fun scheduleWriteRetry() {
        if (disposed || timer?.isActive == true) return
        val base = if (flushInterval > Duration.ZERO) flushInterval else WriteRetryFloor
        val doublings = (failedWrites - 1).coerceIn(0, 16)
        val wait = minOf(WriteRetryMax, base * (1L shl doublings).toDouble())
        arm(wait)
    }

    /** Stops the debounce / retry timer and schedules no new retry. Does not write. */
    fun dispose() {
        disposed = true
        timer?.cancel()
        timer = null
    }

    /**
     * The last-gasp write on [ImClient.close].
     *
     * Blocking, on the caller's thread, and deliberately so: `close()` is not a suspending function
     * and the coroutine scope is about to be cancelled, so there is nowhere to put an asynchronous
     * write. The alternative is losing every commit made since the last debounce window, on the
     * one code path — logout, process teardown — where the next thing that happens is a cold start.
     * Attempted once; a failure is surfaced and not retried (the writer is disposed by then).
     *
     * Under the same lock as every other write. When it is free — the usual case — the write is made
     * here, before `close()` returns. When a write is in flight, waiting for it on this thread could
     * deadlock (that write may need the very thread `close()` was called on to finish), and writing
     * beside it would race it — two saves of one store at once, the older snapshot possibly landing
     * last. So the final write is queued behind it instead, on the store context and outside the
     * client's scope (which `close()` cancels next): it runs once the in-flight write lets go, and
     * writes whatever is still dirty then — including every change made while that write was running.
     *
     * 与其他写同一把锁。锁空闲时就地写完再返回；有写在途时不在调用线程上等（可能死锁）、也不与它并发写，
     * 而是排在它后面、在存储上下文里（不属于即将被取消的 scope）写一次，写的是届时仍待写的全部改动。
     */
    fun flushBlocking() {
        if (!loadSettled) return
        if (writing.tryLock()) {
            try {
                if (!dirty.getAndSet(false)) return
                try {
                    store.save(snapshot())
                } catch (failure: Throwable) {
                    dirty.set(true)
                    surface(failure, "cursor store save failed during close")
                }
            } finally {
                writing.unlock()
            }
            return
        }
        CoroutineScope(storeContext + Job()).launch {
            writing.withLock {
                if (!dirty.getAndSet(false)) return@withLock
                try {
                    store.save(snapshot())
                } catch (cancellation: CancellationException) {
                    dirty.set(true)
                    throw cancellation
                } catch (failure: Throwable) {
                    dirty.set(true)
                    surface(failure, "cursor store save failed during close")
                }
            }
        }
    }

    private fun surface(failure: Throwable, message: String) {
        logger.warn(message, failure)
        onWriteFailed(
            ImException(
                code = ImErrorCode.InternalError,
                message = "$message: ${failure.message ?: failure::class.simpleName}",
                cause = failure,
            ),
        )
    }

    private companion object {
        /** A failed write is retried after the debounce interval, or this when the debounce is off. */
        val WriteRetryFloor: Duration = 1.seconds

        /** …doubling per consecutive failure, to this. */
        val WriteRetryMax: Duration = 30_000.milliseconds
    }
}
