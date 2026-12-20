@file:OptIn(ExperimentalCoroutinesApi::class)

package com.cyaim.im.client

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import java.io.IOException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.seconds

/**
 * CONTRACT.md §5.2 — a conversation the application has been shown but has never committed.
 *
 * Found on a rolling gateway restart (round 96 D3): a client that never calls `commit` received 150
 * of 151 messages — one seq lost for good. The reconnect reset `delivered` back to a committed
 * position that did not exist, `isKnown` answered from the committed table only, so the
 * conversation was "first sight" again and adopted the server's `maxSeq`, stepping over everything
 * that landed while the socket was down. The server could not have reported the gap either:
 * `ConnController.Sync` emits `gapsFrom` only for a `convSeqs` position above zero.
 *
 * Ported scenario by scenario from `typescript/test/never-committed.test.ts` and
 * `flutter/test/never_committed_test.dart`.
 *
 * 从不 commit 的会话：重连时被当成首见、按服务端 maxSeq 采纳，断线期间落库的消息被永久跳过。
 */
class NeverCommittedTest {

    @Test
    fun `gets exactly what landed while disconnected, once each, and nothing it already had`() = runTest {
        val server = FakeServer()
        val store = RecordingCursorStore()
        val client = newClient(server.gateway, store = store)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        for (seq in 1L..5L) {
            server.gateway.latest.push(PushTarget.Message, messageJson("c1", seq))
            runCurrent()
        }
        assertEquals((1L..5L).toList(), received.map { it.seq })

        // First reconnect: 6..8 were stored server-side while the socket was down.
        server.maxSeq["c1"] = 8
        reconnect(server.gateway)
        val first = server.gateway.latest
        // Live first sight of seq 1 is an adoption at 0 (CONTRACT.md §5.5): an entry, never anything
        // above it. (Until 2026-12-20 this asserted `{}` — no live first-sight adoption existed.)
        assertEquals(
            mapOf("c1" to 0L),
            first.requestsTo("conn.sync").first().bodySeqMap("convSeqs"),
            "never committed, reported at the adoption point",
        )
        val repair = assertNotNull(first.requestsTo("msg.sync").singleOrNull())
        assertEquals(6L, repair.bodyLong("fromSeq"))
        assertEquals(8L, repair.bodyLong("toSeq"))
        assertEquals((1L..8L).toList(), received.map { it.seq })

        // Not adopted past the live first sight: the application still owns every commit above 0.
        assertEquals(0L, client.committedSeq("c1"))
        assertFalse(store.saves.any { (it.convSeqs["c1"] ?: 0L) != 0L }, "the received mark is never written")

        // Second reconnect: 9..10 landed. Still no replay of 1..8, still no loss.
        server.maxSeq["c1"] = 10
        reconnect(server.gateway)
        val second = assertNotNull(server.gateway.latest.requestsTo("msg.sync").singleOrNull())
        assertEquals(9L, second.bodyLong("fromSeq"))
        assertEquals(10L, second.bodyLong("toSeq"))

        // Third reconnect with nothing new: no repair at all.
        reconnect(server.gateway)
        assertTrue(server.gateway.latest.requestsTo("msg.sync").isEmpty())

        assertEquals((1L..10L).toList(), received.map { it.seq })
    }

    @Test
    fun `resumes from below a hole, not from the highest seq received`() = runTest {
        val server = FakeServer()
        val client = newClient(server.gateway)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 1))
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 2))
        runCurrent()

        // 4 arrives with 3 missing, and the live repair of 3 fails: 4 is still handed over.
        server.failingWindows += 3L..3L
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 4))
        runCurrent()
        assertEquals(listOf(1L, 2L, 4L), received.map { it.seq })

        // The contiguous mark is 2 — taking the maximum would resume from 5 and lose 3 for good.
        server.maxSeq["c1"] = 5
        reconnect(server.gateway)
        val repair = assertNotNull(server.gateway.latest.requestsTo("msg.sync").singleOrNull())
        assertEquals(3L, repair.bodyLong("fromSeq"))
        assertEquals(5L, repair.bodyLong("toSeq"))

        // 4 again is at-least-once; 3 arriving at all is the point.
        assertEquals(listOf(1L, 2L, 4L, 3L, 4L, 5L), received.map { it.seq })
    }

    @Test
    fun `repairs a conversation adopted at zero, which the server also never reports a gap for`() = runTest {
        // An empty conversation is adopted at 0, so the snapshot holds `{ empty: 0 }` — an entry, but
        // not a position the server will report a gap for.
        val server = FakeServer()
        server.maxSeq["empty"] = 0
        val client = newClient(server.gateway)
        val received = collectMessages(client)
        openClient(client, server.gateway)
        assertEquals(0L, client.committedSeq("empty"))

        server.gateway.latest.push(PushTarget.Message, messageJson("empty", 1))
        server.gateway.latest.push(PushTarget.Message, messageJson("empty", 2))
        runCurrent()

        server.maxSeq["empty"] = 4
        reconnect(server.gateway)
        assertEquals(
            mapOf("empty" to 0L),
            server.gateway.latest.requestsTo("conn.sync").first().bodySeqMap("convSeqs"),
        )
        val repair = assertNotNull(server.gateway.latest.requestsTo("msg.sync").singleOrNull())
        assertEquals(3L, repair.bodyLong("fromSeq"))
        assertEquals(4L, repair.bodyLong("toSeq"))
        assertEquals(listOf(1L, 2L, 3L, 4L), received.map { it.seq })
    }

    @Test
    fun `moves the mark over a page that returned nothing but said hasMore by exactly what the page read`() = runTest {
        // An all-hidden page with `hasMore` read `limit` raw rows from its cursor (CONTRACT.md §5.9):
        // every seq in [cursor, cursor + limit − 1] is hidden, so the mark crosses that span — and not
        // one seq further. Until 2026-12-20 the next cursor was `page.maxSeq + 1` (the conversation's
        // maximum, not how far the page read) and the mark stayed put; that skipped the rest of the
        // range for good, and this case was "does not move the mark past a page that returned
        // nothing but said hasMore".
        val server = FakeServer()
        val client = newClient(server.gateway, maxAutoRepairSeq = 1000)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 1))
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 2))
        runCurrent()

        server.maxSeq["c1"] = 600
        server.emptyMorePages = 1
        server.hangMsgSync = true
        reconnect(server.gateway)
        val pages = server.gateway.latest.requestsTo("msg.sync")
        assertEquals(2, pages.size)
        assertEquals(3L, pages[0].bodyLong("fromSeq"))
        assertEquals(500L, pages[0].bodyLong("limit"))
        assertEquals(503L, pages[1].bodyLong("fromSeq"), "the next page starts after what was read")
        assertEquals(listOf(1L, 2L), received.map { it.seq })

        // The socket dies with page 2 unanswered: the next run resumes from the mark, 502 — not 2,
        // not 600.
        server.hangMsgSync = false
        server.holdConnSync = true
        reconnect(server.gateway)
        assertEquals(502L, client.deliveredSeq("c1"), "the mark crossed exactly the hidden span")
        server.holdConnSync = false
        val socket = server.gateway.latest
        socket.deliver(server.resumeReply(socket.requestsTo("conn.sync").single()))
        runCurrent()
        val again = assertNotNull(socket.requestsTo("msg.sync").firstOrNull())
        assertEquals(503L, again.bodyLong("fromSeq"))
        assertEquals(listOf(1L, 2L) + (503L..600L).toList(), received.map { it.seq })
    }

    @Test
    fun `hands over a hole the live path stepped past, when the resume repair returns it`() = runTest {
        // Reconnect; before conn.sync is answered, 12 arrives live and its own repair of 4..11
        // fails, so 12 is handed over with `delivered` at 12 and the contiguous mark still at 3. The
        // resume repair of 4..12 then succeeds. Judged against `delivered`, 4..11 would be dropped
        // as duplicates and the window would step the mark over them — lost for good.
        val server = FakeServer()
        val client = newClient(server.gateway)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        for (seq in 1L..3L) server.gateway.latest.push(PushTarget.Message, messageJson("c1", seq))
        runCurrent()

        server.maxSeq["c1"] = 12
        server.holdConnSync = true
        server.failingWindows += 4L..11L
        reconnect(server.gateway)
        val socket = server.gateway.latest
        val pending = assertNotNull(socket.requestsTo("conn.sync").singleOrNull())

        socket.push(PushTarget.Message, messageJson("c1", 12))
        runCurrent()
        val live = assertNotNull(socket.requestsTo("msg.sync").singleOrNull())
        assertEquals(4L, live.bodyLong("fromSeq"))
        assertEquals(11L, live.bodyLong("toSeq"))
        assertEquals(listOf(1L, 2L, 3L, 12L), received.map { it.seq })

        server.failingWindows.clear()
        server.holdConnSync = false
        socket.deliver(server.resumeReply(pending))
        runCurrent()
        val resume = socket.requestsTo("msg.sync")[1]
        assertEquals(4L, resume.bodyLong("fromSeq"))
        assertEquals(12L, resume.bodyLong("toSeq"))

        // 4..11 handed over now, each once; 12 a second time (at-least-once).
        assertEquals(listOf(1L, 2L, 3L, 12L) + (4L..12L).toList(), received.map { it.seq })

        // And the mark is now honestly at 12: the next reconnect asks for nothing.
        reconnect(server.gateway)
        assertTrue(server.gateway.latest.requestsTo("msg.sync").isEmpty())
        assertEquals(13, received.size)
    }

    @Test
    fun `steps the mark over a seq hidden from this user, so reconnects stop repairing it`() = runTest {
        // 3 is hidden: the live repair of 3 comes back empty with hasMore false. Without stepping the
        // mark over it, every later reconnect would resume from 3 and replay everything after it.
        val server = FakeServer()
        server.hidden += 3L
        val client = newClient(server.gateway)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 1))
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 2))
        runCurrent()
        server.maxSeq["c1"] = 4
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 4))
        runCurrent()
        val repair = assertNotNull(server.gateway.latest.requestsTo("msg.sync").singleOrNull())
        assertEquals(3L, repair.bodyLong("fromSeq"))
        assertEquals(3L, repair.bodyLong("toSeq"))

        repeat(2) { round ->
            reconnect(server.gateway)
            assertTrue(
                server.gateway.latest.requestsTo("msg.sync").isEmpty(),
                "reconnect ${round + 1} repaired again",
            )
        }

        assertEquals(listOf(1L, 2L, 4L), received.map { it.seq })
    }

    @Test
    fun `a zero entry whose first live seq is not 1 still gets the whole range back, with no mark at all`() = runTest {
        // The snapshot holds `{ c1: 0 }` (an earlier process adopted it empty) and the first seq this
        // process sees is 5, so the mark stays at its base of 0 — a record of 0 only lets seq 1 move
        // it. The conversation is known, so 5 reveals a gap of 1..4 (CONTRACT.md §5.7) — and that
        // live repair fails, so 5 is handed over with the mark still 0. The reconnect resets
        // `delivered` to 0; 13 arriving while conn.sync is out reveals 1..12, whose live repair fails
        // too, and is handed over with `delivered` at 13. The self-computed repair 1..13 must then
        // hand over everything above the mark. Falling back to `delivered` there drops 1..12 as
        // "already seen", the full window steps the mark to 13, and 1..4 and 6..12 are gone for good
        // (the Dart probe: asked 1..12, handed over [5, 13]).
        // (Until 2026-12-20 the live path did no gap check at `delivered` 0, so the two live repairs
        // below did not happen; the resume repair and its judgement are unchanged.)
        val server = FakeServer()
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 0L)))
        val client = newClient(server.gateway, store = store)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        server.failingWindows += 1L..4L
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 5))
        runCurrent()
        val firstLive = assertNotNull(server.gateway.latest.requestsTo("msg.sync").singleOrNull())
        assertEquals(1L, firstLive.bodyLong("fromSeq"), "adopted at 0 and known: 5 owes 1..4")
        assertEquals(4L, firstLive.bodyLong("toSeq"))
        assertEquals(listOf(5L), received.map { it.seq })

        server.maxSeq["c1"] = 13
        server.holdConnSync = true
        server.failingWindows += 1L..12L
        reconnect(server.gateway)
        val socket = server.gateway.latest
        val pending = assertNotNull(socket.requestsTo("conn.sync").singleOrNull())
        assertEquals(0L, client.deliveredSeq("c1"))
        socket.push(PushTarget.Message, messageJson("c1", 13))
        runCurrent()
        val live = assertNotNull(socket.requestsTo("msg.sync").singleOrNull())
        assertEquals(1L, live.bodyLong("fromSeq"))
        assertEquals(12L, live.bodyLong("toSeq"))
        assertEquals(13L, client.deliveredSeq("c1"))

        server.holdConnSync = false
        socket.deliver(server.resumeReply(pending))
        runCurrent()
        val repair = socket.requestsTo("msg.sync")[1]
        assertEquals(1L, repair.bodyLong("fromSeq"))
        assertEquals(13L, repair.bodyLong("toSeq"))
        assertEquals(listOf(5L, 13L) + (1L..13L).toList(), received.map { it.seq })

        reconnect(server.gateway)
        assertTrue(server.gateway.latest.requestsTo("msg.sync").isEmpty(), "the mark is honestly at 13")
    }

    @Test
    fun `resumes from a skipped-to position, not from before the declined range`() = runTest {
        val server = FakeServer()
        val client = newClient(server.gateway, maxAutoRepairSeq = 10)
        val received = collectMessages(client)
        val reloads = collectReloads(client)
        openClient(client, server.gateway)

        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 1))
        runCurrent()
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 500))
        runCurrent()
        assertEquals(listOf("c1"), reloads)
        assertEquals(listOf(1L, 500L), received.map { it.seq })

        server.maxSeq["c1"] = 502
        server.gaps["c1"] = 500
        reconnect(server.gateway)
        // The skip committed 499; 500 was handed over and is the mark. The baseline is max(499, 500),
        // so the self-computed range starts at 501 and beats the server's gapsFrom of 500 (CONTRACT.md
        // §5.6 step 4). Until 2026-12-20 this asserted fromSeq 500 — 500 handed over a second time.
        val repair = assertNotNull(server.gateway.latest.requestsTo("msg.sync").singleOrNull())
        assertEquals(501L, repair.bodyLong("fromSeq"))
        assertEquals(502L, repair.bodyLong("toSeq"))
        assertEquals(499L, client.committedSeq("c1"))
    }

    @Test
    fun `a frozen store accumulates the mark but neither adopts nor repairs by itself`() = runTest {
        val server = FakeServer()
        val store = RecordingCursorStore(loadFailure = IOException("disk gone"))
        val client = newClient(server.gateway, store = store)
        val received = collectMessages(client)
        openClient(client, server.gateway)

        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 1))
        server.gateway.latest.push(PushTarget.Message, messageJson("c1", 2))
        runCurrent()

        server.maxSeq["c1"] = 5
        reconnect(server.gateway)
        assertTrue(server.gateway.latest.requestsTo("msg.sync").isEmpty(), "§5.8: the SDK moves nothing by itself")
        assertTrue(store.saves.isEmpty())
        assertEquals(listOf(1L, 2L), received.map { it.seq })
    }

    // ------------------------------------------------------------------ the received mark

    @Test
    fun `the mark starts at the first seq received and only moves contiguously`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot())

        book.markDelivered("c1", 7)
        assertEquals(7L, book.receivedOf("c1"))
        book.markDelivered("c1", 8)
        book.markDelivered("c1", 10)
        assertEquals(8L, book.receivedOf("c1"), "a seq past a hole does not move it")
        assertEquals(10L, book.deliveredOf("c1"))
        assertTrue(book.isKnown("c1"))

        // A range the server answered in full steps over seqs it did not return (hidden ones)...
        book.markRangeReceived("c1", 9, 10)
        assertEquals(10L, book.receivedOf("c1"))
        // ...but a range above a real hole does not.
        book.markRangeReceived("c1", 12, 20)
        assertEquals(10L, book.receivedOf("c1"))

        // Memory only: never in the snapshot, never reported.
        assertEquals(emptyMap(), book.snapshot(null).convSeqs)
        assertEquals(emptyMap(), book.committedSeqs())
    }

    @Test
    fun `the mark survives the reconnect reset and becomes delivered for a never-committed conversation`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot())

        book.markDelivered("c1", 1)
        book.markDelivered("c1", 2)
        book.markDelivered("c1", 4)
        book.resetDeliveredToBaseline()

        assertEquals(2L, book.deliveredOf("c1"))
        assertEquals(2L, book.receivedOf("c1"))
        assertEquals(2L, book.baselineOf("c1"))
        assertTrue(book.isKnown("c1"))
    }

    @Test
    fun `a committed conversation resets to the mark too, never past a hole`() {
        // CONTRACT.md §5.2(2), rule A: the baseline is max(committed, mark) for every conversation.
        // Until 2026-12-20 this case was "a committed conversation still resets to committed" and
        // asserted 3 — everything handed over past the commit came again on every reconnect.
        val book = CursorBook()
        book.restore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L)))

        book.markDelivered("c1", 4)
        book.markDelivered("c1", 5)
        book.markDelivered("c1", 7)
        assertEquals(5L, book.receivedOf("c1"))
        book.resetDeliveredToBaseline()

        assertEquals(5L, book.deliveredOf("c1"), "the mark, not committed; not 7 — 6 is a hole")
        assertEquals(5L, book.baselineOf("c1"))
        assertEquals(3L, book.committedOf("c1"), "the reset moves nothing durable")
    }

    @Test
    fun `the mark is moved by skipTo`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot())

        book.markDelivered("c1", 1)
        assertTrue(book.skipTo("c1", 100))
        assertEquals(100L, book.receivedOf("c1"))
        assertEquals(100L, book.committedOf("c1"))
        book.markDelivered("c1", 101)
        assertEquals(101L, book.receivedOf("c1"))
    }

    @Test
    fun `the mark is moved by adopt, and an adoption at zero owes everything from 1`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot())

        book.adopt("c1", 50)
        assertEquals(50L, book.receivedOf("c1"))
        book.markDelivered("c1", 52)
        assertEquals(50L, book.receivedOf("c1"))
        book.markDelivered("c1", 51)
        assertEquals(51L, book.receivedOf("c1"))

        book.adopt("empty", 0)
        assertTrue(book.isKnown("empty"))
        book.markDelivered("empty", 2)
        assertEquals(0L, book.receivedOf("empty"), "1 is still owed")
        book.markDelivered("empty", 1)
        book.markDelivered("empty", 2)
        assertEquals(2L, book.receivedOf("empty"))
        assertEquals(2L, book.baselineOf("empty"))
    }

    @Test
    fun `a snapshot entry of zero is a record, not the absence of one`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot(convSeqs = mapOf("c1" to 0L)))

        // Read as "no record", 3 would start the mark and 1, 2 would be lost for good.
        book.markDelivered("c1", 3)
        assertEquals(0L, book.receivedOf("c1"))
        assertEquals(0L, book.baselineOf("c1"))
        book.markDelivered("c1", 1)
        assertEquals(1L, book.receivedOf("c1"))
    }

    @Test
    fun `nothing received means not known`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot())
        assertFalse(book.isKnown("c1"))
        assertEquals(0L, book.baselineOf("c1"))
    }

    @Test
    fun `a repair of a never-committed conversation is judged by the mark, and a committed one by the mark too`() {
        // CONTRACT.md §5.2(2), rule A: duplicates are judged against the mark for every
        // conversation. Until 2026-12-20 a committed one kept the `delivered` test and this case
        // asserted that 6 (inside the hole 5..8, below delivered 9) was a duplicate — the very seq
        // the repair was asked for, dropped and then stepped over by the window.
        val book = CursorBook()
        book.restore(ImCursorSnapshot(convSeqs = mapOf("done" to 3L)))

        book.markDelivered("c1", 1)
        book.markDelivered("c1", 12)
        assertTrue(book.takeRepaired("c1", 5), "below delivered but above the mark: handed over")
        assertFalse(book.takeRepaired("c1", 1), "inside the contiguous range: a duplicate")

        book.markDelivered("done", 4)
        book.markDelivered("done", 9)
        assertTrue(book.takeRepaired("done", 6), "below delivered but above the mark (4): handed over")
        assertFalse(book.takeRepaired("done", 4), "inside the contiguous range: a duplicate")
        assertTrue(book.takeRepaired("done", 10))
    }

    @Test
    fun `forgetReceived and restore drop the marks`() {
        val book = CursorBook()
        book.restore(ImCursorSnapshot())
        book.markDelivered("c1", 1)
        book.forgetReceived()
        assertEquals(0L, book.receivedOf("c1"))

        book.markDelivered("c2", 1)
        book.restore(ImCursorSnapshot())
        assertFalse(book.isKnown("c2"))
    }

    // ---------------------------------------------------------------------------- harness

    /**
     * A server that has stored seqs `1..maxSeq` per conversation and answers `conn.sync` and
     * `msg.sync` from that, so a test only says what landed, not what each request returns.
     */
    private class FakeServer {
        val maxSeq = LinkedHashMap<String, Long>()
        val gaps = LinkedHashMap<String, Long>()
        val hidden = HashSet<Long>()

        /** `msg.sync` windows that fail with 1000, matched by exact `[fromSeq..toSeq]`. */
        val failingWindows = ArrayList<LongRange>()

        /** Answer this many `msg.sync` requests with an empty page that says `hasMore`. */
        var emptyMorePages = 0

        /** Leave `msg.sync` unanswered (after [emptyMorePages] are used up). */
        var hangMsgSync = false

        /** Leave `conn.sync` unanswered; the test answers it with [resumeReply]. */
        var holdConnSync = false

        val gateway = FakeGateway().apply {
            onRequest = { request ->
                when (request.target) {
                    "conn.sync" -> if (holdConnSync) null else resumeReply(request)
                    "msg.sync" -> syncReply(request)
                    else -> null
                }
            }
        }

        fun resumeReply(request: JsonObject): JsonObject = resumePage(
            request,
            conversations = maxSeq.map { (id, seq) -> conversationJson(id, maxSeq = seq) },
            gaps = gaps.toMap(),
        )

        private fun syncReply(request: JsonObject): JsonObject? {
            val conversationId = request.bodyString("conversationId")
            val from = request.bodyLong("fromSeq")
            val to = request.bodyLong("toSeq")
            val top = maxSeq[conversationId] ?: 0L
            if (failingWindows.any { it.first == from && it.last == to }) {
                return replyTo(request, JsonObject(emptyMap()), code = 1000)
            }
            if (emptyMorePages > 0) {
                emptyMorePages -= 1
                return syncPage(request, conversationId, emptyList(), hasMore = true, maxSeq = top)
            }
            if (hangMsgSync) return null
            val seqs = (from..minOf(to, top)).filter { it !in hidden }
            return syncPage(request, conversationId, seqs, maxSeq = top)
        }
    }

    private fun TestScope.reconnect(gateway: FakeGateway) {
        val count = gateway.sockets.size
        gateway.latest.networkFailure()
        runCurrent()
        advanceTimeBy(2.seconds)
        runCurrent()
        assertEquals(count + 1, gateway.sockets.size, "the client reopened")
        gateway.latest.opened()
        runCurrent()
    }
}
