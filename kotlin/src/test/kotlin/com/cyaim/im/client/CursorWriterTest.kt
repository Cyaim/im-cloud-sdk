@file:OptIn(ExperimentalCoroutinesApi::class)

package com.cyaim.im.client

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/**
 * The cursor writer's own timing (CONTRACT.md §5.5, §10 P8 / P10), in the shapes the S3 review
 * found broken in the Kotlin port and absent from the TypeScript reference:
 *
 * - a write made by a timer (the debounce, or a retry) that fails is retried again — not just once;
 * - `close()` writes every change made before it, even one whose flush was still waiting for an
 *   in-flight write, and never writes beside that write;
 * - the [ImClient.errors] flow never holds up delivery, and one stuck collector does not make the
 *   others miss errors.
 *
 * 游标写的时序：定时器自己做的写失败照样继续重试；close 写出之前的每一处改动且不与在途写并发；errors 流不挡投递、卡住的收集者不连累别人。
 */
class CursorWriterTest {

    /** Fails the first [failures] saves that carry `c1`; records the rest. */
    private class FlakyStore(var failures: Int) : ImCursorStore {
        val saves = mutableListOf<ImCursorSnapshot>()
        override fun load(): ImCursorSnapshot = ImCursorSnapshot()
        override fun save(snapshot: ImCursorSnapshot) {
            if (failures > 0 && "c1" in snapshot.convSeqs) {
                failures--
                throw java.io.IOException("transient")
            }
            saves += snapshot
        }
    }

    private fun Rig.saveFailures() = errors.count { it.message!!.contains("cursor store save failed") }

    // ------------------------------------------------------------------ R1: timer-driven writes retry

    @Test
    fun `P8 an adoption write that fails twice in a row - the second failure on the retry timer - still lands`() = runTest {
        val store = FlakyStore(failures = 2)
        val rig = rig(store = store, flushInterval = 20.milliseconds)

        push(rig.socket, "c1", 301)
        assertEquals(listOf(301L), rig.seqs)
        assertEquals(1, rig.saveFailures(), "the adoption's own write failed")

        // The first retry (20 ms, made by the retry timer itself) fails too; the next one, 40 ms
        // after it, must still be scheduled — and land.
        advanceTimeBy(30.milliseconds)
        runCurrent()
        assertEquals(2, rig.saveFailures(), "the retry timer's own write failed")
        assertTrue(rig.client.cursorWriteTimerPending, "and it scheduled the next retry")

        advanceTimeBy(120.seconds)
        runCurrent()
        assertTrue(store.saves.any { it.convSeqs["c1"] == 300L }, "the adoption entry reached the store")
        assertEquals(2, rig.saveFailures())
        assertFalse(rig.client.cursorWriteTimerPending, "the retry stops once a write succeeds")
        rig.client.close()
    }

    @Test
    fun `P8 with the debounce off - retries after 1 s, then 2 s, until the adoption lands`() = runTest {
        val store = FlakyStore(failures = 2)
        val rig = rig(store = store)

        push(rig.socket, "c1", 301)
        assertEquals(1, rig.saveFailures())

        advanceTimeBy(1_100.milliseconds)
        runCurrent()
        assertEquals(2, rig.saveFailures(), "the 1 s retry ran and failed")
        assertTrue(rig.client.cursorWriteTimerPending, "the failed retry scheduled another")
        assertFalse(store.saves.any { it.convSeqs["c1"] == 300L })

        // Doubling: the next try is 2 s after the failed one, not 1 s.
        advanceTimeBy(1_500.milliseconds)
        runCurrent()
        assertFalse(store.saves.any { it.convSeqs["c1"] == 300L }, "not before the doubled delay")
        advanceTimeBy(600.milliseconds)
        runCurrent()
        assertTrue(store.saves.any { it.convSeqs["c1"] == 300L }, "the adoption entry reached the store")
        assertFalse(rig.client.cursorWriteTimerPending)
        rig.client.close()
    }

    @Test
    fun `P8 a debounced commit whose write fails is retried`() = runTest {
        val store = SharedStore(ImCursorSnapshot(convSeqs = mapOf("c1" to 5L)))
        val rig = rig(store = store, flushInterval = 50.milliseconds)
        push(rig.socket, "c1", 6)
        assertEquals(listOf(6L), rig.seqs)

        rig.client.commit("c1", 6)
        store.failNext = true
        advanceTimeBy(60.milliseconds)
        runCurrent()
        assertEquals(1, rig.saveFailures(), "the debounce timer's write failed")
        assertEquals(5L, store.load().convSeqs["c1"])

        advanceTimeBy(120.seconds)
        runCurrent()
        assertEquals(6L, store.load().convSeqs["c1"], "the commit reached the store without any other write")
        assertEquals(1, rig.saveFailures())
        assertFalse(rig.client.cursorWriteTimerPending)
        rig.client.close()
    }

    // ------------------------------------------------------------------ R2: close() writes everything

    /** Holds every dispatch while shut — a store context that is slow to get to a write. */
    private class Gate(private val inner: CoroutineDispatcher) : CoroutineDispatcher() {
        private val held = mutableListOf<Runnable>()
        private var open = true

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            if (open) inner.dispatch(context, block) else held += block
        }

        fun shut() {
            open = false
        }

        fun release() {
            open = true
            val all = held.toList()
            held.clear()
            all.forEach { inner.dispatch(EmptyCoroutineContext, it) }
        }
    }

    private fun TestScope.clientOn(
        store: ImCursorStore,
        storeContext: CoroutineContext,
        flush: Duration,
    ): Triple<ImClient, FakeGateway, MutableList<ImMessage>> {
        val gateway = FakeGateway()
        val client = ImClient(
            options = testOptions().copy(cursorFlushInterval = flush),
            cursorStore = store,
            socketFactory = gateway,
            parentContext = backgroundScope.coroutineContext,
            cursorStoreContext = storeContext,
        )
        client.repairRandom = ZeroRandom()
        val received = mutableListOf<ImMessage>()
        backgroundScope.launch { client.messages.collect { received += it } }
        runCurrent()
        gateway.onRequest = { r ->
            when (r.target) {
                "conn.sync" -> resumePage(r)
                "conn.heartbeat" -> replyTo(r, buildJsonObject { put("serverTime", 1L); put("intervalSeconds", 30) })
                else -> null
            }
        }
        openClient(client, gateway)
        return Triple(client, gateway, received)
    }

    @Test
    fun `KC close while a save is in flight and a first-sight adoption waits for it - close writes the adoption`() = runTest {
        val store = RecordingCursorStore(ImCursorSnapshot(convSeqs = mapOf("c0" to 5L)))
        val gate = Gate(StandardTestDispatcher(testScheduler))
        val (client, gateway, received) = clientOn(store, gate, flush = 50.milliseconds)

        push(gateway.latest, "c0", 6)
        client.commit("c0", 6)
        gate.shut()
        advanceTimeBy(60.milliseconds)
        runCurrent() // the debounce write of {c0:6} is in flight, held by the slow store context

        push(gateway.latest, "c1", 301) // first sight: adopted at 300, its flush waits for the lock
        assertEquals(listOf("c0:6"), received.map { "${it.conversationId}:${it.seq}" }, "301 waits for its adoption write")

        client.close()
        runCurrent()
        gate.release()
        runCurrent()

        assertEquals(mapOf("c0" to 6L, "c1" to 300L), store.held.convSeqs, "close() wrote the adoption made before it")

        // A cold start on that store repairs from 301: the message is not lost.
        val next = rig(store = RecordingCursorStore(store.held), listing = null)
        answerConnSync(next.socket, listOf(conversationJson("c1", maxSeq = 301, updatedAt = T)))
        val sync = next.socket.syncs().single()
        assertEquals(301L, sync.bodyLong("fromSeq"))
        answerSync(next.socket, sync, 301, 301)
        assertEquals(listOf(301L), next.seqs)
        next.client.close()
    }

    /** Store context on the test scheduler until [onThread], then on a real thread. */
    private class SwitchDispatcher(
        private val test: CoroutineDispatcher,
        private val thread: CoroutineDispatcher,
    ) : CoroutineDispatcher() {
        @Volatile
        var onThread = false

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            (if (onThread) thread else test).dispatch(context, block)
        }
    }

    /** One save can be made to block, on whatever thread it runs, until [release]. */
    private class BlockingStore(initial: ImCursorSnapshot) : ImCursorStore {
        val saves = CopyOnWriteArrayList<ImCursorSnapshot>()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)

        @Volatile
        var blockNext = false

        @Volatile
        var held: ImCursorSnapshot = initial

        override fun load(): ImCursorSnapshot = held

        override fun save(snapshot: ImCursorSnapshot) {
            if (blockNext) {
                blockNext = false
                entered.countDown()
                check(release.await(10, TimeUnit.SECONDS)) { "never released" }
            }
            held = snapshot
            saves += snapshot
        }
    }

    @Test
    fun `KC close while a save is already running - close's write lands after it, never beside it`() = runTest {
        val executor = Executors.newSingleThreadExecutor()
        try {
            val store = BlockingStore(ImCursorSnapshot(convSeqs = mapOf("c0" to 5L)))
            val switch = SwitchDispatcher(StandardTestDispatcher(testScheduler), executor.asCoroutineDispatcher())
            val (client, gateway, received) = clientOn(store, switch, flush = 50.milliseconds)

            push(gateway.latest, "c0", 6)
            client.commit("c0", 6)
            store.saves.clear() // whatever connecting wrote; from here on, only the two writes below count
            switch.onThread = true
            store.blockNext = true
            advanceTimeBy(60.milliseconds)
            runCurrent()
            assertTrue(store.entered.await(5, TimeUnit.SECONDS), "the debounce write of {c0:6} is running")

            push(gateway.latest, "c1", 301)
            assertEquals(listOf(6L), received.map { it.seq })

            client.close()
            assertTrue(store.saves.isEmpty(), "close() did not write beside the running save")
            store.release.countDown()

            // The running save lands {c0:6}; close()'s write must come after it and carry c1.
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (store.saves.size < 2 && System.nanoTime() < deadline) {
                runCurrent()
                Thread.sleep(5)
            }
            executor.submit {}.get(5, TimeUnit.SECONDS)
            runCurrent()

            assertEquals(2, store.saves.size, store.saves.joinToString { it.convSeqs.toString() })
            assertEquals(mapOf("c0" to 6L), store.saves[0].convSeqs)
            assertEquals(mapOf("c0" to 6L, "c1" to 300L), store.held.convSeqs, "the adoption is what the store ends with")
        } finally {
            executor.shutdownNow()
        }
    }

    // ------------------------------------------------------------------ errors never block delivery

    @Test
    fun `errors - a stuck collector neither blocks delivery nor makes another collector miss errors`() = runTest {
        val failing = object : ImCursorStore {
            override fun load(): ImCursorSnapshot = ImCursorSnapshot()
            override fun save(snapshot: ImCursorSnapshot): Unit = throw java.io.IOException("disk full")
        }
        val rig = rig(store = failing) // its own collector reads every error as it comes
        backgroundScope.launch { rig.client.errors.collect { awaitCancellation() } }
        runCurrent()
        val before = rig.errors.size

        for (i in 1..100) push(rig.socket, "s$i", 10)

        assertEquals(100, rig.received.size, "every first sight was handed over, failed write or not")
        assertEquals(100, rig.errors.size - before, "the reading collector saw every failure")
        rig.client.close()
    }
}
