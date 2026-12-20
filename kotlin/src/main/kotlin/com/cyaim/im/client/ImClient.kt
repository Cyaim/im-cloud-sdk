package com.cyaim.im.client

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineName
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.SendChannel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.random.Random

/**
 * The client applications actually use.
 *
 * Beyond wrapping the 107 typed endpoints — tiers T0–T3, and of T4 the nine `desk.*`, seven `room.*`, four `msg.stream*`, three schedule, three folder calls, `msg.translate` and the seven `keys.*` — this owns the one thing every correct IM
 * client must do and most hand-rolled ones do not: it keeps two cursors per conversation, notices
 * when an arriving message skips a number, and pulls the missing range before delivering.
 *
 * ### The two cursors, and why there are two
 *
 * - **`deliveredSeq`** — the highest seq handed to *you* in this process. Memory only.
 * - **`committedSeq`** — the highest seq you have told the SDK you have **durably stored**, via
 *   [commit]. Written through to the [ImCursorStore] and reported to `conn.sync`.
 *
 * One cursor is not enough, and the bug that proves it is a silent one. `conn.sync` only reports a
 * gap for a conversation the client mentioned in `convSeqs`; a conversation it did not mention
 * produces no gap entry at all, and the client then adopts the server's current `maxSeq`. Every
 * message that arrived while the app was closed is now behind the cursor, will never be requested
 * and will never arrive — no error, no log line, nothing later that corrects it. A client that
 * reports "the highest seq I received" has the same hole one restart wide, because a message that
 * reached a callback and not a database is exactly what a crash loses.
 *
 * So: you [commit] after your own write succeeds, the SDK reports committed seqs and nothing else,
 * and on every connect it resets delivered back down to `max(committed, what this process received
 * contiguously)` so the repaired messages actually reach you instead of being dropped as duplicates
 * by a cursor that was too far ahead — while what this process already handed you is not handed
 * over again merely because the socket reconnected. A cold start replays everything above what you
 * committed. **Delivery is at-least-once. Be idempotent on `messageId`.**
 *
 * 两个游标：delivered 是投递到应用的最高 seq（仅内存），committed 是应用声明已落库的最高 seq
 * （持久化，也是上报给 conn.sync 的那个）。只有一个游标必然出现静默丢消息：
 * conn.sync 只对客户端报告过的会话给出缺口，没报告的会话直接采纳服务端 maxSeq，中间全丢。
 *
 * ### Per-conversation serialisation
 *
 * Each conversation gets its own inbox coroutine. That is not decoration: a repair is a network
 * round trip, and running it inline would stall every other conversation behind one slow
 * `msg.sync`, while running it concurrently with the same conversation's next message would let
 * the two race to deliver. Per-conversation serialisation is exactly the granularity the `seq`
 * invariant is defined at, and it is also what holds later live messages behind an in-flight
 * repair.
 */
public class ImClient(
    private val options: ImOptions,
    /**
     * Where cold-start cursors live. **Required, with no default** — see [ImCursorStore] for the
     * data-loss bug that a default would reintroduce. `ImCursorStore.inMemory()` is the explicit
     * way to opt out.
     */
    private val cursorStore: ImCursorStore,
    socketFactory: ImSocketFactory = OkHttpSocketFactory(),
    /** Cancel this context (a `lifecycleScope`, a session scope) and the whole client stops. */
    parentContext: CoroutineContext = EmptyCoroutineContext,
    /**
     * Where [ImCursorStore.load] and [ImCursorStore.save] run. Blocking I/O is expected of a store,
     * and it must not happen on the coroutine that pumps messages.
     */
    private val cursorStoreContext: CoroutineContext = Dispatchers.IO,
) : AutoCloseable {

    /** The transport underneath. Public for endpoints the typed surface does not cover yet. */
    public val connection: ImConnection = ImConnection(options, socketFactory, parentContext)

    private val logger: ImLogger = options.logger

    /**
     * The SDK's own runtime log: written here, read when the server asks this device for it.
     *
     * Tees into both [ImOptions.logger] and [ImOptions.logStore] — they answer different questions.
     * The sink is for the developer watching Logcat right now; the store is for the support
     * engineer reading a bundle from a customer's handset a week later.
     * 两边都写：sink 给此刻盯着 Logcat 的开发者，store 给一周后读那份包的支持工程师。
     */
    private val log: ImLog = ImLog(options.logStore, options.logger)

    private val supervisor = SupervisorJob(parentContext[Job])
    private val scope = CoroutineScope(
        Dispatchers.Default + parentContext + supervisor + CoroutineName("im-client"),
    )

    // A held commit that lands because the mark caught up with it is written like any other commit.
    private val cursors: CursorBook = CursorBook(onCommitMoved = { writer.schedule() })
    private val inboxes = ConcurrentHashMap<String, Channel<InboxCommand>>()

    // DROP_OLDEST: `tryEmit` always succeeds and never suspends, so reporting a failure can never hold
    // up the delivery path that hit it; and one collector that stopped reading only loses its own
    // oldest errors — it cannot make every other collector miss the newest ones (with the default
    // SUSPEND a full buffer made `tryEmit` fail, and the error was dropped for everybody).
    // 溢出丢最旧的：tryEmit 永不失败、永不挂起；卡住的收集者只丢它自己最旧的错误，不连累别的收集者。
    private val _errors = MutableSharedFlow<ImException>(
        replay = 0,
        extraBufferCapacity = 64,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )

    /**
     * Failures the SDK hit on its own, with nobody's call to throw them from — a cursor store write
     * that failed (CONTRACT.md §5.5: retried on a timer, and reported every time), and a gap repair
     * still failing once its same-connection retry has backed off to 30 s (§5.10: reported once per
     * retry). Hot and without replay; a failure emitted while nothing collects is dropped from the
     * flow but still logged through [ImOptions.logger]. Never back-pressures the SDK: a collector that
     * falls more than 64 errors behind loses its oldest ones, and no other collector misses any.
     *
     * SDK 自己遇到、没有调用方可抛的失败：游标存储写失败（每次都报，且会自己重试）、同连接补洞重试退避到 30 秒仍失败（每条重试报一次）。
     */
    public val errors: SharedFlow<ImException> = _errors.asSharedFlow()

    private val writer: CursorWriter = CursorWriter(
        store = cursorStore,
        scope = scope,
        storeContext = cursorStoreContext,
        flushInterval = options.cursorFlushInterval,
        logger = logger,
        snapshot = { cursors.snapshot(options.cursorScope().key) },
        onWriteFailed = { failure -> _errors.tryEmit(failure) },
    )

    /**
     * Failed repairs waiting to be retried on this connection, one per conversation (CONTRACT.md
     * §5.10). Dropped whenever the connection leaves `Open`: the next run's reset and listing take
     * over, and a retry from an old socket firing on a new one would race that run's own repair.
     * Guarded by itself.
     */
    private val repairRetries = HashMap<String, RepairRetry>()

    /** The last `msg.sync` failure per conversation, for the retry's one report at the ceiling. */
    private val lastRepairError = ConcurrentHashMap<String, Throwable>()

    /**
     * The jitter source of the same-connection repair retry. **Internal**: not on [ImOptions] — the
     * retry runs on the client's coroutines, so tests drive it with the test scheduler's virtual
     * time and pin only the draw here; an integrator able to swap it could not switch the retry off,
     * but has no reason to see it either.
     */
    internal var repairRandom: Random = Random.Default

    private val loadLock = Mutex()

    @Volatile
    private var cursorsLoaded = false

    // ------------------------------------------------------------------ typed surface

    /** `conn.*` — heartbeat, reauth, resume. Mostly driven for you. */
    public val conn: ConnApi = ConnApi(connection)

    /**
     * `msg.*` — send, sync, history, recall, edit, delete, forward, react, receipt, typing; and pins,
     * favourites, burn-after-reading, search and the read-by detail.
     */
    public val msg: MsgApi = MsgApi(
        connection = connection,
        newClientMsgId = ::newClientMsgId,
        onSent = { result ->
            // Our own message advances the *delivered* cursor and nothing else. Routing it through
            // the conversation's inbox rather than writing here keeps every mutation on one
            // coroutine, and lets the inbox notice if our send landed at a seq beyond what we have
            // seen — that hole is real, and silently adopting the higher number would hide it
            // until the next reconnect. It deliberately does not commit: the application has not
            // stored this message yet, and only the application knows when it has.
            if (result.conversationId.isNotEmpty() && result.seq > 0) {
                inboxFor(result.conversationId).send(InboxCommand.Sent(result.seq))
            }
        },
    )

    /** `conv.*` — the conversation list and the per-user state on it. */
    public val conv: ConvApi = ConvApi(connection)

    /** `user.*` — profiles and presence. */
    public val user: UserApi = UserApi(connection)

    /** `friend.*` — contacts, requests, blocklist. */
    public val friend: FriendApi = FriendApi(connection)

    /** `group.*` — the ten calls a group chat needs, and the eight that administer one. */
    public val group: GroupApi = GroupApi(connection)

    /** `media.*` — upload tickets and signed download links. */
    public val media: MediaApi = MediaApi(connection)

    /** `push.*` — offline notifications. Read [PushApi] before you ship an Android build. */
    public val push: PushApi = PushApi(connection, logger)

    /** `moderation.*` — reporting a user or a message. The other half of `friend.block`. */
    public val moderation: ModerationApi = ModerationApi(connection)

    /** `diag.*` — this device's half of troubleshooting. Driven by the client; see [DiagApi]. */
    public val diag: DiagApi = DiagApi(connection)

    /**
     * `desk.*` — the customer-service desk (T4): a customer asking for a person and rating them, an
     * agent taking, transferring and closing sessions. The conversation itself is an ordinary chat;
     * see [DeskApi].
     */
    public val desk: DeskApi = DeskApi(connection)

    /**
     * `room.*` — chat rooms (T4). Their messages carry seq 0 and never touch a cursor or the gap
     * repair; see [RoomApi].
     */
    public val room: RoomApi = RoomApi(connection, ::newClientMsgId)

    /**
     * `keys.*` — the end-to-end encryption key directory (T4). The SDK moves opaque public-key
     * strings and performs no cryptography; `keys.claim` consumes a one-time prekey. See [KeysApi].
     */
    public val keys: KeysApi = KeysApi(connection)

    private val deviceLogs: ImDeviceLogs = ImDeviceLogs(diag, log, options.deviceId)

    // ------------------------------------------------------------------------- events

    private val _messages = MutableSharedFlow<ImMessage>(replay = 0, extraBufferCapacity = 64)

    /**
     * Every message, in `seq` order per conversation, gaps already repaired.
     *
     * Chat-room messages come through here too, and are the exception: `seq` **0**, `conversationId`
     * `r_<roomId>`, delivered the moment they arrive, never repaired, never deduplicated by seq, and
     * never to be committed — a room has no range to repair (see [RoomApi]).
     *
     * A finished stream (`msg.streamComplete`) arrives here as the ordinary message it was stored as,
     * with a real seq, and goes through cursors and repair like any other. Its pieces never do: they
     * are on [streamEvents].
     *
     * Hot and without replay, so start collecting before [connect]: a message emitted while
     * nothing is subscribed is dropped from the flow — the same thing that happens to a push with
     * no registered listener in the other SDKs. Keep the collector cheap; it applies back-pressure
     * all the way to the socket's queue.
     *
     * Call [commit] once the message is in your own store. Until you do, the SDK assumes it is not
     * durable and will deliver it again after a reconnect.
     */
    public val messages: SharedFlow<ImMessage> = _messages.asSharedFlow()

    private val _conversationNeedsReload = MutableSharedFlow<String>(replay = 0, extraBufferCapacity = 16)

    /**
     * Conversations that fell further behind than [ImOptions.maxAutoRepairSeq] and were skipped
     * forward instead of backfilled. Reload these from `msg.history`.
     *
     * Both halves of that are load-bearing: the cursors *are* advanced past the hole, so later
     * messages are not mistaken for another gap and the same declined range is not re-requested
     * forever — and you *are* told, because a hole nobody is told about is the same defect as a
     * hole nobody repairs.
     */
    public val conversationNeedsReload: SharedFlow<String> = _conversationNeedsReload.asSharedFlow()

    /** The name this flow carried before it was aligned across the five SDKs. */
    @Deprecated(
        "Renamed to conversationNeedsReload to match the other SDKs",
        ReplaceWith("conversationNeedsReload"),
    )
    public val staleConversations: SharedFlow<String> get() = conversationNeedsReload

    private val _cursorStoreState = MutableStateFlow<ImCursorStoreState>(ImCursorStoreState.NotLoaded)

    /**
     * What happened when the cursor store was read, and therefore whether this session's cursors
     * can be trusted.
     *
     * Worth binding in a debug build at least. [ImCursorStoreState.Failed] means the SDK is
     * refusing to adopt or advance anything for the rest of the session, which is the safe
     * behaviour but not a state you want to ship in silently; and
     * `Loaded(conversations = 0, persistent = false)` is the in-memory store telling you every
     * cold start will drop whatever arrived while the process was down.
     */
    public val cursorStoreState: StateFlow<ImCursorStoreState> = _cursorStoreState.asStateFlow()

    /**
     * Kicks, from either the server's `conn.kick` push or the close reason the SDK decodes when
     * the push never arrived. A terminal kick is also the moment [state] goes
     * [ConnectionState.Closed] for good.
     */
    public val kicks: Flow<KickEvent> = connection.frames
        .filter { it.target == PushTarget.Kick }
        .map { frame ->
            val raw = runCatching {
                frame.body?.data?.jsonObject?.get("reason")?.jsonPrimitive?.content
            }.getOrNull().orEmpty()
            KickEvent(KickReason.fromWire(raw), raw)
        }

    /**
     * `evt.desk`, decoded: what happened to a desk session, or to this agent's workbench.
     *
     * Not an endpoint, so it lives here rather than on [desk]. Frames arrive for **agents**; a
     * customer's half of the desk is the 1801–1807 notices in [messages]. A frame this build cannot
     * decode, or whose `event` it does not know, is dropped here rather than delivered half-built —
     * a server newer than the app must not be able to stop a workbench.
     *
     * 坐席侧的 evt.desk。解不开、或 event 不认识的帧在这里丢掉，而不是半成品地交给应用。
     */
    public val deskEvents: Flow<DeskEvent> = connection.frames
        .filter { it.target == PushTarget.Desk }
        .mapNotNull { frame ->
            runCatching { ImJson.decodeFromJsonElement(DeskEvent.serializer(), frame.body?.data.orEmptyObject()) }
                .getOrNull()
                ?.takeIf { it.event == DeskEvent.SESSION || it.event == DeskEvent.AGENT }
        }

    /**
     * The `room.*` events — mutes, kicks, a room destroyed — out of `evt.system`.
     *
     * A separate reader of that target from the device-log handler, and it takes only the events whose
     * name starts `room.`: everything else on `evt.system` belongs to someone else and is left alone.
     * A `room.*` name this build does not know is delivered rather than dropped (see [RoomEvent]).
     *
     * evt.system 的另一个读者，只取名字以 room. 开头的事件；其余的属于别人，不碰。
     */
    public val roomEvents: Flow<RoomEvent> = connection.frames
        .filter { it.target == PushTarget.System }
        .mapNotNull { frame -> RoomEvent.fromSystemData(frame.body?.data) }

    /**
     * `evt.stream`, decoded: the opening, the pieces and the end of every stream in a conversation
     * this user is in — an AI assistant typing out a reply. Feed it to [assemble] (or a
     * [StreamAssembler]) to get the text to draw.
     *
     * **These frames are not messages and never touch a cursor.** They have no seq, are pushed to
     * online devices only, may be shed under load and are never resent: a missing index stays
     * missing. The stream that completes arrives on [messages] as an ordinary stored message, with a
     * real seq, through the ordinary path — that, not these frames, is what to keep. The terminal
     * frame and that message can arrive in either order; match them by [StreamEvent.messageId].
     *
     * A frame this build cannot read (not an object, no stream id) is dropped here.
     *
     * 这些帧不是消息、不碰游标：没有 seq，只投在线设备，可能被丢弃，永不重发。完成的流作为一条普通消息、带真 seq
     * 经普通路径从 messages 到来——要留下的是它。终止帧与那条消息的先后不保证，按 messageId 对上。
     */
    public val streamEvents: Flow<StreamEvent> = connection.frames
        .filter { it.target == PushTarget.Stream }
        .mapNotNull { frame -> StreamEvent.fromData(frame.body?.data) }

    /** Socket lifecycle. */
    public val state: StateFlow<ConnectionState> get() = connection.state

    private sealed interface InboxCommand {
        /** A message off the wire, to be gap-checked and delivered. */
        data class Arrived(val message: ImMessage) : InboxCommand

        /**
         * Backfill an inclusive range, then deliver it in order. [outcome] is completed with what
         * the repair came to — the resume run needs it (§5.6 steps 8–9); a command that threw in
         * the inbox completes it with [RepairOutcome.Retry], i.e. "not settled".
         */
        data class Repair(
            val fromSeq: Long,
            val toSeq: Long,
            val outcome: CompletableDeferred<RepairOutcome>? = null,
        ) : InboxCommand

        /** Our own send landed at this seq. Moves `delivered` only — see [commit]. */
        data class Sent(val seq: Long) : InboxCommand

        /** A same-connection retry's timer fired (§5.10); runs on the queue like any repair. */
        class RetryRepair(val entry: RepairRetry) : InboxCommand
    }

    /**
     * What a repair came to — three outcomes, not two (CONTRACT.md §5.6 step 9, §5.10):
     *
     * - [Settled] — the server answered the window in full, the range was declined as oversized,
     *   or the server refused it with a terminal code (handled exactly as oversized). Nothing owed.
     * - [Retry] — a retryable code (`1000`/`1003`/`1004`/`1005`) or a transport failure. Not
     *   settled; retried on this connection with backoff.
     * - [Held] — a code in [RepairHeldCodes]. Not settled and **not** retried on this connection:
     *   the next `conn.sync` run takes it over.
     *
     * 补洞三种结果：settled（答完整 / 超限放弃 / 终局错误码按超限处理）、retry（可重试或传输失败，同连接退避重试）、
     * held（1100–1102、1201、2101、2102：既不算 settled，也不在本连接重试，交给下一轮）。
     */
    internal enum class RepairOutcome { Settled, Retry, Held }

    /** One conversation's pending same-connection retry. Mutated under [repairRetries]. */
    internal class RepairRetry(
        /** 1-based number of the retry this entry will run next. */
        var attempt: Int,
        /** Highest `toSeq` of the failed repairs folded into this entry. */
        var toSeq: Long,
        /** The connection session it belongs to ([ImConnection.sessionEpoch]); never outlives it. */
        val epoch: Long,
        /** The most recent failure, for the one report at the backoff ceiling. */
        var lastError: Throwable?,
    ) {
        /** Pending timer, or null while the retry waits in (or runs on) the conversation's queue. */
        @Volatile
        var timer: Job? = null

        /** Whether this entry has reported reaching the 30 s ceiling — once per entry, not every 30 s. */
        var reportedCeiling: Boolean = false
    }

    init {
        // UNDISPATCHED so the subscription to `frames` is registered inside this constructor. A
        // dispatched launch would subscribe a moment later, and a push that landed in that moment
        // would be dropped by the hot flow — an intermittent lost message is not a bug anyone
        // enjoys chasing.
        // A log request arrives inside evt.system rather than on a target of its own, so a client
        // built before this feature existed receives an action it does not recognise and ignores
        // it. A new target would instead be silently dropped by every existing build, and there
        // would be no way to tell that apart from a device that was offline (ADR-003).
        // 走 evt.system 里的一个 action 而不是新事件名：旧版本收到不认识的 action 会忽略它，那是对的。
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            connection.frames
                .filter { it.target == PushTarget.System }
                .collect { frame -> deviceLogs.onSystemEvent(frame.body?.data) }
        }

        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            connection.frames
                .filter { it.target == PushTarget.Message }
                .collect { frame ->
                    val message = decodeMessage(frame) ?: return@collect
                    inboxFor(message.conversationId).send(InboxCommand.Arrived(message))
                }
        }

        // collectLatest, so a reconnect that happens mid-resume cancels the stale resume instead
        // of racing a second one against it. A cancelled run leaves `conversationCursor` exactly
        // where it was, which is the whole point of §5.6 step 8.
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            connection.state.collectLatest { state ->
                if (state != ConnectionState.Open) {
                    // The socket a pending retry was for is gone. The next run resets to the
                    // baseline and lists the conversation again (conversationCursor did not move —
                    // §5.6 step 9), so it takes over.
                    dropRepairRetries()
                    return@collectLatest
                }
                try {
                    coroutineScope {
                        // Push registration runs alongside the resume rather than in front of it:
                        // it is not allowed to delay gap repair by a request timeout, and gap
                        // repair is not allowed to delay it either.
                        launch { push.registerOnConnect(options.autoRegisterPushToken) }

                        // Least urgent of the three and last in the list: it must never delay gap
                        // repair, and its failure is logged rather than raised — a device that
                        // cannot answer a log request is still a device that can chat.
                        // 三件里最不紧急：绝不能拖慢补洞，失败只记录不抛出。
                        launch { deviceLogs.check() }
                        resume()
                    }
                } catch (cancellation: CancellationException) {
                    // A reconnect, or close(). Either way the next Open runs a fresh resume, and
                    // the cursors are exactly where the interrupted run left them.
                    throw cancellation
                } catch (failure: Throwable) {
                    // Nothing is waiting on this coroutine, so an escaped exception would reach
                    // the thread's default handler and kill nothing useful while looking alarming.
                    logger.warn("post-connect resume did not complete", failure)
                }
            }
        }
    }

    /** Opens the socket and suspends until it is usable. See [ImConnection.connect]. */
    public suspend fun connect() {
        connection.connect()
    }

    /**
     * Retries immediately instead of waiting out the current backoff. Call it from `ON_START` and
     * from your network callback; see [ImConnection.resumeNow].
     */
    public fun resumeNow() {
        connection.resumeNow()
    }

    /**
     * Unregisters the push token and then closes, in that order.
     *
     * The order is the entire point. After the socket is gone there is no authenticated channel
     * and the token cannot be removed at all, so the device keeps receiving notifications for an
     * account that has logged out — and only the tenant backend can then clean it up, with
     * `DELETE /v1/users/{userId}/push-tokens/{deviceId}`. Disconnecting never unregisters by
     * itself; a dead socket is precisely the state offline push exists to serve.
     *
     * Cursors are flushed but **not cleared**. Clear them yourself if and only if you also clear
     * the local messages — the two have one lifetime, and keeping one without the other is either
     * an empty conversation that never refills or a full re-download.
     *
     * 先注销推送再断开：socket 一断就再没有可鉴权的通道能删这个 token。
     */
    public suspend fun logout() {
        if (push.hasToken() && connection.state.value == ConnectionState.Open) {
            try {
                push.unregister()
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (failure: Throwable) {
                logger.warn(
                    "push.unregister failed on logout; this device may keep receiving " +
                        "notifications until the tenant backend removes the token",
                    failure,
                )
            }
        }
        close()
    }

    /** Terminal: flushes cursors, stops the socket, the reconnect loop and every inbox. Not reusable. */
    override fun close() {
        dropRepairRetries()
        // A closed client retries no cursor write (CONTRACT.md §5.5): its late write would overwrite
        // what a newer client on the same store has written since, or put cursors back into a
        // store the application cleared on logout. The one write below is still attempted, and a
        // failure of it still reaches [errors].
        writer.dispose()
        connection.close()
        // Blocking, on the caller's thread, and deliberately: the scope is about to be cancelled,
        // so there is nowhere to put an asynchronous write, and this is the one path where the
        // next thing that happens is a cold start.
        writer.flushBlocking()
        // The in-memory received marks describe what this signed-in session was shown; they are
        // not part of the cursor store and do not outlive it (logout ends here too).
        cursors.forgetReceived()
        inboxes.values.forEach { it.close() }
        inboxes.clear()
        scope.cancel()
    }

    // ------------------------------------------------------------------------ cursors

    /**
     * Tells the SDK that everything up to [seq] in this conversation is **durably stored on this
     * device**. Call it after your own write returns, not when the message reaches your UI.
     *
     * Monotonic: a lower seq is ignored rather than an error, which is what lets you re-derive
     * cursors from your own database and replay them in any order — the correct recovery when
     * [cursorStoreState] reports a failed load.
     *
     * The SDK will never advance this on its own from the fact that a collector returned. A
     * callback returning means the message reached memory, which is exactly the state a crash
     * loses, and inferring durability from it is how you get a cursor that is confidently wrong.
     * (The one exception is adoption — a conversation seen for the first time, where there is
     * nothing for the application to have stored.)
     *
     * 在你自己的写入成功之后调用，而不是在 UI 收到消息时。回调返回只说明消息进了内存，
     * 而内存正是崩溃会丢掉的东西。
     *
     * A seq of 0 or below is ignored, as the TypeScript SDK ignores it: nothing at seq 0 was ever
     * stored, and a chat-room message (`seq` 0, `r_<roomId>`) committed by an application that
     * commits everything it stores would otherwise register the room as a conversation and send it in
     * every `conn.sync`.
     *
     * seq ≤ 0 一律忽略：seq 0 的东西从来没有存储过；否则「存什么就 commit 什么」的应用会把聊天室登记成会话，
     * 每次 conn.sync 都带上它。
     *
     * A commit never carries the stored cursor over a hole (CONTRACT.md §5.2(4)): one above what
     * this process received contiguously is held, and lands when the hole below it has been
     * repaired. For a conversation the SDK has no record of at all (no stored entry, nothing
     * received — say, before the first [connect]) the commit establishes the position, and the next
     * run repairs from above it. The store is read first, so a commit made before [connect] never
     * writes a snapshot that lacks the other conversations.
     *
     * 提交不越过洞：高于连续已收到位置的提交先挂起，洞补上后整笔落下；没有任何记录的会话（例如连接前）commit 直接确立位置。
     */
    public suspend fun commit(conversationId: String, seq: Long) {
        if (seq <= 0L) return
        ensureCursorsLoaded()
        if (cursors.commit(conversationId, seq)) writer.schedule()
    }

    /** The committed cursor for one conversation, or 0. */
    public suspend fun committedSeq(conversationId: String): Long {
        ensureCursorsLoaded()
        return cursors.committedOf(conversationId)
    }

    /**
     * Highest seq handed to this process. Memory only; resets on every connect to
     * `max(committedSeq, what this process received contiguously)` (CONTRACT.md §5.2(2)). Internal:
     * the tests read it, the application has [messages].
     */
    internal fun deliveredSeq(conversationId: String): Long = cursors.deliveredOf(conversationId)

    /** The `conversationCursor` held in memory (§5.6 step 8). For tests. */
    internal val conversationCursor: Long get() = cursors.conversationCursor

    /** A commit held above the mark (§5.2(4)), or 0. For tests. */
    internal fun pendingCommitSeq(conversationId: String): Long = cursors.pendingCommitOf(conversationId)

    /** Same-connection repair retries whose timer is still pending (§5.10). For tests. */
    internal val pendingRepairRetries: Int
        get() = synchronized(repairRetries) { repairRetries.values.count { it.timer?.isActive == true } }

    /** Whether the cursor writer has a debounce or write-retry timer pending (§5.5). For tests. */
    internal val cursorWriteTimerPending: Boolean get() = writer.timerPending

    /**
     * Writes any debounced commits out now.
     *
     * Call it on the platform's background/suspend signal — `ON_STOP`, a service shutdown hook.
     * The SDK also flushes before every `conn.sync` and on [close], and never debounces an
     * adoption, so this is a safety net rather than a requirement.
     */
    public suspend fun flushCursors() {
        writer.flushNow()
    }

    // ---------------------------------------------------------------------- raw events

    /** Raw frames for one push target, for events with no typed wrapper here yet. */
    public fun frames(target: String): Flow<ImFrame> = connection.frames.filter { it.target == target }

    /**
     * Decoded payloads for one push target, e.g.
     * `events<TypingEvent>(PushTarget.Typing)`.
     */
    public inline fun <reified T> events(target: String): Flow<T> =
        connection.frames
            .filter { it.target == target }
            .map { frame -> ImJson.decodeFromJsonElement<T>(frame.body?.data ?: JsonObject(emptyMap())) }

    /**
     * Escape hatch for any endpoint the typed surface does not cover — one a newer server added after this build, say.
     *
     * It shares one code path with every typed method, so timeouts, cancellation, reauth and error
     * mapping behave identically. It deliberately does **not** participate in cursor logic:
     * `invoke("msg.sync", …)` returns messages and moves nothing.
     *
     * ```kotlin
     * // An endpoint a newer server ships before this SDK types it (the name is illustrative):
     * val reply = im.invoke<JsonElement>("feature.newCall", buildJsonObject {
     *     put("id", id)
     * })
     * ```
     */
    public suspend inline fun <reified T> invoke(target: String, body: JsonElement? = null): T =
        connection.request(target, body)

    // ---------------------------------------------------------------- frozen shorthands

    /**
     * Sends a message.
     *
     * @suppress kept because it appears in every README and sample; it delegates to [msg].
     */
    @Deprecated("Use im.msg.send(request)", ReplaceWith("msg.send(request)"), DeprecationLevel.WARNING)
    public suspend fun send(request: SendRequest): SendMessageResult = msg.send(request)

    /** Shorthand for a plain text message. */
    @Deprecated(
        "Use im.msg.send(SendRequest(target, textContent(text)))",
        ReplaceWith("msg.send(SendRequest(target = target, content = textContent(text)))"),
        DeprecationLevel.WARNING,
    )
    public suspend fun sendText(target: SendTarget, text: String): SendMessageResult =
        msg.send(SendRequest(target = target, content = textContent(text), contentType = MessageContentType.Text))

    /** Pages backwards through history. Omit [beforeSeq] to start at the newest message. */
    @Deprecated("Use im.msg.history(HistoryRequest(...))", ReplaceWith("msg.history(HistoryRequest(conversationId, beforeSeq, limit))"))
    public suspend fun history(conversationId: String, beforeSeq: Long? = null, limit: Int = 20): Page<ImMessage> =
        msg.history(HistoryRequest(conversationId, beforeSeq, limit))

    @Deprecated("Use im.msg.recall(RecallMessageRequest(...))", ReplaceWith("msg.recall(RecallMessageRequest(conversationId, messageId, reason))"))
    public suspend fun recall(conversationId: String, messageId: Long, reason: String? = null): Unit =
        msg.recall(RecallMessageRequest(conversationId, messageId, reason))

    @Deprecated("Use im.msg.react(ReactRequest(...))", ReplaceWith("msg.react(ReactRequest(conversationId, messageId, emoji, add))"))
    public suspend fun react(conversationId: String, messageId: Long, emoji: String, add: Boolean = true): Unit =
        msg.react(ReactRequest(conversationId, messageId, emoji, add))

    @Deprecated("Use im.msg.typing(conversationId, typing)", ReplaceWith("msg.typing(conversationId, typing)"))
    public suspend fun setTyping(conversationId: String, typing: Boolean = true): Unit =
        msg.typing(conversationId, typing)

    @Deprecated("Use im.conv.list(ListConversationsRequest(...))", ReplaceWith("conv.list(ListConversationsRequest(updatedAfter, cursor, limit))"))
    public suspend fun conversations(updatedAfter: Long = 0, cursor: String? = null, limit: Int = 50): Page<ConversationView> =
        conv.list(ListConversationsRequest(updatedAfter, cursor, limit))

    @Deprecated("Use im.conv.read(conversationId, readSeq)", ReplaceWith("conv.read(conversationId, readSeq)"))
    public suspend fun markRead(conversationId: String, readSeq: Long): Unit = conv.read(conversationId, readSeq)

    @Deprecated("Use im.conv.unreadTotal()", ReplaceWith("conv.unreadTotal()"))
    public suspend fun totalUnread(): Long = conv.unreadTotal()

    // ----------------------------------------------------------------------- internals

    private fun inboxFor(conversationId: String): SendChannel<InboxCommand> =
        inboxes.computeIfAbsent(conversationId) { id ->
            // Unbounded: the producer is the socket's dispatch coroutine, and dropping a command
            // here would mean dropping the very gap-repair this class exists to perform.
            val channel = Channel<InboxCommand>(Channel.UNLIMITED)
            scope.launch {
                for (command in channel) {
                    try {
                        // Nothing touches a cursor before the store has been read (CONTRACT.md
                        // §5.2(4)): a first-sight adoption made earlier would be written as a
                        // snapshot holding only that conversation, or wiped by the load.
                        ensureCursorsLoaded()
                        handle(id, command)
                    } catch (cancellation: CancellationException) {
                        throw cancellation
                    } catch (failure: Throwable) {
                        // One malformed message must not take this conversation's pump down with
                        // it; the next arrival re-detects any gap it left behind.
                        logger.warn("inbox for conversation $id failed to handle a command", failure)
                    } finally {
                        // Not settled unless the repair said so.
                        if (command is InboxCommand.Repair) command.outcome?.complete(RepairOutcome.Retry)
                    }
                }
            }
            channel
        }

    private suspend fun handle(conversationId: String, command: InboxCommand) {
        when (command) {
            is InboxCommand.Arrived -> deliver(conversationId, command.message)
            is InboxCommand.Repair -> {
                val outcome = repair(conversationId, command.fromSeq, command.toSeq)
                command.outcome?.complete(outcome)
            }
            is InboxCommand.Sent -> advanceTo(conversationId, command.seq)
            is InboxCommand.RetryRepair -> runRepairRetry(conversationId, command.entry)
        }
    }

    /** CONTRACT.md §5.7, in order. Shares [advanceTo] with the acknowledgement of our own send. */
    private suspend fun deliver(conversationId: String, message: ImMessage) {
        // seq 0 means the message was never persisted (typing, presence, chat-room traffic):
        // deliver it straight through and never let it touch a cursor.
        if (message.seq == 0L) {
            _messages.emit(message)
            return
        }

        if (advanceTo(conversationId, message.seq)) _messages.emit(message)
    }

    /**
     * Brings a conversation up to a seq learned live — a pushed message, or the acknowledgement of
     * this device's own send — and says whether that seq is new. One implementation for both, so the
     * two cannot drift (CONTRACT.md §5.5, §5.7):
     *
     * - **First sight** (no snapshot entry, nothing received by this process): adopt at `seq − 1`
     *   and flush that write **before** anything is handed over (rule B). Without the entry the next
     *   cold start adopts a newer `maxSeq` and drops whatever landed while the process was away. Not
     *   done while the store is frozen (§5.8) — then the seq simply starts the mark.
     * - **Known, and above `delivered + 1`**: repair the hole first, deliver it, then advance. That
     *   holds for an own-send acknowledgement as much as for a pushed message: advancing first would
     *   make the next live message look contiguous, and nothing on this connection would ask for the
     *   hole. "Known" is not "`delivered > 0`" — a conversation adopted at 0 whose first live seq is 3
     *   owes 1 and 2.
     *
     * 实时首见：先按 seq−1 采纳并刷盘，再交出；已知会话跳号（推送的消息或自己发送的回执都一样）：先补下面的洞，再推进。
     */
    private suspend fun advanceTo(conversationId: String, seq: Long): Boolean {
        if (cursors.adoptIfUnknown(conversationId, seq - 1)) {
            writer.markDirty()
            writer.flushNow()
        }

        val delivered = cursors.deliveredOf(conversationId)

        // Already seen. Duplicates are routine after a reconnect replay and must be silent.
        if (seq <= delivered) return false

        if (cursors.isKnown(conversationId) && seq > delivered + 1L) {
            // A gap. Whatever the outcome, this message is handed over: a failed repair is retried on
            // this connection (§5.10) and the mark — not `delivered` — keeps the hole owed (§5.2(2)).
            repair(conversationId, delivered + 1L, seq - 1L)

            // The repair may have skipped past this message (an oversized gap moves the cursor to the
            // far end), in which case it is now a duplicate.
            if (seq <= cursors.deliveredOf(conversationId)) return false
        }

        cursors.markDelivered(conversationId, seq)
        return true
    }

    /**
     * Fetches `[fromSeq, toSeq]` and delivers it in order, and says what it came to
     * ([RepairOutcome]). Only ever called from an inbox, which is what stops two repairs for one
     * conversation from running at once and holds later live messages behind this one.
     *
     * The loop is not optional. `msg.sync` clamps its limit to 500 server-side and reports
     * `hasMore`, so a 900-seq range asked for in one call silently returns 500 and an SDK that
     * ignores `hasMore` leaves the other 400 as a permanent hole — the exact failure the repair
     * was for. And `hasMore` is computed on the raw window *before* messages hidden from this
     * reader are filtered out, so a page can be short, or empty, while more of the range remains:
     * loop on `hasMore`, never on `messages.size`.
     *
     * 补洞必须循环：服务端把 limit 夹到 500 并用 hasMore 告知还有剩余，
     * 而 hasMore 是在过滤本用户不可见消息之前算的，所以"这一页很短"不代表拉完了。
     */
    private suspend fun repairRange(conversationId: String, fromSeq: Long, toSeq: Long): RepairOutcome {
        val span = toSeq - fromSeq + 1
        if (span <= 0) return RepairOutcome.Settled

        if (span > options.maxAutoRepairSeq) {
            skipForward(conversationId, toSeq, span)
            return RepairOutcome.Settled
        }

        // One iteration per full page, plus slack for pages the server shortened by hiding rows.
        val cap = ((span + MsgSyncMaxLimit - 1) / MsgSyncMaxLimit).toInt() + RepairIterationSlack
        var cursor = fromSeq
        var iterations = 0

        while (cursor <= toSeq) {
            if (++iterations > cap) {
                // A server that keeps saying hasMore without making progress must not spin a
                // client forever. Fall through to the oversized-gap behaviour: cursor forward,
                // and tell the application to reload.
                logger.warn("repair of $conversationId [$fromSeq..$toSeq] exceeded $cap pages; reloading instead")
                skipForward(conversationId, toSeq, span)
                return RepairOutcome.Settled
            }

            // The server clamps to 500 whatever we ask, so asking for more is asking for silence.
            val limit = minOf(toSeq - cursor + 1, MsgSyncMaxLimit)
            val page = try {
                msg.sync(
                    SyncMessagesRequest(
                        conversationId = conversationId,
                        fromSeq = cursor,
                        toSeq = toSeq,
                        limit = limit.toInt(),
                        ascending = true,
                    ),
                )
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (failure: Throwable) {
                // Leave the gap rather than stalling the conversation — but say what kind of
                // failure it was. Pages already handed over stay handed over; the mark kept them
                // contiguous or did not move.
                return classifyRepairFailure(conversationId, cursor, toSeq, failure)
            }

            var highest = 0L
            for (message in page.messages.sortedBy { it.seq }) {
                if (message.seq > highest) highest = message.seq
                // Judged against the contiguous received mark, never `delivered`, for every
                // conversation — see [CursorBook.takeRepaired]. Judged against `delivered`, a hole
                // the live path stepped past would be dropped here as "already seen" and the window
                // mark below would then step over it for good.
                if (cursors.takeRepaired(conversationId, message.seq)) {
                    _messages.emit(message)
                }
            }

            if (!page.hasMore) {
                // The server answered the whole window: seqs in it that did not come back are
                // hidden from this user, not missing, so the contiguous received mark may step over
                // them. Without this a hidden seq is re-requested on every reconnect.
                cursors.markRangeReceived(conversationId, cursor, toSeq)
                return RepairOutcome.Settled
            }

            if (highest == 0L) {
                // Every row of the page was hidden from this user, and there is more. The server sets
                // `hasMore` only when the raw window held `limit` rows (`Count >= limit`), ascending
                // from `cursor` with unique seqs — so every seq in `[cursor, cursor + limit - 1]` that
                // exists was in it and is hidden: nothing there is owed, and the next page starts
                // right after it (CONTRACT.md §5.9). Jumping to `page.maxSeq + 1` instead, as this
                // did until 2026-12-20, ended the loop and skipped the rest of the range for good.
                // 整页隐藏且 hasMore：[cursor, cursor+limit−1] 里存在的都在原始窗口里、都被隐藏，从 cursor+limit 续翻。
                cursors.markRangeReceived(conversationId, cursor, cursor + limit - 1)
                cursor += limit
                continue
            }

            if (highest < cursor) {
                // No forward progress: `hasMore` is true but the page told us nothing new. Same
                // treatment as the iteration cap.
                logger.warn("repair of $conversationId made no progress at seq $cursor; reloading instead")
                skipForward(conversationId, toSeq, span)
                return RepairOutcome.Settled
            }

            cursors.markRangeReceived(conversationId, cursor, highest)
            cursor = highest + 1
        }

        // `hasMore` on a page that already reached `toSeq`: the window has been read to its end.
        return RepairOutcome.Settled
    }

    /**
     * The three-way split of a failed `msg.sync` (CONTRACT.md §5.6 step 9, §5.10, §7.3–7.4).
     *
     * - [RepairHeldCodes] (`1100`–`1102`, `1201`, `2101`, `2102`) → [RepairOutcome.Held]: not
     *   settled, not retried here. Checked first: `1201`, `2101` and `2102` are terminal for a
     *   business call, but the application comes back and the messages are still on the server.
     * - `isRetryable`, or no error code at all (the transport failed) → [RepairOutcome.Retry].
     * - anything else is terminal → exactly the oversized treatment: both cursors and the mark to
     *   `toSeq`, commit, `conversationNeedsReload` → [RepairOutcome.Settled]. Otherwise one
     *   conversation the user was removed from would hold `conversationCursor` back for ever.
     *
     * held 码（1100–1102、1201、2101、2102）：不 settle、不在本连接重试；可重试或无错误码（传输失败）：重试；其余终局码：按超限处理并 settle。
     */
    private suspend fun classifyRepairFailure(
        conversationId: String,
        fromSeq: Long,
        toSeq: Long,
        failure: Throwable,
    ): RepairOutcome {
        val code = (failure as? ImException)?.code
        val range = "$conversationId [$fromSeq..$toSeq]"

        lastRepairError[conversationId] = failure

        if (code != null && code in RepairHeldCodes) {
            logger.warn("repair of $range refused with $code; left for the next conn.sync run", failure)
            return RepairOutcome.Held
        }

        if (code == null || ImErrorCode.isRetryable(code)) {
            logger.warn("repair of $range failed${code?.let { " with $it" } ?: ""}; retrying on this connection", failure)
            return RepairOutcome.Retry
        }

        logger.warn("repair of $range refused with terminal $code; skipped as oversized", failure)
        skipForward(conversationId, toSeq, toSeq - fromSeq + 1)
        return RepairOutcome.Settled
    }

    /**
     * [repairRange], plus the same-connection retry when it failed retryably (CONTRACT.md §5.10).
     * Every repair goes through here — live gap, own-send acknowledgement, resume run — so the three
     * cannot differ in what happens after a failure. Called from inside the conversation's inbox.
     */
    private suspend fun repair(conversationId: String, fromSeq: Long, toSeq: Long): RepairOutcome {
        val epoch = connection.sessionEpoch
        val outcome = repairRange(conversationId, fromSeq, toSeq)
        if (outcome == RepairOutcome.Retry) scheduleRepairRetry(conversationId, toSeq, epoch)
        return outcome
    }

    /**
     * Arms (or widens) the conversation's retry. One entry per conversation: a second failure while
     * one is pending only raises its `toSeq`, so two failed repairs cost one retry request, and the
     * schedule is not pushed back by the second failure.
     */
    private fun scheduleRepairRetry(conversationId: String, toSeq: Long, epoch: Long) {
        // A repair that failed because its socket went away belongs to that socket. The next run
        // takes over; a retry armed now would fire on a connection that never saw the failure.
        if (epoch != connection.sessionEpoch || connection.state.value != ConnectionState.Open) return

        synchronized(repairRetries) {
            val existing = repairRetries[conversationId]
            if (existing != null && existing.epoch == epoch) {
                existing.toSeq = maxOf(existing.toSeq, toSeq)
                return
            }
            existing?.timer?.cancel()

            val entry = RepairRetry(attempt = 1, toSeq = toSeq, epoch = epoch, lastError = lastRepairError[conversationId])
            repairRetries[conversationId] = entry
            armRepairRetry(conversationId, entry)
        }
    }

    private fun armRepairRetry(conversationId: String, entry: RepairRetry) {
        // No cap on attempts (§5.10): the retry ends when it settles or the socket goes. But once the
        // backoff reaches its 30 s ceiling the integrator hears about it — once per entry, not every
        // 30 s — because "this conversation cannot be repaired" is otherwise invisible to it.
        // 不设次数上限；退避到达 30 秒上限时经 errors 报一次（每条重试一次）。
        if (!entry.reportedCeiling && Backoff.repairRetryBaseMillis(entry.attempt) >= Backoff.REPAIR_RETRY_MAX_MS) {
            entry.reportedCeiling = true
            val cause = entry.lastError
            val code = (cause as? ImException)?.code ?: ImErrorCode.InternalError
            val failure = ImException(
                code = code,
                message = "gap repair of $conversationId up to seq ${entry.toSeq} still failing after " +
                    "${entry.attempt} attempts (${cause?.message ?: "unknown failure"}); retrying every " +
                    "${Backoff.REPAIR_RETRY_MAX_MS / 1000} s on this connection",
                target = "msg.sync",
                cause = cause,
            )
            logger.warn(failure.message ?: "gap repair still failing", cause)
            _errors.tryEmit(failure)
        }
        val wait = Backoff.repairRetryDelay(entry.attempt, repairRandom)
        entry.timer = scope.launch {
            delay(wait)
            entry.timer = null
            inboxFor(conversationId).send(InboxCommand.RetryRepair(entry))
        }
    }

    /**
     * The retry itself, on the conversation's inbox (so never concurrently with another repair of
     * it). The range is taken **now**: `[mark + 1, max(delivered, toSeq)]` — a live message that
     * moved `delivered` meanwhile widens it, and the `toSeq` term reaches a hole a resume run failed
     * on, which lies entirely above the just-reset `delivered`.
     */
    private suspend fun runRepairRetry(conversationId: String, entry: RepairRetry) {
        if (!isLiveRetry(conversationId, entry)) return

        val mark = cursors.markOf(conversationId)
        if (mark == null) {
            synchronized(repairRetries) { if (repairRetries[conversationId] === entry) repairRetries.remove(conversationId) }
            return
        }

        val fromSeq = mark + 1
        val toSeq = maxOf(cursors.deliveredOf(conversationId), entry.toSeq)
        // Empty: something else (a live repair, a wider window) closed the hole meanwhile.
        val outcome = if (toSeq < fromSeq) RepairOutcome.Settled else repairRange(conversationId, fromSeq, toSeq)

        // Dropped while the request was out (socket closed, close()): the next run owns it now.
        if (!isLiveRetry(conversationId, entry)) return

        if (outcome == RepairOutcome.Retry) {
            synchronized(repairRetries) {
                if (repairRetries[conversationId] !== entry) return
                entry.lastError = lastRepairError[conversationId]
                entry.attempt += 1
                armRepairRetry(conversationId, entry)
            }
            return
        }

        // Settled, or held for re-authentication / re-enabling: either way not retried on this socket.
        synchronized(repairRetries) { if (repairRetries[conversationId] === entry) repairRetries.remove(conversationId) }
        lastRepairError.remove(conversationId)
    }

    private fun isLiveRetry(conversationId: String, entry: RepairRetry): Boolean =
        synchronized(repairRetries) { repairRetries[conversationId] === entry } &&
            entry.epoch == connection.sessionEpoch &&
            connection.state.value == ConnectionState.Open

    /** Cancels every pending retry and its timer. On leaving `Open`, and on [close] / [logout]. */
    private fun dropRepairRetries() {
        synchronized(repairRetries) {
            for (entry in repairRetries.values) {
                entry.timer?.cancel()
                entry.timer = null
            }
            repairRetries.clear()
        }
        lastRepairError.clear()
    }

    /**
     * A gap too wide to backfill. CONTRACT.md §5.6 step 5, and **both halves are mandatory**:
     * skipping the cursor advance makes every later message look like a gap and re-request a range
     * we have already declined, and skipping the event leaves a hole in the UI that nothing will
     * ever mention.
     */
    private suspend fun skipForward(conversationId: String, toSeq: Long, span: Long) {
        // The received mark moves with the cursors: the declined range is "reload", not a hole a
        // later reconnect should resume from.
        if (cursors.skipTo(conversationId, toSeq)) writer.schedule()
        logger.info("$conversationId is $span messages behind; skipping to $toSeq and asking for a reload")
        _conversationNeedsReload.emit(conversationId)
    }

    /**
     * Runs after every (re)connect: asks the server what changed while we were away and repairs
     * each conversation whose seq has moved past ours.
     *
     * Three things here are easy to get wrong and are silent when you do:
     *
     * - **The reset.** `delivered := max(committed, mark)` first, for every conversation, or the
     *   repair we are about to ask for is dropped as duplicate by the very cursor that was too far
     *   ahead — and not back to `committed`, or what was handed over is handed over again.
     * - **It pages.** `conn.sync` returns at most 200 conversations at a time. A user with more
     *   than that gets gaps reported only for the first page unless the client keeps asking.
     * - **`conversationCursor` moves only when the whole run finished, and every repair it started
     *   settled.** The list is sorted by `updatedAt` descending, so page 1 holds the newest
     *   timestamp: a client that takes the maximum from page 1 and stops has pushed the cursor past
     *   every conversation on pages 2…N, and the server filters on `updatedAt > conversationCursor`
     *   and will never return them again. Re-reading a page is free; skipping one is permanent.
     *
     * 分页与游标推进的时机都会静默出错：会话列表按 updatedAt 倒序，只取第 1 页的最大值就等于
     * 把游标推过了第 2…N 页的全部会话，服务端从此不会再返回它们。重读一页是免费的，跳过一页是永久的。
     * 本轮发起的补洞有一个没 settle，conversationCursor 就不动。
     */
    private suspend fun resume() {
        ensureCursorsLoaded()

        // §5.2 rule 2, rule A. Without this the repaired messages are dropped as duplicates by the
        // very cursor that was too far ahead, and the repair delivers nothing at all.
        cursors.resetDeliveredToBaseline()

        var cursor: String? = null
        var newestUpdatedAt = 0L
        var pages = 0
        var completed = false
        // Rule C (§5.6 steps 8–9): one repair of this run that did not settle keeps
        // `conversationCursor` where it was, so the next run lists that conversation again.
        val outcomes = ArrayList<CompletableDeferred<RepairOutcome>>()

        while (true) {
            // Everything committed so far — adoptions included — is on disk before we ask again.
            writer.flushNow()

            val page = try {
                conn.sync(
                    ResumeRequest(
                        convSeqs = cursors.committedSeqs(),
                        conversationCursor = cursors.conversationCursor,
                        cursor = cursor,
                        limit = ResumePageSize,
                    ),
                )
            } catch (cancellation: CancellationException) {
                // A reconnect cancelled us mid-run. Leave conversationCursor alone and start over.
                throw cancellation
            } catch (failure: Throwable) {
                logger.warn("conn.sync failed; leaving cursors untouched and waiting for the next connect", failure)
                return
            }

            val maxSeqByConversation = page.conversations.associate { it.conversationId to it.maxSeq }
            val repairs = LinkedHashMap<String, Long>()
            var adopted = false

            // One decision per conversation, made atomically: first sight is adopted right here
            // (check-and-set under the book's lock, so a live first sight in the conversation's own
            // inbox cannot adopt it a second time); every known conversation gets a self-computed
            // range from its baseline. Not while the store is frozen: then the SDK moves nothing by
            // itself (§5.8).
            for (conversation in page.conversations) {
                newestUpdatedAt = maxOf(newestUpdatedAt, conversation.updatedAt)
                if (cursors.frozen) continue
                val conversationId = conversation.conversationId
                if (cursors.adoptIfUnknown(conversationId, conversation.maxSeq)) {
                    adopted = true
                } else {
                    // Known: the range is ours to compute, from the baseline (§5.6 step 3, rule A).
                    // `ConnController.Sync` diffs against `convSeqs` — `committed` — and only for a
                    // position above zero, so its `gapsFrom` is absent for a never-committed
                    // conversation and too low for one this process has received past its commit.
                    // Recorded even when it is empty, so that a `gapsFrom` entry below the baseline
                    // cannot win in step 4. Safe to compute here rather than in the inbox: the repair
                    // judges duplicates against the mark, so a live message that moves the mark
                    // meanwhile only makes part of the window a duplicate.
                    // 已知会话一律自算起点 baseline+1；空区间也记下，免得服务端那个更低的 gapsFrom 顶上来。
                    repairs[conversationId] = cursors.baselineOf(conversationId) + 1
                }
            }

            // Adoptions are durable before anything else happens on this page — and before the next
            // page is asked for. A lost adoption write recreates the original bug.
            if (adopted) {
                writer.markDirty()
                writer.flushNow()
            }

            // Step 4: merge with the server's `gapsFrom`; for the same conversation the
            // self-computed `fromSeq` wins.
            for ((conversationId, fromSeq) in page.gapsFrom) repairs.putIfAbsent(conversationId, fromSeq)

            // Repairs are not waited on page by page — they are the slow part and each
            // conversation's inbox already serialises it — but every outcome is collected, and the
            // run reads them all before deciding whether `conversationCursor` may move.
            for ((conversationId, fromSeq) in repairs) {
                val toSeq = maxSeqByConversation[conversationId] ?: continue
                if (toSeq - fromSeq + 1 <= 0) continue // step 4: nothing owed
                val outcome = CompletableDeferred<RepairOutcome>()
                outcomes += outcome
                inboxFor(conversationId).send(InboxCommand.Repair(fromSeq, toSeq, outcome))
            }

            if (!page.hasMore) {
                completed = true
                break
            }

            val next = page.nextCursor
            if (next == null) {
                logger.warn("conn.sync reported hasMore with no nextCursor; stopping this run")
                break
            }
            cursor = next

            if (++pages >= MaxResumePages) {
                logger.warn("conn.sync exceeded $MaxResumePages pages; stopping this run")
                break
            }
        }

        writer.flushNow()

        // §5.6 steps 8–9. Only a run that reached `hasMore == false`, and in which every repair
        // settled, may move this. A same-connection retry that later succeeds does not move it
        // either: the run is over, and the next one re-reads the same pages for free (K10).
        if (!completed) return
        val everyRepairSettled = outcomes.all { it.await() == RepairOutcome.Settled }
        if (everyRepairSettled && cursors.advanceConversationCursor(newestUpdatedAt)) {
            writer.schedule()
        }
    }

    /**
     * Reads the cursor store, once, before the first `conn.sync`.
     *
     * A load that throws is **not** treated as a fresh install. The two are indistinguishable to
     * the adoption branch, and adopting on a failed load destroys history that is sitting intact
     * in the application's own database. So the failure is surfaced on [cursorStoreState], nothing
     * is adopted, and no cursor advances for the rest of the session — leaving the application to
     * decide between re-deriving its cursors through [commit] and accepting a re-download.
     */
    private suspend fun ensureCursorsLoaded() {
        if (cursorsLoaded) return
        loadLock.withLock {
            if (cursorsLoaded) return

            val scopeKey = options.cursorScope().key
            // Not declared by the store: the SDK recognises its own in-memory store by type, so a
            // custom store cannot announce itself volatile and switch this warning off.
            val persistent = cursorStore !is InMemoryCursorStore
            try {
                val snapshot = withContext(cursorStoreContext) { cursorStore.load() }

                if (snapshot.scope != null && snapshot.scope != scopeKey) {
                    // A different (host, appId, userId). Not corruption, and not this account's
                    // data: start clean rather than hand one user another's cursors.
                    logger.warn(
                        "cursor store holds cursors for '${snapshot.scope}' but this session is " +
                            "'$scopeKey'; starting clean. Use one store per account.",
                    )
                    cursors.restore(ImCursorSnapshot())
                    _cursorStoreState.value = ImCursorStoreState.Loaded(0, 0, persistent)
                } else {
                    cursors.restore(snapshot)
                    _cursorStoreState.value = ImCursorStoreState.Loaded(
                        conversations = snapshot.convSeqs.size,
                        conversationCursor = snapshot.conversationCursor,
                        persistent = persistent,
                    )
                }

                // Only a load that was read lets the writer write (CONTRACT.md §5.2(4)): before it,
                // and for the whole session after a failed one, nothing reaches the store — a snapshot
                // written without the loaded one would carry only what this session touched and wipe
                // every other conversation's entry, which the next cold start then adopts past what
                // it was owed. "Load started" is not "load finished", and "load failed" is neither.
                // 只有读到快照的加载才放开写；加载失败的会话整段不写存储，否则写下去的快照会抹掉其余会话的条目。
                writer.loadSettled = true

                if (!persistent) {
                    logger.warn(
                        "ImCursorStore.inMemory(): cursors do not survive this process. Every cold " +
                            "start will adopt the server's position and silently drop whatever " +
                            "arrived while the app was closed (CONTRACT.md §5.3).",
                    )
                }
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (failure: Throwable) {
                cursors.freeze()
                _cursorStoreState.value = ImCursorStoreState.Failed(failure)
                logger.error(
                    "cursor store load failed. Refusing to adopt any conversation or advance any " +
                        "cursor this session, because a failed load and a fresh install are " +
                        "indistinguishable and adopting would destroy history you still hold " +
                        "(CONTRACT.md §5.8). Re-derive cursors with commit(), or rebuild the " +
                        "client with a working store.",
                    failure,
                )
            }
            cursorsLoaded = true
        }
        // Nothing can have changed before the load — every mutation waits for it — but should
        // anything have been held back, it is merged now and written at once.
        if (writer.isDirty && !cursors.frozen) writer.flushNow()
    }

    private fun decodeMessage(frame: ImFrame): ImMessage? = try {
        ImJson.decodeFromJsonElement(ImMessage.serializer(), frame.body?.data.orEmptyObject())
    } catch (failure: Exception) {
        logger.warn("dropped an undecodable evt.message frame", failure)
        null
    }

    /**
     * Time prefix plus randomness: sortable in a log, and unique enough that two devices of the
     * same user sending in the same millisecond cannot collide on the idempotency key.
     */
    private fun newClientMsgId(): String {
        val stamp = System.currentTimeMillis().toString(36)
        val noise = Random.nextLong(1L shl 48).toString(36)
        return "$stamp-$noise"
    }

    private companion object {
        /** Conversations per `conn.sync` page: the server's own default, and its clamp ceiling. */
        const val ResumePageSize = 200

        /** `MessageService.SyncAsync` clamps to this. Asking for more silently returns 500. */
        const val MsgSyncMaxLimit = 500L

        /** Extra `msg.sync` calls allowed beyond the arithmetic minimum, for hidden-row shortfalls. */
        const val RepairIterationSlack = 4

        /** 200 pages × 200 conversations. Past that, something is wrong with the server, not us. */
        const val MaxResumePages = 200

        /**
         * Refusals that neither settle a repair nor are retried on the same connection (CONTRACT.md
         * §7.3, "held for the SDK's own repair"): `1100`–`1102` (a fresh token cures them), `1201`
         * AppDisabled, `2101` AppSuspended and `2102` AppDeleted (an operator, a payment or a restore
         * within the protection period brings the application back, and its messages are still on
         * the server). Settling on any of them would step the cursors over those messages for good.
         * Numeric for 2101/2102 on purpose: the shared error table names them in no client SDK yet,
         * and the parity guard requires a code two SDKs name to be named by all five.
         *
         * 补洞的 held 码（契约 §7.3 一处定义）：1100–1102、1201、2101、2102——既不 settle、也不在本连接重试。
         */
        val RepairHeldCodes: Set<Int> = setOf(
            ImErrorCode.Unauthorized,
            ImErrorCode.TokenExpired,
            ImErrorCode.TokenInvalid,
            ImErrorCode.AppDisabled,
            2101,
            2102,
        )
    }
}
