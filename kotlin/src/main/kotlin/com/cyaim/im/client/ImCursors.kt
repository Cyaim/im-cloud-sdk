package com.cyaim.im.client

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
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

/**
 * The two cursors, per conversation, and the invariants between them (CONTRACT.md §5.2).
 *
 * - **`delivered`** — the highest seq handed to the application *in this process*. Memory only.
 *   Gap detection and duplicate suppression both read it.
 * - **`committed`** — the highest seq the application has told us it has **durably stored**.
 *   Written through to the [ImCursorStore]. This is the value reported in `convSeqs`.
 *
 * Three rules hold at all times:
 *
 * 1. `committed <= delivered`.
 * 2. On every connect and reconnect, before `conn.sync`, `delivered := committed`
 *    ([resetDeliveredToCommitted]). Without that reset the redelivered messages are dropped as
 *    duplicates by the very cursor that was too far ahead — the repair runs and delivers nothing.
 *    A conversation never committed (no entry, or an entry of 0) resets to the received mark below.
 * 3. `convSeqs` is built from `committed`, never from `delivered`.
 *
 * Delivery is therefore at-least-once and the application must be idempotent on `messageId`.
 *
 * 两个游标：delivered 是本进程投递到应用的最高 seq（仅内存），committed 是应用声明"已落库"的
 * 最高 seq（持久化，且是上报给 conn.sync 的那个）。每次连接前必须把 delivered 复位到 committed，
 * 否则补拉回来的消息会被那个跑得太前的游标当成重复丢掉。
 *
 * A third, per-conversation value sits beside them — the **received mark**, the highest seq this
 * process has received *contiguously*. Memory only, never written to the store, never reported in
 * `convSeqs`, never cleared by the reconnect reset. It is the baseline for a conversation the
 * application has been shown but has never committed (CONTRACT.md §5.2 rule 2): without it a
 * reconnect treats that conversation as first sight, adopts the server's `maxSeq`, and silently
 * drops everything that landed while the socket was down.
 *
 * 第三个值：本进程已收到的连续高水位。只在内存、不写存储、不进 convSeqs、不被重连的重置清掉；
 * 它是「收到过但从未提交」的会话在重连时的基线。
 *
 * Every method is safe from any thread. Each conversation is mutated from its own inbox coroutine,
 * but the reconnect reset runs on the resume coroutine while those inboxes are live, so all three
 * maps share one lock: a reset and the read of the received mark cannot interleave with a delivery.
 */
internal class CursorBook {

    /** Guards [committed], [delivered] and [received] together. Never held across a suspension. */
    private val lock = Any()

    private val committed = ConcurrentHashMap<String, Long>()
    private val delivered = ConcurrentHashMap<String, Long>()

    /**
     * The contiguous received mark, per conversation. See the class comment. Absent and 0 are
     * different answers: absent means this process holds no mark, 0 means "everything from 1 is
     * owed" (an adoption of an empty conversation).
     */
    private val received = HashMap<String, Long>()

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

    fun restore(snapshot: ImCursorSnapshot): Unit = synchronized(lock) {
        committed.clear()
        delivered.clear()
        received.clear()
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
     * The position a reconnect resumes this conversation from: `committed` once the application has
     * committed anything above zero, otherwise what this process received contiguously (§5.2).
     */
    fun baselineOf(conversationId: String): Long = synchronized(lock) {
        val committedSeq = committedOf(conversationId)
        if (committedSeq > 0) committedSeq else received[conversationId] ?: 0L
    }

    /**
     * Whether this conversation is *not* first sight — the exact question the adoption branch asks
     * (§5.5): the snapshot, or this session, has an entry for it, **or** this process has received
     * something in it. False is what triggers adoption, so it has to answer "was it in the snapshot,
     * or has it been adopted since, or have we been shown it" — not "is its seq above zero". An empty
     * conversation legitimately sits at 0 and must not be adopted twice.
     *
     * The second half is what keeps a conversation the application has been shown but has never
     * committed from being adopted on reconnect: adopting it takes the server's newest `maxSeq` and
     * drops everything that landed while the socket was down. Being known is only half of it — such
     * a conversation has no `convSeqs` entry (or a zero one), and the server only reports a gap for a
     * position above zero, so the resume computes its repair range itself from [baselineOf].
     */
    fun isKnown(conversationId: String): Boolean = synchronized(lock) {
        committed.containsKey(conversationId) || (received[conversationId] ?: 0L) > 0L
    }

    /**
     * §5.2 rule 2. Runs before every `conn.sync`, including the first.
     *
     * A conversation never committed (no entry, or an entry of 0) resets to its received mark
     * instead: it has no committed position to go back to, and going back to zero would let the
     * first live message after the reconnect skip gap detection altogether. Conversations that have
     * committed keep the at-least-once redelivery of everything past `committed`.
     */
    fun resetDeliveredToCommitted(): Unit = synchronized(lock) {
        delivered.clear()
        delivered.putAll(committed)
        for ((conversationId, mark) in received) {
            if (committedOf(conversationId) <= 0L && mark > 0L) delivered[conversationId] = mark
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
     * For a conversation that has committed: `seq > delivered`, unchanged. For one that never has
     * (`committed <= 0`): `seq > delivered` **or** `seq > received`. The live path can push
     * `delivered` past a hole whose own repair failed; judging the repair against it would drop
     * exactly the seqs the repair was asked for, and the window would then step the mark over them
     * for good. Against the mark, every returned seq above it is handed over — those above the hole
     * a second time, which is at-least-once doing its job.
     *
     * 从未提交的会话，补洞返回的消息按「连续已收到」判重，而不是按 delivered：后者可能已越过一个补洞失败的洞。
     */
    fun takeRepaired(conversationId: String, seq: Long): Boolean {
        if (seq <= 0) return false
        synchronized(lock) {
            val fresh = seq > deliveredOf(conversationId) ||
                (committedOf(conversationId) <= 0L && seq > (received[conversationId] ?: 0L))
            if (fresh) markDelivered(conversationId, seq)
            return fresh
        }
    }

    /**
     * A `msg.sync` answer covered `[fromSeq, throughSeq]` completely. Seqs inside it that did not
     * come back (hidden from this user, deleted) are not holes, so the contiguous mark may step over
     * them — but only when the range starts at or below the mark's next seq; a range above a real
     * hole leaves the mark where it is.
     */
    fun markRangeReceived(conversationId: String, fromSeq: Long, throughSeq: Long) {
        if (throughSeq <= 0 || throughSeq < fromSeq) return
        synchronized(lock) {
            val base = receivedBase(conversationId) ?: return
            if (fromSeq <= base + 1 && throughSeq > base) received[conversationId] = throughSeq
        }
    }

    /**
     * A declined repair (§5.6 step 5): everything up to [seq] is handed to the application as
     * "reload", not as a hole to resume from, so the received mark moves with the cursors.
     * Returns true when the committed cursor moved and the store therefore needs writing.
     */
    fun skipTo(conversationId: String, seq: Long): Boolean = synchronized(lock) {
        markDelivered(conversationId, seq)
        liftReceived(conversationId, seq)
        commit(conversationId, seq)
    }

    /**
     * First sight (§5.5): the server's `maxSeq` becomes both cursors, and the received mark — it is
     * the contiguous base from here. An adoption at zero leaves a mark of 0, so seq 1 is still owed.
     */
    fun adopt(conversationId: String, seq: Long): Unit = synchronized(lock) {
        markDelivered(conversationId, seq)
        commit(conversationId, seq)
        liftReceived(conversationId, seq)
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
            // First seq this process has for a conversation it holds no position in: that is where
            // the mark starts, exactly as an adoption would start it.
            received[conversationId] = seq
            return
        }
        // Contiguous only. Taking the maximum would step over a hole, and the next reconnect would
        // resume from beyond a message nobody received.
        if (seq == base + 1) received[conversationId] = seq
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
     * Returns true when something changed and the store therefore needs writing.
     */
    fun commit(conversationId: String, seq: Long): Boolean {
        if (frozen) return false
        if (seq < 0) return false
        synchronized(lock) {
            val known = committed[conversationId]
            if (known != null && seq <= known) return false
            committed[conversationId] = seq
            markDelivered(conversationId, seq)
            return true
        }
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
 * 普通提交可以合并，采纳（adoption）不可以：丢一次合并写只会多投一条重复消息，
 * 丢一条采纳记录会让下次冷启动采纳一个更新的 maxSeq，中间的消息永久静默丢失。
 */
internal class CursorWriter(
    private val store: ImCursorStore,
    private val scope: CoroutineScope,
    private val storeContext: CoroutineContext,
    private val flushInterval: Duration,
    private val logger: ImLogger,
    private val snapshot: () -> ImCursorSnapshot,
) {
    private val dirty = AtomicBoolean(false)
    private val writing = Mutex()

    @Volatile
    private var timer: Job? = null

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
        timer = scope.launch {
            delay(flushInterval)
            flushNow()
        }
    }

    /** Writes now, if anything changed since the last write. Suspends until the store returns. */
    suspend fun flushNow() {
        if (!dirty.getAndSet(false)) return
        val pending = snapshot()
        writing.withLock {
            try {
                withContext(storeContext) { store.save(pending) }
            } catch (cancellation: CancellationException) {
                dirty.set(true)
                throw cancellation
            } catch (failure: Throwable) {
                // Leave it dirty so the next flush retries. Losing this write costs duplicate
                // delivery, not data — but a store that keeps failing is worth saying out loud,
                // because the *next* cold start behaves as if the app had never run.
                dirty.set(true)
                logger.warn("cursor store write failed; cold start may re-deliver messages", failure)
            }
        }
    }

    /**
     * The last-gasp write on [ImClient.close].
     *
     * Blocking, on the caller's thread, and deliberately so: `close()` is not a suspending function
     * and the coroutine scope is about to be cancelled, so there is nowhere to put an asynchronous
     * write. The alternative is losing every commit made since the last debounce window, on the
     * one code path — logout, process teardown — where the next thing that happens is a cold start.
     */
    fun flushBlocking() {
        if (!dirty.getAndSet(false)) return
        try {
            store.save(snapshot())
        } catch (failure: Throwable) {
            dirty.set(true)
            logger.warn("cursor store write failed during close", failure)
        }
    }
}
