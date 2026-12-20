@file:OptIn(ExperimentalCoroutinesApi::class)

package com.cyaim.im.client

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/**
 * CONTRACT.md §10 K5, K6, K8, K10 and P1–P10 — a repair has an outcome (rule C), a failed one is
 * retried on the same connection (rule D), and the cursor writes that go with them (§5.2(4), §5.5).
 * Same names in all five SDKs; ported from `typescript/test/repair-outcomes.test.ts`.
 *
 * Kotlin differences worth knowing when reading these against the TypeScript originals:
 * - the resume run does not wait for one conversation's repair before the next one's (each
 *   conversation has its own inbox), so two repairs of a run are out at once and the test answers
 *   them by conversation, not by order;
 * - virtual time stands in for `ManualTimers`, and [ZeroRandom] for `random: () => 0`;
 * - `close()` (and `logout()`, which ends in it) is terminal — there is no `disconnect()` / reconnect
 *   of the same instance, so "connecting again re-enables write retries" has nothing to apply to;
 * - an unanswered TypeScript request times out after 300 ms; here a test refuses it explicitly.
 *
 * 契约 §10 的 K5、K6、K8、K10 与 P1–P10：补洞有成败、失败的补洞在同一连接上退避重试，以及与之相关的游标写。
 */
class RepairOutcomesTest {

    /** `client.flushCursors()`, then what the store holds. */
    private suspend fun Rig.flushed(store: RecordingCursorStore): ImCursorSnapshot {
        client.flushCursors()
        return store.held
    }

    private fun FakeSocket.syncFor(conversationId: String): List<kotlinx.serialization.json.JsonObject> =
        syncs().filter { it.bodyString("conversationId") == conversationId }

    // ------------------------------------------------------------------ K5, K6, K8, K10

    @Test
    fun `K5 failedRepairHoldsConversationCursor`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L, "c2" to 5L), conversationCursor = T))
        val rig = rig(store = store, listing = null)
        var socket = rig.socket
        val listing = listOf(conversationJson("c1", maxSeq = 12, updatedAt = T + 10), conversationJson("c2", maxSeq = 7, updatedAt = T + 20))
        answerConnSync(socket, listing, gaps = mapOf("c1" to 11L, "c2" to 6L))

        // c1's repair fails (retryable); c2's settles.
        refuse(socket, socket.syncFor("c1").single(), ImErrorCode.InternalError)
        answerSync(socket, socket.syncFor("c2").single(), 6, 7)
        assertEquals(2, rig.received.size)
        rig.client.flushCursors()

        assertEquals(T, rig.client.conversationCursor, "one repair did not settle: the run does not move it")
        assertTrue(store.saves.all { it.conversationCursor == T }, "no write carried a newer conversationCursor")

        // The next run carries the old value, so the server lists c1 again even if it has gone quiet.
        socket = reconnect(rig)
        assertEquals(0, rig.client.pendingRepairRetries, "the pending retry died with its socket")
        assertEquals(T, socket.requestsTo("conn.sync")[0].bodyLong("conversationCursor"))
        answerConnSync(socket, listing, gaps = mapOf("c1" to 11L, "c2" to 6L))
        val repair = socket.syncs().single()
        assertEquals("c1", repair.bodyString("conversationId"), "c2 is at its baseline: nothing owed")
        assertEquals(11L, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, 11, 12)

        // Every repair of this run settled: now it moves, to the newest updatedAt across the run.
        assertEquals(T + 20, rig.client.conversationCursor)
        assertEquals(T + 20, rig.flushed(store).conversationCursor)
        assertEquals(listOf("c2:6", "c2:7", "c1:11", "c1:12"), rig.received.map { "${it.conversationId}:${it.seq}" })
    }

    @Test
    fun `K6 failedRepairRetriesOnSameConnection`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
        val socket = rig.socket
        val sockets = rig.gateway.sockets.size

        push(socket, "c1", 4)
        // 8 reveals 5..7; that repair fails, and 8 is handed over above the hole.
        push(socket, "c1", 8)
        refuse(socket, socket.syncs().single(), ImErrorCode.InternalError)
        assertEquals(listOf(4L, 8L), rig.seqs)
        assertEquals(1, rig.client.pendingRepairRetries, "one retry armed")

        // Nothing before its time (1 s − 20 % with the jitter pinned at 0)…
        advanceTimeBy(799.milliseconds)
        runCurrent()
        assertEquals(1, socket.syncs().size)

        // …and a clock advanced to 1 s retries, on the same socket.
        advanceTimeBy(201.milliseconds)
        runCurrent()
        val retry = socket.syncs()[1]
        assertEquals(5L, retry.bodyLong("fromSeq"), "from mark + 1")
        assertEquals(8L, retry.bodyLong("toSeq"), "to max(deliveredSeq, toSeq of the failed repair)")
        answerSync(socket, retry, 5, 8)
        // 5, 6, 7 for the first time; 8 a second time — above the hole, at-least-once (§5.2(2)).
        assertEquals(listOf(4L, 8L, 5L, 6L, 7L, 8L), rig.seqs)
        for (seq in 5L..7L) assertEquals(1, count(rig.seqs, seq), "hole seq $seq handed over exactly once")
        assertEquals(sockets, rig.gateway.sockets.size, "no reconnect")
        assertEquals(0, rig.client.pendingRepairRetries, "settled: no further retry")

        // The hole is closed: a commit of 8 lands at once.
        rig.client.commit("c1", 8)
        assertEquals(8L, rig.client.committedSeq("c1"))
        advanceTimeBy(120.seconds)
        runCurrent()
        assertEquals(2, socket.syncs().size)
    }

    @Test
    fun `K8 terminalRefusalSettlesLikeOversized`() = runTest {
        // One scenario, five refusals: a terminal code settles exactly like an oversized range; the
        // held codes (§7.3: 1101 without a token refresh, 1201, 2101, 2102) neither settle nor are
        // retried here.
        val cases = listOf(
            ImErrorCode.NotGroupMember to true,
            ImErrorCode.TokenExpired to false,
            ImErrorCode.AppDisabled to false,
            2101 to false, // AppSuspended
            2102 to false, // AppDeleted
        )

        for ((code, settles) in cases) {
            val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L), conversationCursor = T))
            val rig = rig(store = store, listing = null)
            val socket = rig.socket
            answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 15, updatedAt = T + 5)), gaps = mapOf("c1" to 11L))
            refuse(socket, socket.syncs().single(), code)
            rig.client.flushCursors()
            runCurrent()

            if (settles) {
                assertEquals(listOf("c1"), rig.reloads, "$code: conversationNeedsReload once")
                assertEquals(15L, rig.client.deliveredSeq("c1"), "$code: deliveredSeq at toSeq")
                assertEquals(15L, rig.client.committedSeq("c1"), "$code: committedSeq at toSeq")
                assertEquals(15L, store.held.convSeqs["c1"])
                assertEquals(T + 5, rig.client.conversationCursor, "$code: conversationCursor advances as normal")
                assertEquals(T + 5, rig.flushed(store).conversationCursor)
            } else {
                assertEquals(emptyList(), rig.reloads, "$code: no conversationNeedsReload")
                assertEquals(10L, rig.client.deliveredSeq("c1"), "$code: deliveredSeq does not move")
                assertEquals(10L, rig.client.committedSeq("c1"), "$code: committedSeq does not move")
                assertEquals(T, rig.client.conversationCursor, "$code: conversationCursor does not move")
                assertTrue(store.saves.all { it.convSeqs["c1"] == 10L && it.conversationCursor == T }, "$code: nothing written")
            }

            // Neither outcome is retried on this connection.
            assertEquals(0, rig.client.pendingRepairRetries, "$code: no retry armed")
            advanceTimeBy(120.seconds)
            runCurrent()
            assertEquals(1, socket.syncs().size, "$code: no same-connection retry")
            assertTrue(rig.received.isEmpty())
            rig.client.close()
        }
    }

    @Test
    fun `K10 failedResumeRepairRetriesOnSameConnection`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L), conversationCursor = T))
        val rig = rig(store = store, listing = null)
        var socket = rig.socket
        val sockets = rig.gateway.sockets.size
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 15, updatedAt = T + 5)), gaps = mapOf("c1" to 11L))
        refuse(socket, socket.syncs().single(), ImErrorCode.ServiceUnavailable)
        assertEquals(1, rig.client.pendingRepairRetries)
        // The run just reset deliveredSeq to the baseline: the hole lies entirely above it.
        assertEquals(10L, rig.client.deliveredSeq("c1"))

        advanceTimeBy(1.seconds)
        runCurrent()
        val retry = socket.syncs()[1]
        assertEquals(11L, retry.bodyLong("fromSeq"), "mark + 1")
        assertEquals(15L, retry.bodyLong("toSeq"), "the failed repair's toSeq, though deliveredSeq is only 10")
        answerSync(socket, retry, 11, 15)
        assertEquals((11L..15L).toList(), rig.seqs)
        assertEquals(sockets, rig.gateway.sockets.size, "no reconnect")

        // The retry succeeded, but the run that failed is over: conversationCursor stays for the next run.
        assertEquals(T, rig.client.conversationCursor)
        assertEquals(T, rig.flushed(store).conversationCursor)
        assertTrue(store.saves.all { it.conversationCursor == T })

        socket = reconnect(rig)
        assertEquals(T, socket.requestsTo("conn.sync")[0].bodyLong("conversationCursor"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 15, updatedAt = T + 5)), gaps = mapOf("c1" to 11L))
        assertEquals(T + 5, rig.client.conversationCursor)
        assertTrue(socket.syncs().isEmpty(), "nothing owed: the baseline is the mark")
        assertEquals(5, rig.received.size, "nothing handed over again")
    }

    // ------------------------------------------------------------------ the retry schedule

    @Test
    fun `repair retry schedule - starts at 1 s, doubles, pins the base at 30 s, ±20 percent around it`() {
        val half = object : Random() {
            override fun nextBits(bitCount: Int): Int = 0
            override fun nextDouble(): Double = 0.5
        }
        val one = object : Random() {
            override fun nextBits(bitCount: Int): Int = 0
            override fun nextDouble(): Double = 1.0
        }
        assertEquals(1_000L, Backoff.repairRetryDelay(1, half).inWholeMilliseconds)
        assertEquals(2_000L, Backoff.repairRetryDelay(2, half).inWholeMilliseconds)
        assertEquals(16_000L, Backoff.repairRetryDelay(5, half).inWholeMilliseconds)
        assertEquals(Backoff.REPAIR_RETRY_MAX_MS, Backoff.repairRetryDelay(6, half).inWholeMilliseconds)
        assertEquals(Backoff.REPAIR_RETRY_MAX_MS, Backoff.repairRetryDelay(1_000_000, half).inWholeMilliseconds, "the exponent cannot run away")
        assertEquals(800L, Backoff.repairRetryDelay(1, ZeroRandom()).inWholeMilliseconds)
        assertEquals(1_200L, Backoff.repairRetryDelay(1, one).inWholeMilliseconds)
        assertEquals(24_000L, Backoff.repairRetryDelay(9, ZeroRandom()).inWholeMilliseconds)
        assertEquals(36_000L, Backoff.repairRetryDelay(9, one).inWholeMilliseconds)
    }

    @Test
    fun `repair retry ceiling - reports once through errors when the backoff reaches 30 s, and keeps retrying`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
        val socket = rig.socket
        push(socket, "c1", 6)
        refuse(socket, socket.syncs().single(), ImErrorCode.InternalError)

        fun ceilingReports() = rig.errors.filter { it.message!!.contains("still failing") }
        // Retries 1..5 fail (bases 1, 2, 4, 8, 16 s); arming the 6th reaches the 30 s base.
        for (attempt in 1..5) {
            assertEquals(1, rig.client.pendingRepairRetries)
            assertEquals(0, ceilingReports().size, "nothing reported before the ceiling (attempt $attempt)")
            advanceTimeBy(Backoff.repairRetryDelay(attempt, ZeroRandom()))
            runCurrent()
            assertEquals(attempt + 1, socket.syncs().size)
            refuse(socket, socket.syncs()[attempt], ImErrorCode.RateLimited)
        }
        assertEquals(1, rig.client.pendingRepairRetries)
        assertEquals(1, ceilingReports().size)
        assertEquals(ImErrorCode.RateLimited, ceilingReports()[0].code, "carries the last failure's code")

        // The wait at the ceiling is 30 s − 20 % with the jitter pinned at 0.
        advanceTimeBy(23_999.milliseconds)
        runCurrent()
        assertEquals(6, socket.syncs().size)
        advanceTimeBy(1.milliseconds)
        runCurrent()
        assertEquals(7, socket.syncs().size)

        // Two more failures at the ceiling: no further report, and it keeps retrying.
        refuse(socket, socket.syncs()[6], ImErrorCode.InternalError)
        advanceTimeBy(24.seconds)
        runCurrent()
        refuse(socket, socket.syncs()[7], ImErrorCode.InternalError)
        assertEquals(1, rig.client.pendingRepairRetries)
        assertEquals(1, ceilingReports().size, "once per retry, not every 30 s")
    }

    // ------------------------------------------------------------------ adversarial probes (C, D)

    /*
     * For each, a timing that would lose a message for good, or hand the same message over twice in
     * one process where the contract does not allow it (a seq *above* a hole may come twice —
     * §5.2(2); the hole itself, never).
     * C、D 及其组合的对抗探针。
     */

    @Test
    fun `C across pages - a failure on page 1 holds the cursor even when page 2 settles, and the next run lists it again`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L, "c2" to 5L), conversationCursor = T))
        val rig = rig(store = store, listing = null)
        var socket = rig.socket
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 12, updatedAt = T + 30)), gaps = mapOf("c1" to 11L), hasMore = true, nextCursor = "p2")
        refuse(socket, socket.syncFor("c1").single(), ImErrorCode.Timeout)
        assertEquals(2, socket.requestsTo("conn.sync").size)
        answerConnSync(socket, listOf(conversationJson("c2", maxSeq = 7, updatedAt = T + 20)), gaps = mapOf("c2" to 6L))
        answerSync(socket, socket.syncFor("c2").single(), 6, 7)
        assertEquals(2, rig.received.size)
        assertEquals(T, rig.client.conversationCursor, "page 1 did not settle")

        // c1 goes quiet. The next run still carries T, so the server lists c1 and it is repaired.
        socket = reconnect(rig)
        assertEquals(T, socket.requestsTo("conn.sync")[0].bodyLong("conversationCursor"))
        answerConnSync(
            socket,
            listOf(conversationJson("c1", maxSeq = 12, updatedAt = T + 30), conversationJson("c2", maxSeq = 7, updatedAt = T + 20)),
            gaps = mapOf("c1" to 11L),
        )
        answerSync(socket, socket.syncs().single(), 11, 12)
        assertEquals(T + 30, rig.client.conversationCursor)
        assertEquals(listOf("c2:6", "c2:7", "c1:11", "c1:12"), rig.received.map { "${it.conversationId}:${it.seq}" })
    }

    @Test
    fun `C + 1201 - a held repair is taken over by the first run after re-enabling, nothing skipped`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L), conversationCursor = T)), listing = null)
        var socket = rig.socket
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 15, updatedAt = T + 5)), gaps = mapOf("c1" to 11L))
        refuse(socket, socket.syncs().single(), ImErrorCode.AppDisabled)

        // A live message lands while the app is disabled for repairs: its live gap repair times out
        // (refused here with 1004 — TypeScript's unanswered request times out after 300 ms), it is
        // handed over, but the mark stays at 10 — the commit of 16 is held, and the next run starts
        // from 11.
        push(socket, "c1", 16)
        refuse(socket, socket.syncs()[1], ImErrorCode.Timeout)
        assertEquals(1, rig.received.size)
        rig.client.commit("c1", 16)
        assertEquals(10L, rig.client.committedSeq("c1"))

        socket = reconnect(rig)
        assertEquals(mapOf("c1" to 10L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"))
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 16, updatedAt = T + 6)), gaps = mapOf("c1" to 11L))
        val repair = socket.syncs().single()
        assertEquals(11L, repair.bodyLong("fromSeq"))
        answerSync(socket, repair, 11, 16)
        assertEquals(16L, rig.client.committedSeq("c1"))
        assertEquals(emptyList(), rig.reloads)
        for (seq in 11L..15L) assertEquals(1, count(rig.seqs, seq), "seq $seq exactly once")
    }

    @Test
    fun `D - a retry armed on a socket that dies never fires on the next one - the hole is handed over once`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
        var socket = rig.socket
        push(socket, "c1", 8)
        refuse(socket, socket.syncs().single(), ImErrorCode.InternalError)
        assertEquals(1, rig.client.pendingRepairRetries)

        socket = reconnect(rig)
        assertEquals(0, rig.client.pendingRepairRetries)
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 8, updatedAt = T)), gaps = mapOf("c1" to 4L))
        answerSync(socket, socket.syncs().single(), 4, 8)
        assertEquals(6, rig.received.size)

        advanceTimeBy(120.seconds)
        runCurrent()
        assertEquals(1, socket.syncs().size, "no stale retry on the new socket")
        for (seq in 4L..7L) assertEquals(1, count(rig.seqs, seq), "hole seq $seq exactly once")
    }

    @Test
    fun `D - a retry whose own request dies with the socket is not re-armed on the next one`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
        val socket = rig.socket
        push(socket, "c1", 8)
        refuse(socket, socket.syncs().single(), ImErrorCode.InternalError)
        advanceTimeBy(1.seconds)
        runCurrent()
        assertEquals(2, socket.syncs().size)

        // The retry's request is in flight; the socket dies (pending requests fail with 1004 — retryable).
        val next = reconnect(rig)
        assertEquals(0, rig.client.pendingRepairRetries, "not re-armed for a socket that is gone")
        answerConnSync(next, emptyList())
        advanceTimeBy(120.seconds)
        runCurrent()
        assertTrue(next.syncs().isEmpty())
    }

    @Test
    fun `D - two failed live repairs in one conversation fold into one retry, each hole seq once`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 4L))))
        val socket = rig.socket

        push(socket, "c1", 8)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        assertEquals(1, rig.received.size)
        push(socket, "c1", 12)
        assertEquals(9L, socket.syncs()[1].bodyLong("fromSeq"))
        refuse(socket, socket.syncs()[1], ImErrorCode.RateLimited)
        assertEquals(2, rig.received.size)
        assertEquals(1, rig.client.pendingRepairRetries, "one retry per conversation")

        // E: the application commits 12 while both holes are open — held.
        rig.client.commit("c1", 12)
        assertEquals(4L, rig.client.committedSeq("c1"))

        advanceTimeBy(1.seconds)
        runCurrent()
        val retry = socket.syncs()[2]
        assertEquals(5L, retry.bodyLong("fromSeq"))
        assertEquals(12L, retry.bodyLong("toSeq"))
        answerSync(socket, retry, 5, 12)
        assertEquals(12L, rig.client.committedSeq("c1"))
        assertEquals(0, rig.client.pendingRepairRetries)
        for (seq in listOf(5L, 6L, 7L, 9L, 10L, 11L)) assertEquals(1, count(rig.seqs, seq), "hole seq $seq exactly once")
        assertTrue(count(rig.seqs, 8) <= 2 && count(rig.seqs, 12) <= 2)
    }

    @Test
    fun `D backs off - a retry that fails again waits twice as long, and a later success lands the held commit (D + E)`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L)))
        val rig = rig(store = store)
        val socket = rig.socket
        push(socket, "c1", 6)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        assertEquals(1, rig.received.size)
        rig.client.commit("c1", 6)

        advanceTimeBy(1.seconds)
        runCurrent()
        refuse(socket, socket.syncs()[1], ImErrorCode.Timeout)
        assertEquals(1, rig.client.pendingRepairRetries)

        // Second retry: 2 s − 20 % with the jitter pinned at 0.
        advanceTimeBy(1_599.milliseconds)
        runCurrent()
        assertEquals(2, socket.syncs().size)
        advanceTimeBy(1.milliseconds)
        runCurrent()
        answerSync(socket, socket.syncs()[2], 4, 6)
        assertEquals(6L, rig.client.committedSeq("c1"))
        assertEquals(6L, rig.flushed(store).convSeqs["c1"])
    }

    @Test
    fun `D - a terminal refusal of the retry settles it like oversized and stops retrying`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
        val socket = rig.socket
        push(socket, "c1", 8)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        advanceTimeBy(1.seconds)
        runCurrent()
        refuse(socket, socket.syncs()[1], ImErrorCode.NotGroupMember)
        assertEquals(listOf("c1"), rig.reloads)
        assertEquals(8L, rig.client.committedSeq("c1"), "both cursors at the retry's toSeq")
        assertEquals(0, rig.client.pendingRepairRetries)
        advanceTimeBy(120.seconds)
        runCurrent()
        assertEquals(2, socket.syncs().size)
    }

    @Test
    fun `D + paging - a retry after a failure on page 2 of a repair continues from the mark, page 1 not handed over again`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L))), listing = null)
        val socket = rig.socket
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 30, updatedAt = T)), gaps = mapOf("c1" to 11L))
        answerSync(socket, socket.syncs()[0], 11, 15, hasMore = true, maxSeq = 30)
        refuse(socket, socket.syncs()[1], ImErrorCode.InternalError)
        assertEquals(1, rig.client.pendingRepairRetries)

        advanceTimeBy(1.seconds)
        runCurrent()
        val retry = socket.syncs()[2]
        assertEquals(16L, retry.bodyLong("fromSeq"))
        assertEquals(30L, retry.bodyLong("toSeq"))
        answerSync(socket, retry, 16, 30)
        assertEquals((11L..30L).toList(), rig.seqs)
    }

    @Test
    fun `D + B - a first-sight conversation whose later gap repair fails is retried from its adoption point`() = runTest {
        val rig = rig()
        val socket = rig.socket
        push(socket, "c9", 301)
        assertEquals(300L, rig.client.committedSeq("c9"))
        push(socket, "c9", 304)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        assertEquals(2, rig.received.size)
        advanceTimeBy(1.seconds)
        runCurrent()
        val retry = socket.syncs()[1]
        assertEquals(302L, retry.bodyLong("fromSeq"))
        assertEquals(304L, retry.bodyLong("toSeq"))
        answerSync(socket, retry, 302, 304)
        assertEquals(listOf(301L, 304L, 302L, 303L, 304L), rig.seqs)
    }

    @Test
    fun `D - close() and logout() leave no retry timer behind`() = runTest {
        for (leave in listOf("close", "logout")) {
            val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
            val socket = rig.socket
            push(socket, "c1", 8)
            refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
            assertEquals(1, rig.client.pendingRepairRetries)
            if (leave == "close") rig.client.close() else rig.client.logout()
            assertEquals(0, rig.client.pendingRepairRetries, "$leave: timer cleared")
            advanceTimeBy(120.seconds)
            runCurrent()
            assertEquals(1, socket.syncs().size, "$leave: nothing fired afterwards")
        }
    }

    @Test
    fun `D on the default jitter source - the retry fires between 0,8 s and 1,2 s`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 3L))))
        rig.client.repairRandom = Random.Default
        val socket = rig.socket
        push(socket, "c1", 6)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        advanceTimeBy(799.milliseconds)
        runCurrent()
        assertEquals(1, socket.syncs().size)
        advanceTimeBy(401.milliseconds)
        runCurrent()
        assertEquals(2, socket.syncs().size)
        answerSync(socket, socket.syncs()[1], 4, 6)
        assertEquals(4, rig.received.size)
    }

    // ------------------------------------------------------------------ P1–P8

    @Test
    fun `P1 commitBeforeConnectForUnrecordedConversationIsKept`() = runTest {
        val rig = rig(listing = null, connect = false)

        // The app re-derives its cursor from its own database before connecting; the SDK has no record.
        rig.client.commit("c1", 50)
        openClient(rig.client, rig.gateway)
        val socket = rig.socket
        assertEquals(mapOf("c1" to 50L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"), "the commit is the position")
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 80, updatedAt = T)), gaps = mapOf("c1" to 51L))

        val repair = socket.syncs().single()
        assertEquals(51L, repair.bodyLong("fromSeq"), "repaired from above the commit, not adopted at maxSeq")
        assertEquals(80L, repair.bodyLong("toSeq"))
        answerSync(socket, repair, 51, 80)
        assertEquals((51L..80L).toList(), rig.seqs)
        assertEquals(50L, rig.client.committedSeq("c1"), "nothing adopted over it")
    }

    @Test
    fun `P2 ownSendHoleRetriedOnSameConnection`() = runTest {
        val k = 20L
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to k))))
        val socket = rig.socket
        sendAcknowledgedAt(rig, "c1", k + 3)
        rig.client.commit("c1", k + 3)
        refuse(socket, socket.syncs().single(), ImErrorCode.ServiceUnavailable)
        assertEquals(k + 3, rig.client.deliveredSeq("c1"))
        assertEquals(k, rig.client.committedSeq("c1"), "the commit is held over the hole")
        push(socket, "c1", k + 4)
        assertEquals(1, rig.received.size)

        advanceTimeBy(1.seconds)
        runCurrent()
        val retry = socket.syncs()[1]
        assertEquals(k + 1, retry.bodyLong("fromSeq"))
        assertEquals(k + 4, retry.bodyLong("toSeq"), "max(deliveredSeq, toSeq of the failed repair)")
        answerSync(socket, retry, k + 1, k + 4)
        assertEquals(k + 3, rig.client.committedSeq("c1"))
        assertEquals(1, count(rig.seqs, k + 1))
        assertEquals(1, count(rig.seqs, k + 2))
        assertEquals(1, rig.gateway.sockets.size, "no reconnect")
        assertEquals(0, rig.client.pendingRepairRetries)
    }

    @Test
    fun `P3 terminalRetryLandsHeldCommitAboveFailedToSeq`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 4L))))
        val socket = rig.socket
        push(socket, "c1", 8)
        refuse(socket, socket.syncs()[0], ImErrorCode.Timeout)
        assertEquals(1, rig.received.size)
        push(socket, "c1", 9)
        push(socket, "c1", 10)
        assertEquals(3, rig.received.size)
        rig.client.commit("c1", 10)
        assertEquals(4L, rig.client.committedSeq("c1"))

        advanceTimeBy(1.seconds)
        runCurrent()
        val retry = socket.syncs()[1]
        assertEquals(10L, retry.bodyLong("toSeq"), "the retry reaches deliveredSeq, above the failed toSeq of 7")
        refuse(socket, retry, ImErrorCode.NotGroupMember)
        assertEquals(listOf("c1"), rig.reloads)
        assertEquals(10L, rig.client.committedSeq("c1"), "the held commit lands")
        assertEquals(0, rig.client.pendingRepairRetries)
    }

    @Test
    fun `P4 reconnectDuringResumeRepair`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L, "c2" to 20L), conversationCursor = T))
        val rig = rig(store = store, listing = null)
        var socket = rig.socket
        val listing = listOf(conversationJson("c1", maxSeq = 15, updatedAt = T + 1), conversationJson("c2", maxSeq = 25, updatedAt = T + 2))
        answerConnSync(socket, listing, gaps = mapOf("c1" to 11L, "c2" to 21L))
        assertTrue(socket.syncFor("c1").isNotEmpty())

        // The repairs are in flight; the socket drops.
        socket = reconnect(rig)
        answerConnSync(socket, listing, gaps = mapOf("c1" to 11L, "c2" to 21L))
        for (request in socket.syncs()) {
            answerSync(socket, request, request.bodyLong("fromSeq"), request.bodyLong("toSeq"))
        }
        assertEquals(T + 2, rig.client.conversationCursor)
        advanceTimeBy(120.seconds)
        runCurrent()
        val c1 = rig.received.filter { it.conversationId == "c1" }.map { it.seq }
        val c2 = rig.received.filter { it.conversationId == "c2" }.map { it.seq }
        for (seq in 11L..15L) assertEquals(1, count(c1, seq), "c1 $seq exactly once")
        for (seq in 21L..25L) assertEquals(1, count(c2, seq), "c2 $seq exactly once")
        assertEquals(0, rig.client.pendingRepairRetries)
    }

    @Test
    fun `P5 oversizedLiveJumpWhileRetryArmed`() = runTest {
        val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 4L))))
        val socket = rig.socket
        push(socket, "c1", 8)
        refuse(socket, socket.syncs()[0], ImErrorCode.InternalError)
        assertEquals(1, rig.received.size)
        rig.client.commit("c1", 8)
        assertEquals(1, rig.client.pendingRepairRetries)

        push(socket, "c1", 700) // gap [9, 699] is over 500
        assertEquals(2, rig.received.size)
        assertEquals(listOf("c1"), rig.reloads)
        assertEquals(699L, rig.client.committedSeq("c1"), "skipped to the far end; the held commit is covered")

        advanceTimeBy(120.seconds)
        runCurrent()
        assertEquals(1, socket.syncs().size, "the retry found nothing owed")
        assertEquals(0, rig.client.pendingRepairRetries)
    }

    @Test
    fun `P6 repairRefusedWithAppSuspendedIsHeld`() = runTest {
        for (code in listOf(2101, 2102)) {
            val rig = rig(store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L), conversationCursor = T)), listing = null)
            var socket = rig.socket
            val listing = listOf(conversationJson("c1", maxSeq = 15, updatedAt = T + 1))
            answerConnSync(socket, listing, gaps = mapOf("c1" to 11L))
            refuse(socket, socket.syncs().single(), code)
            rig.client.flushCursors()
            runCurrent()
            assertEquals(emptyList(), rig.reloads, "$code: no reload")
            assertEquals(10L, rig.client.committedSeq("c1"), "$code: not stepped over")
            assertEquals(T, rig.client.conversationCursor, "$code: conversationCursor held")
            assertEquals(0, rig.client.pendingRepairRetries, "$code: not retried on this connection")

            // The application comes back: the next run repairs.
            socket = reconnect(rig)
            answerConnSync(socket, listing, gaps = mapOf("c1" to 11L))
            val repair = socket.syncs().single()
            assertEquals(11L, repair.bodyLong("fromSeq"))
            answerSync(socket, repair, 11, 15)
            assertEquals(5, rig.received.size)
            rig.client.close()
        }
    }

    @Test
    fun `P7 allHiddenPageWithHasMoreContinues`() = runTest {
        val rig = rig(
            store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 10L), conversationCursor = T)),
            maxAutoRepairSeq = 1000,
            listing = null,
        )
        val socket = rig.socket
        answerConnSync(socket, listOf(conversationJson("c1", maxSeq = 700, updatedAt = T + 1)), gaps = mapOf("c1" to 11L))
        val first = socket.syncs().single()
        assertEquals(500L, first.bodyLong("limit"))
        // 500 raw rows, 11..510, all hidden from this user; the server says hasMore.
        answerSyncEmpty(socket, first, hasMore = true, maxSeq = 700)

        val second = socket.syncs()[1]
        assertEquals(511L, second.bodyLong("fromSeq"), "continues right after the hidden page")
        assertEquals(700L, second.bodyLong("toSeq"))
        answerSync(socket, second, 511, 700)
        assertEquals(190, rig.received.size)
        assertEquals(T + 1, rig.client.conversationCursor)

        // The mark crossed the hidden stretch: a commit of 700 lands at once.
        rig.client.commit("c1", 700)
        assertEquals(700L, rig.client.committedSeq("c1"))
    }

    @Test
    fun `P8 failedAdoptionWriteIsRetried`() = runTest {
        val store = object : ImCursorStore {
            val saves = mutableListOf<ImCursorSnapshot>()
            var failed = false
            override fun load(): ImCursorSnapshot = ImCursorSnapshot()
            override fun save(snapshot: ImCursorSnapshot) {
                if (!failed && "c1" in snapshot.convSeqs) {
                    failed = true
                    throw java.io.IOException("transient")
                }
                saves += snapshot
            }
        }
        val rig = rig(store = store, flushInterval = 20.milliseconds)
        push(rig.socket, "c1", 301)
        assertEquals(1, rig.received.size)
        assertTrue(rig.errors.any { it.message!!.contains("cursor store save failed") }, "the failure is surfaced")
        assertFalse(store.saves.any { it.convSeqs["c1"] == 300L })

        // Nothing else writes (no commit, no reconnect) — the adoption entry still reaches the store.
        advanceTimeBy(3.seconds)
        runCurrent()
        assertTrue(store.saves.any { it.convSeqs["c1"] == 300L })
        assertFalse(rig.client.cursorWriteTimerPending, "and the retry stops once a write succeeds")
    }

    // ------------------------------------------------------------------ P9, P10

    @Test
    fun `P9 commitBeforeLoadDoesNotClobberStore`() = runTest {
        val store = EventStore(ImCursorSnapshot(convSeqs = mapOf("c2" to 10L)))
        val rig = rig(store = store, listing = null, connect = false)

        // Before connect() the app re-derives c1 from its database. In Kotlin `commit` reads the
        // store first (it suspends on the load), so the first thing the store sees is a load.
        rig.client.commit("c1", 50)
        runCurrent()
        assertEquals("load", store.events.first(), "nothing is written before the snapshot has been read")

        openClient(rig.client, rig.gateway)
        val socket = rig.socket
        assertEquals(mapOf("c1" to 50L, "c2" to 10L), socket.requestsTo("conn.sync")[0].bodySeqMap("convSeqs"), "merged, then reported")
        assertTrue(store.saves.isNotEmpty(), "the merged state was written")
        assertTrue(store.saves.all { it.convSeqs["c2"] == 10L }, "c2 never left the store")
        assertEquals(50L, store.load().convSeqs["c1"])
    }

    @Test
    fun `P10 disposedClientStopsWriteRetries`() = runTest {
        val store = SharedStore()
        val a = rig(store = store, flushInterval = 50.milliseconds)
        push(a.socket, "c1", 301)
        push(a.socket, "c1", 302)
        assertEquals(2, a.received.size)
        assertEquals(300L, store.load().convSeqs["c1"], "first sight adopted and flushed")

        // 302 is committed but still inside the debounce; the write close() makes fails.
        a.client.commit("c1", 302)
        store.failNext = true
        a.client.close()
        runCurrent()
        assertEquals(1, a.errors.count { it.message!!.contains("cursor store save failed") })

        // A new client on the same store (a re-login) sees c9 for the first time and adopts it.
        val b = rig(store = store)
        push(b.socket, "c9", 100)
        assertEquals(1, b.received.size)
        assertEquals(mapOf("c1" to 300L, "c9" to 99L), store.load().convSeqs)

        // Long past the closed client's retry delay: it must not have written its own old snapshot.
        advanceTimeBy(120.seconds)
        runCurrent()
        assertFalse(store.saves.any { it.convSeqs["c1"] == 302L }, "the closed client wrote nothing after its failed flush")
        assertEquals(mapOf("c1" to 300L, "c9" to 99L), store.load().convSeqs, "c9's adoption entry survives")
        assertEquals(1, a.errors.count { it.message!!.contains("cursor store save failed") }, "the one flush was attempted and reported")
    }

    // ------------------------------------------------------------------ Kotlin's own load race

    @Test
    fun `N1 - a live first sight that arrives while the store is still being read waits for the load`() = runTest {
        // The Kotlin form of N1: `connect()` does not read the store, the resume does — on another
        // dispatcher. A message pushed in that window must not adopt (and flush a one-entry snapshot
        // over the store, or be wiped by the load); every inbox command waits for the load.
        val store = EventStore(ImCursorSnapshot(convSeqs = mapOf("c2" to 10L)))
        val gate = GateDispatcher(StandardTestDispatcher(testScheduler))
        val gateway = FakeGateway()
        gateway.onRequest = { request -> if (request.target == "conn.sync") resumePage(request) else null }
        val client = ImClient(
            options = testOptions(),
            cursorStore = store,
            socketFactory = gateway,
            parentContext = backgroundScope.coroutineContext,
            cursorStoreContext = gate,
        )
        val received = collectMessages(client)
        openClient(client, gateway)
        assertTrue(store.events.isEmpty(), "the load is still held")

        push(gateway.latest, "c1", 301)
        assertTrue(received.isEmpty(), "nothing handed over before the snapshot has been read")
        assertTrue(store.saves.isEmpty())

        gate.release()
        runCurrent()
        assertEquals("load", store.events.first())
        assertEquals(listOf(301L), received.map { it.seq })
        assertTrue(store.saves.all { it.convSeqs["c2"] == 10L }, "c2 never left the store")
        assertEquals(mapOf("c1" to 300L, "c2" to 10L), store.load().convSeqs)
    }

    /** Records loads and saves in order; `load` returns the last save. */
    private class EventStore(initial: ImCursorSnapshot) : ImCursorStore {
        val events = mutableListOf<String>()
        val saves = mutableListOf<ImCursorSnapshot>()
        private var current = initial
        override fun load(): ImCursorSnapshot {
            events += "load"
            return current
        }

        override fun save(snapshot: ImCursorSnapshot) {
            events += "save"
            saves += snapshot
            current = snapshot
        }
    }

    /** Holds every dispatch until [release]: a store whose `load` takes a while, in virtual time. */
    private class GateDispatcher(private val inner: CoroutineDispatcher) : CoroutineDispatcher() {
        private val held = mutableListOf<Runnable>()
        private var open = false

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            if (open) inner.dispatch(context, block) else held += block
        }

        fun release() {
            open = true
            held.forEach { inner.dispatch(EmptyCoroutineContext, it) }
            held.clear()
        }
    }

    @Suppress("unused")
    private fun TestScope.unused() = Unit
}
