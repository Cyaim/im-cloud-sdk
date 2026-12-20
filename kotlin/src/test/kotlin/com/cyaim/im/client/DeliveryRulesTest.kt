@file:OptIn(ExperimentalCoroutinesApi::class)

package com.cyaim.im.client

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/**
 * CONTRACT.md §10 K1–K4, K7, K9, K11 — one baseline for every conversation (rule A), live first
 * sight adopted at `seq − 1` (rule B), commits that never cross a hole (rule E), and the §5.7 gap
 * condition "known", not "`deliveredSeq > 0`". Same names in all five SDKs; ported from
 * `typescript/test/delivery-rules.test.ts`.
 *
 * 契约 §10 的 K1–K4、K7、K9、K11：所有会话统一基线、实时首见按 seq−1 采纳、提交不越过洞、§5.7 的缺口条件按「已知」。
 */
class DeliveryRulesTest {

    private companion object {
        const val N = 40L
        const val K = 20L
    }

    /** K1's scenario, returned so K3 can cold-start on the same store afterwards. */
    private fun TestScope.k1Scenario(): Pair<Rig, RecordingCursorStore> {
        val store = RecordingCursorStore()
        val rig = rig(store = store, listing = { resumePage(it, listOf(conversationJson("c1", maxSeq = N, updatedAt = T))) })
        assertEquals(N, rig.client.deliveredSeq("c1"))
        assertEquals(N, store.held.convSeqs["c1"])

        for (seq in N + 1..N + 3) push(rig.socket, "c1", seq)
        assertEquals(3, rig.received.size)

        val socket = reconnect(rig)
        assertEquals(mapOf("c1" to N), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"), "convSeqs still reports committedSeq")
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = N + 5, updatedAt = T + 1)), gaps = mapOf("c1" to N + 1))
        val repair = socket.syncs().single()
        assertEquals(N + 4, repair.bodyLong("fromSeq"), "from the baseline max(committedSeq, mark) + 1, not from gapsFrom")
        assertEquals(N + 5, repair.bodyLong("toSeq"))
        answerSync(socket, repair, N + 4, N + 5)
        assertEquals(5, rig.received.size)
        return rig to store
    }

    @Test
    fun `K1 reconnectDoesNotReplayWhatWasHandedOver`() = runTest {
        val (rig, _) = k1Scenario()
        advanceTimeBy(40.milliseconds)
        runCurrent()
        assertEquals((N + 1..N + 5).toList(), rig.seqs)
        assertEquals(N, rig.client.committedSeq("c1"), "never committed: the reconnect moved nothing durable")
    }

    @Test
    fun `K2 selfComputedFromSeqBeatsGapsFrom`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to K))))
        for (seq in K + 1..K + 3) push(rig.socket, "c1", seq)
        assertEquals(3, rig.received.size)
        assertEquals(K, rig.client.committedSeq("c1"))

        val socket = reconnect(rig)
        assertEquals(mapOf("c1" to K), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = K + 5, updatedAt = T)), gaps = mapOf("c1" to K + 1))
        val repair = socket.syncs().single()
        assertEquals(K + 4, repair.bodyLong("fromSeq"))
        assertEquals(K + 5, repair.bodyLong("toSeq"))
        assertEquals(1, socket.syncs().size, "exactly one repair, not one per source")
    }

    @Test
    fun `K3 coldStartStillReplaysFromCommitted`() = runTest {
        val (first, store) = k1Scenario()
        val saved = store.held
        assertEquals(N, saved.convSeqs["c1"])
        first.client.close()

        // A new instance on the same store: no mark, so the baseline is committedSeq.
        val rig = rig(store = RecordingCursorStore(saved), listing = null)
        val socket = rig.socket
        assertEquals(mapOf("c1" to N), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        assertEquals(N, rig.client.deliveredSeq("c1"))

        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = N + 5, updatedAt = T + 1)), gaps = mapOf("c1" to N + 1))
        val repair = socket.syncs().single()
        assertEquals(N + 1, repair.bodyLong("fromSeq"))
        assertEquals(N + 5, repair.bodyLong("toSeq"))
        answerSync(socket, repair, N + 1, N + 5)
        assertEquals((N + 1..N + 5).toList(), rig.seqs)
    }

    @Test
    fun `K4 liveFirstSightAdoptsAtSeqMinusOneBeforeHandover`() = runTest {
        // A debounce long enough that only a synchronous flush could have put the entry there.
        val store = RecordingCursorStore()
        val rig = rig(store = store, flushInterval = 60.seconds)

        // What the store holds at the moment the collector runs.
        val storedAtHandover = mutableListOf<Long?>()
        backgroundScope.launch { rig.client.messages.collect { storedAtHandover += store.held.convSeqs["c1"] } }
        runCurrent()

        push(rig.socket, "c1", 301)
        assertEquals(listOf<Long?>(300), storedAtHandover, "the entry is on disk before the message is handed over")
        assertEquals(300L, rig.client.committedSeq("c1"))
        assertTrue(rig.socket.syncs().isEmpty(), "first sight is not a gap")
        val saved = store.held
        rig.client.close()

        // Cold start: the conversation is known at 300, so the run repairs from 301 instead of adopting.
        val restarted = rig(store = RecordingCursorStore(saved), listing = null)
        val socket = restarted.socket
        assertEquals(mapOf("c1" to 300L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 305, updatedAt = T)), gaps = mapOf("c1" to 301L))
        val repair = socket.syncs().single()
        assertEquals(301L, repair.bodyLong("fromSeq"))
        assertEquals(305L, repair.bodyLong("toSeq"))
        answerSync(socket, repair, 301, 305)
        assertEquals(5, restarted.received.size)
        assertEquals(300L, restarted.client.committedSeq("c1"), "not adopted at maxSeq")
    }

    @Test
    fun `K7 commitNeverCrossesAHole`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L)))
        val rig = rig(store = store)
        var socket = rig.socket

        push(socket, "c1", 4)
        rig.client.commit("c1", 4)
        rig.client.flushCursors()
        assertEquals(4L, store.held.convSeqs["c1"])

        // 8 reveals 5..7; that repair fails, 8 is handed over anyway — a hole below a delivered seq.
        push(socket, "c1", 8)
        refuse(socket, socket.syncs().single(), ImErrorCode.InternalError)
        assertEquals(listOf(4L, 8L), rig.seqs)
        assertEquals(8L, rig.client.deliveredSeq("c1"))

        // The application stores 8 and commits it. The stored value keeps what it held before that
        // commit — not clamped up to the mark, not past the hole.
        val writes = store.saves.size
        rig.client.commit("c1", 8)
        rig.client.flushCursors()
        runCurrent()
        assertEquals(4L, rig.client.committedSeq("c1"))
        assertEquals(4L, store.held.convSeqs["c1"])
        assertTrue(store.saves.drop(writes).all { it.convSeqs["c1"] == 4L }, "no write carries the commit over 5..7")

        // A crash here would cold-start from 4: the next conn.sync — the same thing a new process
        // sends — reports 4, not 8.
        socket = reconnect(rig)
        assertEquals(mapOf("c1" to 4L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 8, updatedAt = T)), gaps = mapOf("c1" to 5L))
        val repair = socket.syncs().single()
        assertEquals(5L, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, 5, 8)

        // The hole is repaired: the held commit lands, whole.
        assertEquals(8L, rig.client.committedSeq("c1"))
        rig.client.flushCursors()
        assertEquals(8L, store.held.convSeqs["c1"])
        assertEquals(listOf(4L, 8L, 5L, 6L, 7L, 8L), rig.seqs)
    }

    @Test
    fun `K9 adoptedAtZeroFirstLiveSeqThreeRepairsFirst`() = runTest {
        val rig = rig(listing = { resumePage(it, listOf(conversationJson("empty", maxSeq = 0, updatedAt = T))) })
        val socket = rig.socket
        assertEquals(0L, rig.client.committedSeq("empty"))
        assertEquals(0L, rig.client.deliveredSeq("empty"))

        push(socket, "empty", 3)
        val repair = socket.syncs().single()
        assertEquals(1L, repair.bodyLong("fromSeq"))
        assertEquals(2L, repair.bodyLong("toSeq"))
        answerSync(socket, repair, 1, 2, maxSeq = 3)
        assertEquals(listOf(1L, 2L, 3L), rig.seqs)
    }

    @Test
    fun `K11 ownSendAboveAHoleRepairsBeforeAdvancing`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to K))))
        val socket = rig.socket
        assertEquals(K, rig.client.deliveredSeq("c1"))

        sendAcknowledgedAt(rig, "c1", K + 3)

        // Without reconnecting, one msg.sync for the two seqs below our own.
        val repair = socket.syncs().single()
        assertEquals(K + 1, repair.bodyLong("fromSeq"))
        assertEquals(K + 2, repair.bodyLong("toSeq"))
        assertEquals(K, rig.client.deliveredSeq("c1"), "not advanced before the hole is repaired")
        answerSync(socket, repair, K + 1, K + 2, maxSeq = K + 3)
        assertEquals(K + 3, rig.client.deliveredSeq("c1"))
        assertEquals(listOf(K + 1, K + 2), rig.seqs)

        // The echo of our own send is a duplicate; the next live seq is contiguous — no further repair.
        push(socket, "c1", K + 3)
        push(socket, "c1", K + 4)
        assertEquals(listOf(K + 1, K + 2, K + 4), rig.seqs)
        assertEquals(1, socket.syncs().size)
        assertEquals(K, rig.client.committedSeq("c1"), "sending commits nothing")
    }

    @Test
    fun `K11 (first sight) an own send in an unknown conversation is adopted at seq-1 and flushed`() = runTest {
        val store = RecordingCursorStore()
        val rig = rig(store = store, flushInterval = 60.seconds)

        sendAcknowledgedAt(rig, "fresh", 7)
        assertEquals(7L, rig.client.deliveredSeq("fresh"))
        assertEquals(6L, store.held.convSeqs["fresh"], "adoption at seq − 1, written at once despite the debounce")
        assertEquals(6L, rig.client.committedSeq("fresh"))
        assertTrue(rig.socket.syncs().isEmpty(), "first sight is not a gap")
    }

    // ------------------------------------------------- every send entry, and a failed load

    /*
     * The server does not echo a message to the connection that sent it (MessageSender.cs: the
     * delivery excludes `originConnectionId`, "the sending device already has the message: it got
     * the ACK"). So the acknowledgement is the only time this device learns its own seq, and every
     * entry whose acknowledgement the server does not echo must record it. Of the Kotlin entries
     * that make the server assign a seq, that is `msg.send` alone (`ImClient.send` / `sendText`
     * delegate to it): `msg.forward` and `msg.streamComplete` send with `originConnectionId: null`
     * (MessageService.SendCopyAsync, StreamingMessageService), so their stored message *is* pushed
     * back to this connection and arrives through the ordinary path — recording them would make that
     * delivery a duplicate. `room.send` answers seq 0 and never touches a cursor.
     * 服务端不回显给发送连接：只有 msg.send 要在回执上记账；forward / streamComplete 会回推给本连接，不记；room.send 的 seq 恒为 0。
     */

    @Test
    fun `PA1 msg dot send into a new conversation, then a reconnect - what landed meanwhile is repaired, not adopted over`() = runTest {
        val store = RecordingCursorStore()
        val rig = rig(store = store)

        // A brand-new conversation: our own send is its seq 1. No echo will ever come.
        sendAcknowledgedAt(rig, "fresh", 1)
        assertEquals(1L, rig.client.deliveredSeq("fresh"))
        assertEquals(0L, store.held.convSeqs["fresh"], "first sight through our own send: adopted at seq − 1 and written")

        // Offline, the other side sends 2 and 3. Reconnect: the run lists fresh at maxSeq 3.
        val socket = reconnect(rig)
        assertEquals(mapOf("fresh" to 0L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("fresh", maxSeq = 3, updatedAt = T)))
        val repair = socket.syncs().single()
        assertEquals(2L, repair.bodyLong("fromSeq"), "known: repaired from the mark, not adopted at 3")
        assertEquals(3L, repair.bodyLong("toSeq"))
        answerSync(socket, repair, 2, 3)
        assertEquals(listOf(2L, 3L), rig.seqs)
        assertEquals(0L, rig.client.committedSeq("fresh"))
    }

    @Test
    fun `PA3 msg dot send into a new conversation, then a cold start - the next process repairs from the send`() = runTest {
        val store = RecordingCursorStore()
        val first = rig(store = store)
        sendAcknowledgedAt(first, "fresh", 1)
        val saved = store.held
        first.client.close()

        val cold = rig(store = RecordingCursorStore(saved), listing = null)
        val socket = cold.socket
        assertEquals(mapOf("fresh" to 0L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("fresh", maxSeq = 3, updatedAt = T)))
        val repair = socket.syncs().single()
        assertEquals(1L, repair.bodyLong("fromSeq"), "a cold start replays everything above committedSeq 0")
        answerSync(socket, repair, 1, 3)
        assertEquals(listOf(1L, 2L, 3L), cold.seqs)
    }

    @Test
    fun `forward and streamComplete acknowledgements move no cursor - the server pushes those back to this connection`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 5L))))
        val socket = rig.socket

        var forwarded = false
        backgroundScope.launch {
            rig.client.msg.forward(ForwardMessagesRequest(sourceConversationId = "c0", messageIds = listOf(1L), targetConversationIds = listOf("c1")))
            forwarded = true
        }
        runCurrent()
        val forward = socket.requestsTo("msg.forward").single()
        socket.deliver(
            replyTo(
                forward,
                kotlinx.serialization.json.buildJsonArray {
                    add(
                        kotlinx.serialization.json.buildJsonObject {
                            put("messageId", 1L)
                            put("seq", 6L)
                            put("conversationId", "c1")
                            put("clientMsgId", "f")
                            put("createTime", 1L)
                        },
                    )
                },
            ),
        )
        runCurrent()
        assertTrue(forwarded)
        assertEquals(5L, rig.client.deliveredSeq("c1"), "forward records nothing")

        var completed = false
        backgroundScope.launch {
            rig.client.msg.streamComplete(CompleteStreamRequest(streamId = "s1"))
            completed = true
        }
        runCurrent()
        val complete = socket.requestsTo("msg.streamComplete").single()
        socket.deliver(
            replyTo(
                complete,
                kotlinx.serialization.json.buildJsonObject {
                    put("messageId", 2L)
                    put("seq", 7L)
                    put("conversationId", "c1")
                    put("clientMsgId", "s")
                    put("createTime", 1L)
                },
            ),
        )
        runCurrent()
        assertTrue(completed)
        assertEquals(5L, rig.client.deliveredSeq("c1"), "streamComplete records nothing")

        // The server's pushes of both stored messages reach the application.
        push(socket, "c1", 6)
        push(socket, "c1", 7)
        assertEquals(listOf(6L, 7L), rig.seqs)
        assertTrue(socket.syncs().isEmpty())
    }

    @Test
    fun `PC a failed load writes nothing for the session - commits do not overwrite the store`() = runTest {
        // CONTRACT.md §5.2(4), §5.8: the snapshot was never read, so any write would carry only what
        // this session touched — `{c1: 6}` over `{c1: 5, c2: 10}` — and the next cold start would
        // adopt c2 past 11..15.
        val shared = SharedStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 5L, "c2" to 10L)))
        var failLoad = true
        val flaky = object : ImCursorStore {
            override fun load(): ImCursorSnapshot {
                if (failLoad) {
                    failLoad = false
                    throw java.io.IOException("transient read error")
                }
                return shared.load()
            }

            override fun save(snapshot: ImCursorSnapshot) = shared.save(snapshot)
        }

        val a = rig(store = flaky)
        assertIsFailed(a.client.cursorStoreState.value)
        push(a.socket, "c1", 6)
        assertEquals(listOf(6L), a.seqs)
        a.client.commit("c1", 6)
        a.client.flushCursors()
        advanceTimeBy(120.seconds)
        runCurrent()
        a.client.close()
        assertTrue(shared.saves.isEmpty(), "nothing written by a session whose load failed: ${shared.saves}")

        // The next process reads the store intact and repairs c2 instead of adopting it.
        val b = rig(store = flaky, listing = null)
        val socket = b.socket
        assertEquals(mapOf("c1" to 5L, "c2" to 10L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c2", maxSeq = 15, updatedAt = T)), gaps = mapOf("c2" to 11L))
        val repair = socket.syncs().single()
        assertEquals(11L, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, 11, 15)
        assertEquals((11L..15L).toList(), b.seqs)
    }

    private fun assertIsFailed(state: ImCursorStoreState) {
        assertTrue(state is ImCursorStoreState.Failed, "load failed: $state")
    }

    // ------------------------------------------------------------------ adversarial probes

    /*
     * For each rule, a timing that would lose a message for good if the rule were implemented
     * carelessly. Each ends by asserting every seq reached the application and the stored cursor
     * never passed a seq that did not.
     * 对抗性探针：每条规则找一个「消息永久收不到」的时序。
     */

    @Test
    fun `A - a failed hole under a repaired one, on a committed conversation, is repaired from below both after a reconnect`() = runTest {
        // 1..2 handed; 5 reveals 3..4, repair fails; 9 reveals 6..8, repair succeeds — a window
        // answered in full that starts above the mark. Stepping the mark over it would put the
        // baseline at 9 and 3..4 would never be asked for again.
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 0L))))
        var socket = rig.socket

        push(socket, "c1", 1)
        push(socket, "c1", 2)
        rig.client.commit("c1", 2)

        push(socket, "c1", 5)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        assertEquals(3, rig.received.size)

        push(socket, "c1", 9)
        val second = socket.syncs()[1]
        assertEquals(6L, second.bodyLong("fromSeq"))
        answerSync(socket, second, 6, 8, maxSeq = 9)
        assertEquals(7, rig.received.size)

        rig.client.commit("c1", 9)
        assertEquals(2L, rig.client.committedSeq("c1"), "held below the hole at 3")

        socket = reconnect(rig)
        assertEquals(2L, rig.client.deliveredSeq("c1"), "the baseline is the mark, below the failed hole")
        assertEquals(mapOf("c1" to 2L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 9, updatedAt = T)), gaps = mapOf("c1" to 3L))
        val repair = socket.syncs().single()
        assertEquals(3L, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, 3, 9)
        assertEquals(9L, rig.client.committedSeq("c1"))

        val seen = rig.seqs.toSet()
        for (seq in 1L..9L) assertTrue(seq in seen, "seq $seq never reached the application")
    }

    @Test
    fun `A - a resume repair cut off between pages continues from the mark on the next reconnect`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L))), listing = null)
        var socket = rig.socket
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 30, updatedAt = T)), gaps = mapOf("c1" to 11L))
        // First page: 11..15 and hasMore. Then the socket dies before the second page is answered.
        answerSync(socket, socket.syncs()[0], 11, 15, hasMore = true, maxSeq = 30)
        assertEquals(2, socket.syncs().size)
        assertEquals(15L, rig.client.deliveredSeq("c1"))

        socket = reconnect(rig)
        assertEquals(15L, rig.client.deliveredSeq("c1"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 30, updatedAt = T)), gaps = mapOf("c1" to 11L))
        val repair = socket.syncs().single()
        assertEquals(16L, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, 16, 30)
        assertEquals((11L..30L).toList(), rig.seqs)
    }

    @Test
    fun `B - live first sight while a conn dot sync run that lists the conversation is in flight loses nothing between`() = runTest {
        val store = RecordingCursorStore()
        val rig = rig(store = store, listing = null)
        val socket = rig.socket

        // 301 arrives live before the run's answer, which lists the conversation at 305.
        push(socket, "c1", 301)
        assertEquals(1, rig.received.size)
        assertEquals(300L, store.held.convSeqs["c1"])

        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 305, updatedAt = T)))
        val repair = socket.syncs().single()
        assertEquals(302L, repair.bodyLong("fromSeq"), "known now: repaired from the baseline, not adopted at 305")
        answerSync(socket, repair, 302, 305)
        assertEquals(listOf(301L, 302L, 303L, 304L, 305L), rig.seqs)
        assertEquals(300L, rig.client.committedSeq("c1"))
    }

    @Test
    fun `B - a live first-sight adoption whose write fails is surfaced, not silent`() = runTest {
        // The one remaining way B's entry can be missing at the next cold start. It cannot be made
        // safe inside the SDK (the store is the integrator's), so it must at least be loud.
        val failing = object : ImCursorStore {
            override fun load(): ImCursorSnapshot = ImCursorSnapshot()
            override fun save(snapshot: ImCursorSnapshot): Unit = throw java.io.IOException("disk full")
        }
        val rig = rig(store = failing)
        push(rig.socket, "c1", 301)
        assertEquals(1, rig.received.size)
        assertTrue(rig.errors.any { it.message!!.contains("cursor store save failed") }, rig.errors.joinToString("\n"))
    }

    @Test
    fun `E + own send - a failed repair under an own-send ack holds every commit above it until a reconnect repairs it`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to K)))
        val rig = rig(store = store)
        var socket = rig.socket

        // The application commits its own message the moment send returns — before the SDK has
        // looked at the acknowledgement. In Kotlin the acknowledgement is queued on the
        // conversation's inbox before `send` returns, so the repair request is already out.
        sendAcknowledgedAt(rig, "c1", K + 3)
        rig.client.commit("c1", K + 3)
        assertEquals(K, rig.client.committedSeq("c1"))

        refuse(socket, socket.syncs().single(), ImErrorCode.InternalError)
        assertEquals(K + 3, rig.client.deliveredSeq("c1"))

        push(socket, "c1", K + 4)
        assertEquals(1, rig.received.size)
        rig.client.commit("c1", K + 4)
        rig.client.flushCursors()
        runCurrent()
        assertEquals(K, rig.client.committedSeq("c1"))
        assertTrue(store.saves.all { it.convSeqs["c1"] == K }, "nothing written past the hole at K+1")

        socket = reconnect(rig)
        assertEquals(mapOf("c1" to K), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = K + 4, updatedAt = T)), gaps = mapOf("c1" to K + 1))
        val repair = socket.syncs().single()
        assertEquals(K + 1, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, K + 1, K + 4)
        assertEquals(K + 4, rig.client.committedSeq("c1"))
        val seen = rig.seqs.toSet()
        for (seq in listOf(K + 1, K + 2, K + 4)) assertTrue(seq in seen, "seq $seq never reached the application")
    }
}
