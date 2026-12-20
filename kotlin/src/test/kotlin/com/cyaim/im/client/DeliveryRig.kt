@file:OptIn(ExperimentalCoroutinesApi::class)

package com.cyaim.im.client

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.random.Random
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/**
 * The harness the CONTRACT.md §10 K1–K11 / P1–P10 cases share — the Kotlin counterpart of
 * TypeScript's `openClient` / `ManualTimers` (`typescript/test/doubles.ts`). The test answers every
 * `msg.sync` itself; virtual time (the coroutines test scheduler) stands in for the fake clock, and
 * the retry's jitter is pinned with [ZeroRandom] so a delay is exact: 0.8 × the base.
 *
 * 契约 §10 K/P 用例共用的装置：msg.sync 一律由用例自己答；虚拟时间代替假时钟，抖动钉在 0（延迟 = 基数 × 0.8）。
 */
internal class Rig(
    val gateway: FakeGateway,
    val client: ImClient,
    val received: MutableList<ImMessage>,
    val reloads: MutableList<String>,
    val errors: MutableList<ImException>,
) {
    val socket: FakeSocket get() = gateway.latest
    val seqs: List<Long> get() = received.map { it.seq }

    /** The test's own conn.sync answers, after the first one [rig] may have given. */
    var answeredFirstConnSync = false
}

/** `nextDouble()` is 0, so a repair retry waits exactly `0.8 ×` its base. */
internal class ZeroRandom : Random() {
    override fun nextBits(bitCount: Int): Int = 0
}

internal const val T: Long = 1_767_225_600_000

/**
 * A client on its own gateway, collecting messages, reloads and errors, and — when [connect] —
 * connected, with the first `conn.sync` answered by [listing] (or left for the test when null).
 */
internal fun TestScope.rig(
    store: ImCursorStore = RecordingCursorStore(),
    maxAutoRepairSeq: Long = 500,
    flushInterval: Duration = Duration.ZERO,
    listing: ((JsonObject) -> JsonObject)? = { resumePage(it) },
    connect: Boolean = true,
): Rig {
    val gateway = FakeGateway()
    val client = newClient(
        gateway,
        store = store,
        options = testOptions(maxAutoRepairSeq = maxAutoRepairSeq).copy(cursorFlushInterval = flushInterval),
    )
    client.repairRandom = ZeroRandom()
    val received = mutableListOf<ImMessage>()
    val reloads = mutableListOf<String>()
    val errors = mutableListOf<ImException>()
    backgroundScope.launch { client.messages.collect { received += it } }
    backgroundScope.launch { client.conversationNeedsReload.collect { reloads += it } }
    backgroundScope.launch { client.errors.collect { errors += it } }
    runCurrent()
    val rig = Rig(gateway, client, received, reloads, errors)
    gateway.onRequest = { request ->
        when {
            request.target == "conn.sync" && !rig.answeredFirstConnSync && listing != null -> {
                rig.answeredFirstConnSync = true
                listing(request)
            }
            // A live server answers its heartbeat; an unanswered one would end the socket after
            // 30 s of virtual time and take every same-connection retry with it.
            request.target == "conn.heartbeat" ->
                replyTo(request, buildJsonObject { put("serverTime", 1L); put("intervalSeconds", 30) })
            else -> null
        }
    }
    if (connect) openClient(client, gateway)
    return rig
}

/** Drops the socket and opens the next one; its `conn.sync` is out and unanswered. */
internal fun TestScope.reconnect(rig: Rig): FakeSocket {
    val count = rig.gateway.sockets.size
    rig.gateway.latest.networkFailure()
    runCurrent()
    advanceTimeBy(2.seconds)
    runCurrent()
    kotlin.test.assertEquals(count + 1, rig.gateway.sockets.size, "the client reopened")
    rig.gateway.latest.opened()
    runCurrent()
    return rig.gateway.latest
}

internal fun FakeSocket.syncs(): List<JsonObject> = requestsTo("msg.sync")

/** Answers [request] (a `conn.sync`) with one page. */
internal fun TestScope.answerConnSync(
    socket: FakeSocket,
    conversations: List<JsonObject>,
    gaps: Map<String, Long> = emptyMap(),
    hasMore: Boolean = false,
    nextCursor: String? = null,
    request: JsonObject = socket.requestsTo("conn.sync").last(),
) {
    socket.deliver(resumePage(request, conversations, gaps, hasMore, nextCursor))
    runCurrent()
}

/** Answers a `msg.sync` with the seqs `[from, to]`. */
internal fun TestScope.answerSync(
    socket: FakeSocket,
    request: JsonObject,
    from: Long,
    to: Long,
    hasMore: Boolean = false,
    maxSeq: Long = to,
) {
    socket.deliver(syncPage(request, request.bodyString("conversationId"), (from..to).toList(), hasMore, maxSeq))
    runCurrent()
}

/** Answers a `msg.sync` with nothing — every row hidden — and `hasMore`. */
internal fun TestScope.answerSyncEmpty(socket: FakeSocket, request: JsonObject, hasMore: Boolean, maxSeq: Long) {
    socket.deliver(syncPage(request, request.bodyString("conversationId"), emptyList(), hasMore, maxSeq))
    runCurrent()
}

/** Refuses a request with a business code. */
internal fun TestScope.refuse(socket: FakeSocket, request: JsonObject, code: Int) {
    socket.deliver(replyTo(request, JsonObject(emptyMap()), code = code))
    runCurrent()
}

internal fun TestScope.push(socket: FakeSocket, conversationId: String, seq: Long) {
    socket.push(PushTarget.Message, messageJson(conversationId, seq))
    runCurrent()
}

/** Sends a message and answers it with [seq] in [conversationId]; returns once `send` returned. */
internal fun TestScope.sendAcknowledgedAt(rig: Rig, conversationId: String, seq: Long) {
    var done = false
    backgroundScope.launch {
        rig.client.msg.send(SendRequest(target = SendTarget.Conversation(conversationId), content = textContent("hi")))
        done = true
    }
    runCurrent()
    val request = rig.socket.requestsTo("msg.send").last()
    rig.socket.deliver(
        replyTo(
            request,
            buildJsonObject {
                put("messageId", 9_000_000 + seq)
                put("seq", seq)
                put("conversationId", conversationId)
                put("clientMsgId", request.bodyString("clientMsgId"))
                put("createTime", 1)
            },
        ),
    )
    runCurrent()
    kotlin.test.assertTrue(done, "send returned")
}

internal fun count(seqs: List<Long>, seq: Long): Int = seqs.count { it == seq }

/**
 * A store shared the way a real one is: [load] returns what was last saved, and one save can be made
 * to fail. Two clients on it in one process are what a re-login or a rebuilt client looks like.
 */
internal class SharedStore(initial: ImCursorSnapshot = ImCursorSnapshot()) : ImCursorStore {
    val saves = mutableListOf<ImCursorSnapshot>()

    @Volatile
    var failNext = false

    @Volatile
    private var current: ImCursorSnapshot = initial

    override fun load(): ImCursorSnapshot = current

    override fun save(snapshot: ImCursorSnapshot) {
        if (failNext) {
            failNext = false
            throw java.io.IOException("disk busy")
        }
        current = snapshot
        saves += snapshot
    }
}
