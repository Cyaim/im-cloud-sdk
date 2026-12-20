import Foundation

/// The client applications actually use.
///
/// Beyond wrapping commands, this owns the two things every correct IM client must do and most
/// hand-rolled ones do not:
///
/// - **Ordering and gap repair.** It tracks the highest `seq` handed to the application per
///   conversation, notices when an arriving message skips a number, and pulls the missing range
///   with `msg.sync` *before* delivering. WebSocket delivery is at-most-once and unordered across a
///   reconnect; contiguous `seq` plus this repair loop is what turns that into a correct, ordered
///   conversation.
/// - **Cold start.** It keeps a second, durable cursor — what *you* have told it you stored — and
///   reports that one to the server, so a relaunch asks for what it missed instead of adopting the
///   server's newest `seq` and losing everything that arrived while the app was closed. See
///   ``commit(_:seq:)`` and ``ImCursorStore``; the rules are `sdk/CONTRACT.md` §5.
///
/// Everything the app observes comes out of an `AsyncStream`, and everything it calls is
/// `async`/`await`. There are no callbacks and no delegate to retain, so there is no thread to be
/// careful about and nothing to weakly capture:
///
/// ```swift
/// let im = ImClient(options: .init(
///     endpoint: URL(string: "wss://im.example.com")!,
///     appId: "your-app-id",
///     token: await backend.imToken(),
///     deviceId: KeychainDeviceId.current,
///     userId: me.id,
///     cursorStore: try .applicationSupport(scope: .init(
///         endpoint: URL(string: "wss://im.example.com")!, appId: "your-app-id", userId: me.id
///     )),
///     tokenProvider: { await backend.imToken() }
/// ))
///
/// Task {
///     for await message in im.messages() {
///         try await store.append(message)          // durable
///         await im.commit(message.conversationId, seq: message.seq)
///     }
/// }
/// Task { for await state in im.states() { await banner.show(state) } }
///
/// try await im.connect()
/// _ = try await im.sendText("hello", to: .user("bob"))
/// ```
///
/// Delivery is **at-least-once**: a message you were handed but never committed comes back after a
/// cold start, and a gap repair can hand a message above the gap over a second time. Within one
/// process a reconnect does not replay what was already handed over. Be idempotent on `messageId`.
///
/// 客户端必须做、而多数自研客户端没做的两件事：按会话记录已见的最大 seq 以补洞，
/// 以及单独维护一份"应用已落库"的持久游标——冷启动上报的是后者，否则关闭期间的消息会被静默跳过。
public actor ImClient {

    /// The transport underneath. Public because an endpoint the typed surface has not caught up
    /// with is a normal situation, not a defect — see ``invoke(_:body:as:)``.
    public nonisolated let connection: ImConnection

    private let options: ImClientOptions

    /// The SDK's own runtime log: written here, read when the server asks this device for it.
    ///
    /// Exposed so an application can add its own lines — the ones that explain what the *user* was
    /// doing when it went wrong, which the SDK cannot see and which are usually the half that makes
    /// a log worth reading.
    /// 公开出来是为了让应用写自己的行：SDK 看不见用户当时在做什么，而那往往是让日志值得读的那一半。
    public let log: ImLogRecorder

    private let deviceLogs: ImDeviceLogs

    /// The application's warning sink, for the namespaces that need to report a swallowed failure.
    ///
    /// `options` is private and stays private — it carries credentials. This exposes the one member
    /// a namespace has any business reaching, so `im.push.clicked` can tell the app that a tap went
    /// uncounted through the same channel as every other warning instead of writing to stderr,
    /// which on iOS is a place nobody reads.
    /// options 保持私有（里面有凭据），这里只放开命名空间真正需要的那一个成员：
    /// 让「有一次点击没记上」经由与其余告警相同的通道抵达应用，而不是写进 iOS 上没人看的 stderr。
    /// `nonisolated` because it reads an immutable `let` on a `Sendable` type: there is no actor
    /// state to protect, and hopping onto the actor to fetch a closure would make a namespace await
    /// the client's mailbox just to file a warning — behind whatever send or sync is queued ahead of
    /// it. 读的是 Sendable 类型上的不可变 let，没有需要保护的 actor 状态；
    /// 为了取一个闭包而跳上 actor，等于让命名空间排在队列里那些发送/同步后面，只为记一条告警。
    nonisolated var warningSink: (@Sendable (String) -> Void)? { options.warningHandler }

    // MARK: Cursors

    /// Highest `seq` handed to the application in **this process**, per conversation.
    ///
    /// In memory only. Used for gap detection and duplicate suppression, and reset to the baseline
    /// `max(committed, mark)` on every connect (CONTRACT §5.2(2)) so that a repair actually reaches
    /// the application instead of being dropped as duplicate by the very cursor that was too far
    /// ahead — and so that what was handed over is not handed over again merely because the socket
    /// reconnected.
    private var delivered: [String: Int64] = [:]

    /// Highest `seq` the application has told us it has **durably stored**, per conversation.
    ///
    /// Written through to ``ImCursorStore``. This is the value reported in `convSeqs`, and the
    /// distinction from ``delivered`` is the whole of §5.2 — a callback returning means the message
    /// reached the app's memory, which is exactly the state a crash loses.
    private var committed: [String: Int64] = [:]

    /// What this process has received, per conversation, as a **contiguous** high-water mark.
    ///
    /// Memory only: never written to the store, never reported in `convSeqs`, and — unlike
    /// ``delivered`` — not cleared by the reconnect reset. It is the baseline for a conversation the
    /// application has been shown but has never committed (no entry, or an entry of 0), which the
    /// server never reports a gap for (CONTRACT §5.2). Absent and 0 are different statements and are
    /// never collapsed into one default: absent means the first seq received starts the mark, 0 means
    /// everything from 1 is owed.
    ///
    /// 本进程已收到的连续高水位：只在内存、不写存储、不进 convSeqs，也不被重连的重置清掉。
    /// 「没有记录」与「记录为 0」不合成同一个默认值。
    private var received: [String: Int64] = [:]

    /// Largest `ConversationView.updatedAt` from a completed `conn.sync` run.
    private var conversationCursor: Int64 = 0

    private var cursorsLoaded = false

    /// Set when the store handed back another account's cursors and they were discarded (§5.3).
    private var foreignScopeRejected = false

    /// False after ``ImCursorStore/load()`` threw. No adoption, no cursor advance, for the whole
    /// session — see §5.8 and ``ImSessionEvent/cursorStoreUnavailable(_:)``.
    private var cursorsUsable = true

    private var saveIsPending = false
    private var flushTask: Task<Void, Never>?

    /// The tail of the cursor-write chain. Every write waits for the one before it and takes its
    /// snapshot only when it runs, so two writes can never be in flight together and an older
    /// snapshot can never land after a newer one (see ``flushCursors()``).
    ///
    /// 游标写的串行链尾：每次写先等前一次写完、执行时才取快照，旧快照永远不会后落地。
    private var cursorWrites: Task<Void, Never>?

    private var warnedAboutVolatileStore = false

    /// True once ``loadCursorsIfNeeded()`` has finished — succeeded, failed, or refused a foreign
    /// snapshot. Until then nothing is written: a commit made before the first connect (an
    /// application re-deriving its cursors) would otherwise write a snapshot holding only that one
    /// entry over a store that holds every other conversation's position (CONTRACT §5.2(4), P9).
    ///
    /// 加载完成之前不写存储：否则连接前的一次 commit 会用只含它一条的快照盖掉存储里其余会话的位置。
    private var cursorsLoadFinished = false

    /// Consecutive failed saves, for the write retry's backoff (CONTRACT §5.5).
    private var cursorWriteFailures = 0

    /// Set by ``disconnect()``: from then on a failed save is not retried on a timer. A client that is
    /// gone must not write its old snapshot over what a newer client on the same store wrote, or back
    /// into a store the application cleared on logout (P10).
    private var cursorWritesStopped = false

    /// Set by ``disconnect()``: from then on no repair retry is armed. A repair the disconnect cut
    /// short (its lane task cancelled) fails with a `CancellationError`, which reads as "retry" — and
    /// may do so while the socket still looks open, after the retries were already dropped.
    private var repairRetriesStopped = false

    /// Commits the application asked for that are above the mark, held until it reaches them
    /// (CONTRACT §5.2(4), rule E). Memory only.
    ///
    /// 高于 mark 的提交先记下，mark 追上之后整笔落下。
    private var pendingCommits: [String: Int64] = [:]

    // MARK: Same-connection repair retry (CONTRACT §5.10)

    /// One conversation's pending retry. One entry per conversation: a second failure while one is
    /// pending only raises its `toSeq`.
    private struct RepairRetry {
        /// Identifies this entry, so a timer that fires for a replaced or dropped entry does nothing.
        let id: UInt64
        /// 1-based number of the retry this entry will run next; also the failed attempts so far.
        var attempt: Int
        /// Highest `toSeq` of the failed repairs folded into this entry.
        var toSeq: Int64
        /// The socket it belongs to (``ImConnection/sessionGeneration``); a retry never outlives it.
        let epoch: UInt64
        /// The pending timer, or nil while the retry waits on (or runs on) the work lane.
        var handle: (any ImRepairTimerHandle)?
        /// The most recent failure, for the one report at the backoff ceiling.
        var lastError: (any Error)?
        /// Whether this entry has reported reaching the 30 s ceiling — once per entry.
        var reportedCeiling: Bool
    }

    private enum RepairOutcome: Sendable {
        /// The server answered the window in full, it was declined as oversized, or it was refused
        /// with a terminal code (handled exactly as oversized). Nothing is owed.
        case settled
        /// A retryable code or a transport failure: retried on this connection with backoff.
        case retry
        /// A held code (§7.3): neither settled nor retried here — the next `conn.sync` run takes it.
        case held
    }

    /// Refusals that neither settle a repair nor are retried on the same connection (CONTRACT §7.3,
    /// "held for the SDK's own repair" — the one definition): `1100`–`1102` (a fresh token cures
    /// them), `1201` AppDisabled, `2101` AppSuspended, `2102` AppDeleted (an operator, a payment or a
    /// restore brings the application back, and its messages are still on the server). Numeric on
    /// purpose, as in TypeScript: `2101` / `2102` are named in no client SDK's error table yet, and
    /// the parity guard requires a code two SDKs name to be named by all five.
    ///
    /// 补洞的 held 码（契约 §7.3 一处定义）：1100–1102、1201、2101、2102——既不 settle，也不在本连接重试。
    private static let repairHeldCodes: Set<Int> = [1100, 1101, 1102, 1201, 2101, 2102]

    private var repairRetries: [String: RepairRetry] = [:]
    private var lastRepairError: [String: any Error] = [:]
    private var nextRepairRetryId: UInt64 = 0

    // MARK: Push

    private var pushToken: CachedPushToken?
    private var pushEverRegistered = false
    private var warnedAboutUnregisteredPush = false

    /// The (socket, token) pair the last successful `push.register` covered.
    ///
    /// Registration is required on every connect and on every token change — and on exactly those.
    /// Without this pair the two triggers race after a connect: the state pump is a step behind the
    /// `connect()` that woke the caller, so an app that sets its token immediately afterwards
    /// registers once itself and once more when the pump catches up.
    private var pushRegisteredFor: PushRegistrationMark?

    private struct PushRegistrationMark: Sendable, Hashable {
        var session: UInt64
        var token: String
    }

    private struct CachedPushToken: Sendable, Hashable {
        var provider: String
        var token: String
        var language: String?
    }

    // MARK: Plumbing

    private nonisolated let messageHub = Broadcaster<ImMessage>()
    private nonisolated let sessionHub = Broadcaster<ImSessionEvent>()

    /// One serial lane for everything that touches a cursor.
    ///
    /// Pushes arrive on one task and reconnects trigger a resume on another, and both repair gaps.
    /// Being an actor keeps that memory-safe but not *correct*: two repairs interleaving at their
    /// `await` points can deliver seq 8 before seq 7. Funnelling both through one queue with one
    /// consumer means the ordering guarantee this class exists for holds by construction rather
    /// than by review — and it is also what satisfies §5.10's "do not run two repairs for one
    /// conversation concurrently", without a per-conversation lock.
    private nonisolated let work: AsyncStream<Work>
    private nonisolated let workContinuation: AsyncStream<Work>.Continuation

    private var pumps: [Task<Void, Never>] = []
    private var isStarted = false

    private enum Work: Sendable {
        case incoming(ImMessage)
        case resume
        case sent(conversationId: String, seq: Int64)
        /// A same-connection repair retry whose timer fired (CONTRACT §5.10). On the lane, so it never
        /// runs concurrently with another repair of the conversation.
        case retryRepair(conversationId: String, retryId: UInt64)
    }

    // MARK: - Init

    public init(options: ImClientOptions) {
        self.connection = ImConnection(options: options)
        self.options = options

        let lane = ImClient.makeWorkLane()
        self.work = lane.stream
        self.workContinuation = lane.continuation

        let recorder = ImLogRecorder(store: options.logStore, warningHandler: options.warningHandler)
        self.log = recorder
        self.deviceLogs = ImDeviceLogs(connection: connection, log: recorder, deviceId: options.deviceId)
    }

    /// Builds a client around an already-configured connection. Useful in tests and in apps that
    /// want to hold the transport themselves. The cursor store and the repair limits come from the
    /// options the connection was built with.
    public init(connection: ImConnection) {
        self.connection = connection
        self.options = connection.options

        let lane = ImClient.makeWorkLane()
        self.work = lane.stream
        self.workContinuation = lane.continuation

        let recorder = ImLogRecorder(store: connection.options.logStore, warningHandler: connection.options.warningHandler)
        self.log = recorder
        self.deviceLogs = ImDeviceLogs(connection: connection, log: recorder, deviceId: connection.options.deviceId)
    }

    /// The stream is unbounded because dropping work is never the right answer here: a discarded
    /// `.incoming` is a message the user never sees, and a discarded `.resume` is a conversation
    /// that stays behind until the next reconnect.
    private static func makeWorkLane() -> (stream: AsyncStream<Work>, continuation: AsyncStream<Work>.Continuation) {
        var continuation: AsyncStream<Work>.Continuation? = nil
        let stream = AsyncStream<Work>(bufferingPolicy: .unbounded) { continuation = $0 }

        // The build closure above runs synchronously, so this is never nil.
        return (stream, continuation!)
    }

    // MARK: - Namespaces

    /// `conn.*` — session lifecycle.
    public nonisolated var conn: ImConnNamespace { ImConnNamespace(connection: connection) }

    /// `msg.*` — send, sync, history, recall, reactions.
    public nonisolated var msg: ImMsgNamespace { ImMsgNamespace(connection: connection, client: self) }

    /// `conv.*` — the conversation list and its per-user state.
    public nonisolated var conv: ImConvNamespace { ImConvNamespace(connection: connection) }

    /// `user.*` — profiles and presence.
    public nonisolated var user: ImUserNamespace { ImUserNamespace(connection: connection) }

    /// `media.*` — upload tickets and signed download links.
    public nonisolated var media: ImMediaNamespace { ImMediaNamespace(connection: connection) }

    /// `push.*` — offline push registration. See ``ImPushNamespace/setToken(provider:token:language:)``.
    public nonisolated var push: ImPushNamespace { ImPushNamespace(connection: connection, client: self) }

    /// `friend.*` — contacts, requests and the blocklist.
    public nonisolated var friend: ImFriendNamespace { ImFriendNamespace(connection: connection) }

    /// `group.*` — group lifecycle and membership.
    public nonisolated var group: ImGroupNamespace { ImGroupNamespace(connection: connection) }

    /// `moderation.*` — reporting a user or a message. The other half of ``friend``'s blocklist.
    public nonisolated var moderation: ImModerationNamespace { ImModerationNamespace(connection: connection) }

    /// `diag.*` — this device's half of troubleshooting.
    ///
    /// **Ordinary applications never call these.** The client drives both: it asks once after every
    /// connect and answers whatever is waiting. They are typed because this SDK's rule is that every
    /// endpoint has a typed method — a capability reachable only through ``invoke(_:body:as:)`` is
    /// one a support engineer cannot find. See `ADR-003` for why the log store belongs to you.
    /// 一般应用不会调用它们：客户端自己驱动。类型化是因为「每个端点都有类型化方法」是本 SDK 的规矩。
    public nonisolated var diag: ImDiagNamespace { ImDiagNamespace(connection: connection) }

    /// `desk.*` — the customer-service desk (T4): a customer asking for a person and rating them, an
    /// agent taking, transferring and closing sessions. The conversation itself is an ordinary chat;
    /// see ``ImDeskNamespace``.
    public nonisolated var desk: ImDeskNamespace { ImDeskNamespace(connection: connection) }

    /// `room.*` — chat rooms (T4). Their messages carry seq 0 and never touch a cursor or the gap
    /// repair; see ``ImRoomNamespace``.
    public nonisolated var room: ImRoomNamespace { ImRoomNamespace(connection: connection) }

    /// `keys.*` — the end-to-end encryption key directory (T4). The SDK moves opaque public-key
    /// strings and performs no cryptography; `keys.claim` consumes a one-time prekey. See
    /// ``ImKeysNamespace``.
    public nonisolated var keys: ImKeysNamespace { ImKeysNamespace(connection: connection) }

    // MARK: - Streams

    /// Every message, in `seq` order per conversation, gaps already repaired.
    ///
    /// Each call returns an independent stream, so a conversation view and a badge counter can each
    /// have one. The buffer is unbounded because dropping is not an option: the entire point of the
    /// repair loop is that the application sees every `seq`.
    ///
    /// Call ``commit(_:seq:)`` once the message is durably in your own store. Until you do, the
    /// message is delivered again after a reconnect — which is the correct trade, and why you must
    /// be idempotent on `messageId`.
    ///
    /// Chat-room messages come through here too, and are the exception: `seq` **0**,
    /// `conversationId` `r_<roomId>`, delivered the moment they arrive — ahead of the repair lane, so
    /// never behind another conversation's repair — never repaired, never deduplicated by seq, and
    /// never to be committed: a room has no range to repair (see ``ImRoomNamespace``).
    ///
    /// A finished stream (`msg.streamComplete`) arrives here as the ordinary message it was stored
    /// as, with a real seq, and goes through cursors and repair like any other. Its pieces never do:
    /// they are on ``streamEvents()``.
    public nonisolated func messages() -> AsyncStream<ImMessage> {
        messageHub.subscribe()
    }

    /// Everything the SDK needs to tell you that is neither a message nor a connection state:
    /// a conversation it declined to backfill, a cursor store it could not read, a push token it is
    /// holding but has never registered.
    ///
    /// Consume this. Every case in ``ImSessionEvent`` exists because the alternative is a hole
    /// nobody is told about.
    public nonisolated func sessionEvents() -> AsyncStream<ImSessionEvent> {
        sessionHub.subscribe()
    }

    /// Connection lifecycle, starting with the current value.
    public nonisolated func states() -> AsyncStream<ConnectionState> {
        connection.states()
    }

    /// Kicks — including the one the SDK synthesises from a close reason when the gateway dies
    /// before its `conn.kick` push lands.
    ///
    /// Consume this. "Signed in on another device" is a sentence only the app can say, and this is
    /// the only place it is said.
    public nonisolated func kicks() -> AsyncStream<KickEvent> {
        events(.kick, as: KickEvent.self)
    }

    /// Any other server event, decoded.
    ///
    /// ```swift
    /// for await typing in im.events(.typing, as: TypingEvent.self) { … }
    /// ```
    ///
    /// A payload that does not decode is skipped rather than ending the stream: a gateway that adds
    /// a field must not be able to stop an app that has not been rebuilt for it.
    public nonisolated func events<Payload: Decodable & Sendable>(
        _ target: PushTarget,
        as type: Payload.Type
    ) -> AsyncStream<Payload> {
        let frames = connection.events(for: target)

        return AsyncStream(Payload.self, bufferingPolicy: .unbounded) { continuation in
            let pump = Task {
                for await frame in frames {
                    if let payload: Payload = frame.decodedData() {
                        continuation.yield(payload)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in pump.cancel() }
        }
    }

    /// `evt.desk`, decoded: what happened to a desk session, or to this agent's workbench.
    ///
    /// Not an endpoint, so it lives here rather than on ``desk``. Frames arrive for **agents**; a
    /// customer's half of the desk is the 1801–1807 notices in ``messages()``, read with
    /// ``DeskNotification/read(_:)``. A frame whose `event` this build does not know does not decode,
    /// and is skipped rather than delivered half-built.
    ///
    /// 坐席侧的 evt.desk。event 不认识的帧解不开，在这里被跳过，而不是半成品地交给应用。
    public nonisolated func deskEvents() -> AsyncStream<DeskEvent> {
        events(.desk, as: DeskEvent.self)
    }

    /// The `room.*` events — mutes, kicks, a room destroyed — out of `evt.system`.
    ///
    /// A separate reader of that target from the device-log handler, and it takes only the events
    /// whose name starts `room.`: everything else on `evt.system` belongs to someone else and is left
    /// alone. A `room.*` name this build does not know is delivered rather than dropped (see
    /// ``RoomEvent``). Not an endpoint, so it lives here rather than on ``room``.
    ///
    /// evt.system 的另一个读者，只取名字以 room. 开头的事件；其余的属于别人，不碰。
    public nonisolated func roomEvents() -> AsyncStream<RoomEvent> {
        let frames = connection.events(for: .system)

        return AsyncStream(RoomEvent.self, bufferingPolicy: .unbounded) { continuation in
            let pump = Task {
                for await frame in frames {
                    if let event = RoomEvent.fromSystemData(frame.body?.data) {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in pump.cancel() }
        }
    }

    /// `evt.stream`, decoded: the opening, the pieces and the end of every stream in a conversation
    /// this user is in — an AI assistant typing out a reply. Feed it to `assemble()` (or a
    /// ``StreamAssembler``) to get the text to draw.
    ///
    /// **These frames are not messages and never touch a cursor.** They have no seq, are pushed to
    /// online devices only, may be shed under load and are never resent: a missing index stays
    /// missing. This is the only reader of `evt.stream` in the SDK, so nothing here reaches
    /// ``messages()``, a cursor, the gap repair or `msg.sync`. The stream that completes arrives on
    /// ``messages()`` as an ordinary stored message, with a real seq, through the ordinary path —
    /// that, not these frames, is what to keep. The terminal frame and that message can arrive in
    /// either order; match them by ``StreamEvent/messageId``.
    ///
    /// A frame this build cannot read (not an object, no stream id) is dropped here. Not an endpoint,
    /// so it lives here rather than on ``msg``.
    ///
    /// 这些帧不是消息、不碰游标：没有 seq，只投在线设备，可能被丢弃，永不重发。完成的流作为一条普通消息、带真 seq
    /// 经普通路径从 messages() 到来——要留下的是它。终止帧与那条消息的先后不保证，按 messageId 对上。
    public nonisolated func streamEvents() -> AsyncStream<StreamEvent> {
        let frames = connection.events(for: .stream)

        return AsyncStream(StreamEvent.self, bufferingPolicy: .unbounded) { continuation in
            let pump = Task {
                for await frame in frames {
                    if let event = StreamEvent.fromData(frame.body?.data) {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in pump.cancel() }
        }
    }

    /// Raw frames for a target, for payloads the SDK does not model.
    public nonisolated func frames(for target: PushTarget) -> AsyncStream<ImFrame> {
        connection.events(for: target)
    }

    // MARK: - Lifecycle

    /// Connects, and returns once the socket is usable.
    ///
    /// Cursors are loaded from ``ImClientOptions/cursorStore`` before the socket opens, and
    /// subscriptions are wired up before it too, so neither the first `conn.sync` nor the gateway's
    /// post-connect burst can land before the client knows what this device already holds.
    public func connect() async throws {
        await loadCursorsIfNeeded()
        // Whatever was committed before the load (an application re-deriving its cursors) has been
        // merged with the snapshot by now, and is written at once rather than waiting for a debounce.
        await flushCursors()
        start()
        try await connection.connect()
    }

    /// Closes for good. Ends every stream, fails every in-flight request, stops reconnecting.
    ///
    /// **This does not unregister for push, and must not** — a dead socket is precisely the state
    /// offline push exists to serve. Logging out is ``logout()``, which unregisters first.
    ///
    /// Not optional: a live client's pump tasks hold it, so a client that is dropped without this
    /// call keeps reconnecting for the lifetime of the process. On iOS you do **not** need it when
    /// the app goes to the background — see ``enterForeground()`` and ``enterBackground()``.
    public func disconnect() async {
        for pump in pumps { pump.cancel() }
        pumps.removeAll()
        isStarted = false

        // The socket the pending repair retries were for is going away; the next run of a new client
        // takes over (CONTRACT §5.10). Stopped first: a repair cut short by the pump cancellation
        // above fails as "retry" and must not arm a timer after this drop.
        repairRetriesStopped = true
        dropRepairRetries()

        // One last write, tried once and reported as usual if it fails — but never retried on a timer
        // after this point (P10).
        cursorWritesStopped = true
        flushTask?.cancel()
        flushTask = nil
        await flushCursors()

        workContinuation.finish()
        await connection.close()
        messageHub.finish()
        sessionHub.finish()
    }

    /// Signs this device out: `push.unregister` **first**, then ``disconnect()``.
    ///
    /// The order is the whole point. After the socket closes the SDK has no authenticated channel
    /// and cannot remove the token at all, and a token left registered means the user keeps getting
    /// notifications for an account they signed out of. If the client dies without getting here —
    /// force-quit, crash, uninstall — only the tenant backend can clean up, with
    /// `DELETE /v1/users/{userId}/push-tokens/{deviceId}`.
    ///
    /// Best effort by design: an unregister that fails must not stop a logout.
    ///
    /// 顺序即全部意义：socket 一关就再也没有可鉴权的通道去摘掉 token。
    public func logout() async {
        try? await connection.execute("push.unregister")
        pushToken = nil
        pushEverRegistered = false
        pushRegisteredFor = nil
        // The received mark belongs to this account's session and is never persisted; it must not
        // make another account's conversations look known.
        received.removeAll()
        pendingCommits.removeAll()
        await disconnect()
    }

    /// The one call to make when the app returns to the foreground.
    ///
    /// iOS suspends the process, and a suspended process has no socket: the OS tears it down within
    /// seconds or minutes, keeps delivering pushes on your behalf, and hands the app back a
    /// connection object that may look fine and carry nothing. This skips whatever backoff is being
    /// waited out, and probes a nominally-open socket immediately instead of waiting up to a
    /// heartbeat interval to find out it is dead. Everything the client missed is then repaired by
    /// the resume that follows the reconnect.
    ///
    /// ```swift
    /// .onChange(of: scenePhase) { _, phase in
    ///     switch phase {
    ///     case .active: Task { await im.enterForeground() }
    ///     case .background: Task { await im.enterBackground() }
    ///     default: break
    ///     }
    /// }
    /// ```
    public nonisolated func enterForeground() async {
        await connection.enterForeground()
    }

    /// ``enterForeground()`` for a synchronous context, such as
    /// `applicationWillEnterForeground(_:)`. Fire and forget.
    public nonisolated func enterForegroundNow() {
        Task { await self.enterForeground() }
    }

    /// Flushes pending cursor commits. Call it on the platform's suspend signal.
    ///
    /// The socket does not need closing when you background — doing that only makes the next
    /// foreground slower — but a debounced commit that has not reached the store yet does need
    /// writing, because the process may not be resumed.
    public func enterBackground() async {
        await flushCursors()
    }

    // MARK: - Cursors

    /// Tells the SDK that everything up to `seq` in this conversation is **durably stored** by the
    /// application.
    ///
    /// This is the value reported to the server on the next connect, so calling it is what makes a
    /// cold start ask for the right range. Monotonic: a lower `seq` is ignored, not an error, which
    /// is what lets an application re-derive cursors from its own database and hand them back in
    /// any order after a store failure.
    ///
    /// Call it **after** your write commits, never from inside the delivery callback before the
    /// write. A callback returning means the message reached memory; inferring durability from that
    /// is how you get a cursor that is confidently wrong.
    ///
    /// 落库之后再调用。回调返回只代表消息进了内存，而进程崩溃丢的正是这部分。
    ///
    /// A seq of 0 or below is ignored by the same guard: nothing at seq 0 was ever stored, and a
    /// chat-room message (`seq` 0, `r_<roomId>`) committed by an application that commits everything
    /// it stores must not register the room as a conversation and send it in every `conn.sync`.
    ///
    /// **Never past a hole** (CONTRACT §5.2(4), rule E). A commit above what this process received
    /// contiguously is held, and lands — whole — when the hole below it has been repaired; until then
    /// the stored and reported value does not move at all. Without this, a failed repair whose later
    /// messages were handed over and committed, followed by a crash, cold-starts from above the hole
    /// and the hole is lost for good. For a conversation the SDK has no record of at all (no stored
    /// entry, nothing received — say, before the first ``connect()``), the commit establishes the
    /// position and the next `conn.sync` run repairs from above it; nothing is written to the store
    /// before it has been loaded.
    ///
    /// 提交不越过洞：高于连续已收到的提交先记下，洞补上之后整笔落下。没有任何记录的会话，commit 直接确立位置。
    public func commit(_ conversationId: String, seq: Int64) {
        guard seq > (committed[conversationId] ?? 0) else { return }

        guard let mark = receivedBase(conversationId) else {
            // No record at all — no snapshot entry, nothing received by this process. There is no mark
            // for the commit to be above and no hole the SDK knows of, so it establishes the position
            // the way an adoption does. Holding it instead would let the resume run treat the
            // conversation as first sight, adopt the server's `maxSeq` and drop everything between.
            // 没有任何记录：直接确立位置（像一次采纳），不挂起。
            committed[conversationId] = seq
            if seq > (delivered[conversationId] ?? 0) {
                delivered[conversationId] = seq
            }
            pendingCommits[conversationId] = nil
            scheduleSave()
            return
        }

        if seq > mark {
            if seq > (pendingCommits[conversationId] ?? 0) {
                pendingCommits[conversationId] = seq
            }
            return
        }

        committed[conversationId] = seq
        if seq >= (pendingCommits[conversationId] ?? 0) {
            pendingCommits[conversationId] = nil
        }
        scheduleSave()
    }

    /// Commits several conversations at once, for an application that batches its writes.
    public func commit(_ cursors: [String: Int64]) {
        for (conversationId, seq) in cursors {
            commit(conversationId, seq: seq)
        }
    }

    /// Highest `seq` handed to the application for a conversation in this process, or 0.
    public func highestSeq(in conversationId: String) -> Int64 {
        delivered[conversationId] ?? 0
    }

    /// Highest `seq` the application has committed for a conversation, or 0. This is what
    /// `conn.sync` reports.
    public func committedSeq(in conversationId: String) -> Int64 {
        committed[conversationId] ?? 0
    }

    /// Highest `seq` this process has received **without a hole below it**, or 0 when it has none.
    /// Memory only; not reset on reconnect. Internal: it exists for the tests of CONTRACT §5.2.
    func receivedSeq(in conversationId: String) -> Int64 {
        received[conversationId] ?? 0
    }

    /// A commit still waiting for the mark (CONTRACT §5.2(4)), or 0. Internal: for the tests.
    func pendingCommitSeq(in conversationId: String) -> Int64 {
        pendingCommits[conversationId] ?? 0
    }

    /// The snapshot as it stands right now — what would be written if the store were flushed,
    /// stamped with whose cursors these are.
    public func cursorSnapshot() -> ImCursorSnapshot {
        ImCursorSnapshot(
            convSeqs: committed,
            conversationCursor: conversationCursor,
            scope: options.cursorScope.key
        )
    }

    /// True when the store held cursors for a different `(host, appId, userId)` and the SDK
    /// discarded them rather than replaying another account's position into this one (§5.3).
    ///
    /// Worth surfacing: it means this account re-downloads, and it means the store is shared across
    /// logins where it should be keyed per account with ``ImCursorScope/storageKey``.
    public var didRejectForeignCursors: Bool { foreignScopeRejected }

    /// True when the SDK is refusing to move cursors because ``ImCursorStore/load()`` failed.
    ///
    /// While this is false the SDK adopts nothing, advances nothing on its own, and writes nothing
    /// back to the store — it will not overwrite a file that may still be recoverable. Your own
    /// ``commit(_:seq:)`` still works and still drives `convSeqs`, which is the intended recovery:
    /// re-derive the cursors from your message store, commit them, then call ``resync()``.
    public var isCursorStoreUsable: Bool { cursorsUsable }

    /// Runs a `conn.sync` pass again, right now.
    ///
    /// Queued behind whatever is already on the delivery lane, so it cannot reorder messages. The
    /// case it exists for is recovery after ``ImSessionEvent/cursorStoreUnavailable(_:)``: the
    /// application re-derives its cursors, commits them, and asks for the repair that the failed
    /// load made impossible the first time.
    public func resync() {
        workContinuation.yield(.resume)
    }

    /// Seeds cursors held somewhere other than the ``ImCursorStore``.
    ///
    /// Predates ``ImCursorStore`` and stays for apps that keep cursors in their own database — it
    /// is the same thing ``commit(_:)`` does, plus the conversation cursor. Both values are
    /// merged with whatever the store loaded, taking the larger, so calling it before or after
    /// ``connect()`` gives the same answer.
    ///
    /// > Deprecated for 2.0. Prefer an ``ImCursorStore`` and ``commit(_:seq:)``: a store is loaded
    /// > by the SDK at the right moment, whereas a `seed` that the integrator forgets to call is
    /// > indistinguishable from a fresh install, which is the failure mode this whole area exists
    /// > to prevent.
    public func seed(_ cursors: [String: Int64], conversationCursor: Int64 = 0) {
        // Through `commit`, so a seed obeys the same rules (CONTRACT §5.2(4)): it establishes the
        // position of a conversation with no record, and never carries a known one over a hole.
        for (conversationId, seq) in cursors {
            commit(conversationId, seq: seq)
        }

        self.conversationCursor = max(self.conversationCursor, conversationCursor)
    }

    private func loadCursorsIfNeeded() async {
        guard !cursorsLoaded else { return }
        cursorsLoaded = true
        // `cursorsLoaded` is set on the way in, so it cannot say "the load is over": a write before
        // that point would replace the stored snapshot with whatever little is in memory (P9).
        defer { cursorsLoadFinished = true }

        // Not asked of the store: only the SDK's own in-memory store is volatile, because a store
        // that could declare itself volatile could also switch this warning off.
        if options.cursorStore.isVolatile, !warnedAboutVolatileStore {
            warnedAboutVolatileStore = true
            ImLog.warn(
                "cursors are not being persisted (ImCursorStore.inMemory()). Every message that "
                    + "arrives while this process is not running will be skipped on the next launch. "
                    + "See sdk/CONTRACT.md §5.3.",
                using: options.warningHandler
            )
            sessionHub.yield(.cursorsNotPersisted)
        }

        do {
            let snapshot = try await options.cursorStore.load()

            // The account-switch guarantee, §5.3. The snapshot carries the identity the SDK
            // stamped on it, so a store that does nothing to keep two accounts apart still cannot
            // hand one user the other's position. The worst a shared store can do is cost the
            // earlier account a re-download — loud, logged and recoverable; inherited cursors are
            // silent, permanent, and look exactly like a working client.
            // 快照自带身份：即使存储没有按账号隔离，也不会把上一个账号的游标交给下一个账号。
            let mine = options.cursorScope.key
            if let stamped = snapshot.scope, stamped != mine {
                foreignScopeRejected = true
                ImLog.warn(
                    "the cursor store holds cursors for '\(stamped)' but this session is "
                        + "'\(mine)'; starting clean rather than replaying another account's "
                        + "position. Key the store per account with ImCursorScope.storageKey. "
                        + "See sdk/CONTRACT.md §5.3.",
                    using: options.warningHandler
                )
                return
            }

            // Merged rather than assigned, so an app that also calls `seed(_:)` — or that commits
            // before the first connect — cannot have its value silently replaced by an older one.
            //
            // An entry of 0 is merged too, and that is not a formality: "this conversation is known
            // and we hold nothing of it" is a different statement from "we have never heard of this
            // conversation", and only the second one may adopt.
            for (conversationId, seq) in snapshot.convSeqs {
                guard let existing = committed[conversationId] else {
                    committed[conversationId] = seq
                    continue
                }
                if seq > existing { committed[conversationId] = seq }
            }
            for (conversationId, seq) in committed where seq > (delivered[conversationId] ?? 0) {
                delivered[conversationId] = seq
            }
            conversationCursor = max(conversationCursor, snapshot.conversationCursor)
        } catch {
            // A failed load and a fresh install look identical to the adoption branch, and adopting
            // on a failed load destroys history sitting intact in the application's own database.
            // So: surface it, adopt nothing, advance nothing, for the rest of the session.
            cursorsUsable = false

            let failure = (error as? ImError) ?? ImError(
                code: .internalError,
                message: "cursor store load failed: \(error)"
            )

            ImLog.warn(
                "could not load cursors (\(failure.message)). No cursor will be adopted or advanced "
                    + "this session; re-derive them from your own store with commit(_:seq:). "
                    + "See sdk/CONTRACT.md §5.8.",
                using: options.warningHandler
            )
            sessionHub.yield(.cursorStoreUnavailable(failure))
        }
    }

    /// Coalesces ordinary commits. Adoption never comes through here — see ``flushCursors()``.
    ///
    /// The asymmetry is deliberate: **a lost debounced commit costs one duplicate delivery; a lost
    /// adoption write costs silent permanent data loss.** That is why one is allowed to be lossy
    /// and the other is not.
    private func scheduleSave() {
        saveIsPending = true
        guard flushTask == nil else { return }

        let interval = options.cursorFlushInterval

        flushTask = Task { [weak self] in
            if interval > .zero {
                do { try await Task.sleep(for: interval) } catch { return }
            }
            await self?.flushIfPending()
        }
    }

    private func flushIfPending() async {
        flushTask = nil
        guard saveIsPending else { return }
        await flushCursors()
    }

    /// Writes the snapshot now. Called before every `conn.sync`, after every adoption, on
    /// ``enterBackground()`` and on ``disconnect()``.
    ///
    /// Nothing is written before the store has been loaded (P9) — the change stays pending and
    /// ``connect()`` writes it right after the load has merged it with the snapshot.
    ///
    /// Writes are serialised through one chain (``cursorWrites``), and each takes its snapshot when it
    /// runs, not when it was asked for. ``ImCursorStore/save(_:)`` is a non-isolated `async` call, so
    /// the actor is free while it is out: without the chain an adoption flush, a write retry or the
    /// write on ``disconnect()`` could start a second save beside the first, and the older snapshot
    /// could land last — taking the adoption entry off the store with nothing marking it for a
    /// rewrite, so the next cold start adopts past whatever arrived offline. With it, a caller returns
    /// only once a snapshot at least as new as its own change has landed (or failed and is pending).
    ///
    /// 写串成一条链、执行时才取快照：调用方返回时，落地的最后一份快照一定包含它的改动（或已失败待重写）。
    private func flushCursors() async {
        let previous = cursorWrites
        let write = Task { [weak self] in
            if let previous { await previous.value }
            await self?.writeCursorsNow()
        }
        cursorWrites = write
        await write.value
    }

    /// One link of the chain: the actual write, with the snapshot taken now.
    private func writeCursorsNow() async {
        guard cursorsUsable, cursorsLoadFinished, saveIsPending else { return }
        saveIsPending = false

        do {
            try await options.cursorStore.save(cursorSnapshot())
            cursorWriteFailures = 0
        } catch {
            // Leave it pending, retry on a timer of our own, and say so (CONTRACT §5.5). "The next
            // flush retries" is not enough: a live first-sight adoption may be the only write for a
            // long time, and a process killed before any other write cold-starts with no entry,
            // adopts a newer `maxSeq` and loses what landed in between.
            // 写失败：保持待写、自己安排重试（不等下一次无关的写），并照样报出。
            saveIsPending = true
            cursorWriteFailures += 1

            let failure = ImError(
                code: .internalError,
                message: "cursor store save failed: \(error)",
                target: "im.cursorStore.save"
            )
            ImLog.warn("could not save cursors: \(error)", using: options.warningHandler)
            sessionHub.yield(.cursorStoreSaveFailed(failure))
            scheduleWriteRetry()
        }
    }

    /// After a failed write: try again after the debounce interval (1 s when that is zero), doubling
    /// per consecutive failure to 30 s, until a write succeeds. Shares ``flushTask`` with the
    /// debounce — a pending one already covers it. Never after ``disconnect()`` (P10).
    private func scheduleWriteRetry() {
        guard !cursorWritesStopped, flushTask == nil else { return }

        let base = options.cursorFlushInterval > .zero ? options.cursorFlushInterval : .seconds(1)
        let doublings = min(max(cursorWriteFailures - 1, 0), 16)
        let delay = min(base * (1 << doublings), Duration.seconds(30))

        flushTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.flushIfPending()
        }
    }

    // MARK: - Push registration

    /// Hands the SDK this device's push token, and registers it.
    ///
    /// Call it from `didRegisterForRemoteNotificationsWithDeviceToken` and again whenever the
    /// vendor replaces the token. The SDK re-sends it on **every** connect after that, because a
    /// vendor may replace a token while the process is frozen and the server has no other way to
    /// learn it; re-registering an unchanged token costs no write server-side.
    ///
    /// ```swift
    /// func application(_ app: UIApplication,
    ///                  didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
    ///     Task { await im.push.setToken(deviceToken: token) }
    /// }
    /// ```
    @available(*, deprecated, message: "Use im.push.setToken(deviceToken:) — the token-cache pair is setToken/clearToken on the push namespace in all five SDKs. Removed in 2.0.")
    public func setPushToken(deviceToken: Data, provider: String = ImPushProvider.apns, language: String? = nil) async {
        await setPushTokenInternal(
            provider: provider,
            token: deviceToken.map { String(format: "%02x", $0) }.joined(),
            language: language
        )
    }

    /// ``setPushToken(deviceToken:provider:language:)`` for a token you already have as a string —
    /// an FCM token on a Catalyst build, say.
    @available(*, deprecated, message: "Use im.push.setToken(provider:token:language:). Removed in 2.0.")
    public func setPushToken(provider: String = ImPushProvider.apns, token: String, language: String? = nil) async {
        await setPushTokenInternal(provider: provider, token: token, language: language)
    }

    /// What ``ImPushNamespace/setToken(provider:token:language:)`` and the deprecated aliases both
    /// run. Kept off the public surface so there is one spelling of this in the SDK's API.
    func setPushTokenInternal(provider: String, token: String, language: String?) async {
        let replacement = CachedPushToken(provider: provider, token: token, language: language)
        guard replacement != pushToken else { return }

        pushToken = replacement
        pushEverRegistered = false

        // Immediately if connected; otherwise the cache is enough — the next connect sends it.
        // Never queued: registration is a normal request and obeys the not-connected rule.
        if await connection.currentState == .open {
            await registerPushIfNeeded()
        }
    }

    /// Forgets the cached token without unregistering it. For an app that is turning notifications
    /// off locally; ``logout()`` is what removes the registration server-side.
    @available(*, deprecated, message: "Use im.push.clearToken(). Removed in 2.0.")
    public func clearPushToken() {
        clearPushTokenInternal()
    }

    /// What ``ImPushNamespace/clearToken()`` and the deprecated alias both run.
    func clearPushTokenInternal() {
        pushToken = nil
        pushEverRegistered = false
        pushRegisteredFor = nil
    }

    /// True once a `push.register` has succeeded on this client.
    public var isPushRegistered: Bool { pushEverRegistered }

    private func registerPushIfNeeded() async {
        guard let cached = pushToken else { return }
        guard await connection.currentState == .open else { return }

        let mark = PushRegistrationMark(session: await connection.sessionGeneration, token: cached.token)
        guard mark != pushRegisteredFor else { return }

        // Claimed before the round trip, not after: the two triggers can both be in flight, and a
        // check that only records success lets both of them through.
        pushRegisteredFor = mark

        do {
            try await connection.execute("push.register", body: RegisterPushTokenRequest(
                provider: cached.provider,
                token: cached.token,
                language: cached.language ?? options.language
            ))

            pushEverRegistered = true
        } catch {
            // The claim is released so the next connect tries again rather than assuming this
            // device is registered when it is not.
            pushRegisteredFor = nil

            let failure = error as? ImError

            // One warning, once. A device holding a token it never registered is indistinguishable
            // from a broken push provider, and that misdiagnosis costs a support cycle every time.
            if !warnedAboutUnregisteredPush {
                warnedAboutUnregisteredPush = true
                ImLog.warn(
                    "push.register failed (\(failure?.description ?? "\(error)")). This device holds "
                        + "a \(cached.provider) token that is not registered, so it will receive no "
                        + "offline notifications. See sdk/CONTRACT.md §6.",
                    using: options.warningHandler
                )
            }

            sessionHub.yield(.pushTokenNotRegistered(provider: cached.provider, lastError: failure))
        }
    }

    // MARK: - Messaging

    /// Sends a message and returns the server's receipt.
    ///
    /// Holding the returned ``SendMessageResult`` means the message is persisted: `seq` is only
    /// issued after the write. If this throws ``ImError`` with ``ImError/isRetryable``, send the
    /// *same* ``MessageDraft`` again — its `clientMsgId` is what makes the retry idempotent, and a
    /// duplicate comes back as the original result with `deduplicated == true` rather than as a
    /// second message.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.send(_:)`.
    @discardableResult
    public func send(_ draft: MessageDraft) async throws -> SendMessageResult {
        try await msg.send(draft.request)
    }

    /// Text shorthand for the overwhelmingly common case.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.send(.text(_:to:))`.
    @discardableResult
    public func sendText(_ text: String, to target: MessageTarget) async throws -> SendMessageResult {
        try await send(.text(text, to: target))
    }

    /// Pages backwards through history.
    ///
    /// - Parameter beforeSeq: exclusive upper bound; `nil` starts at the newest message.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.history(_:)`.
    public func history(
        of conversationId: String,
        before beforeSeq: Int64? = nil,
        limit: Int = 20
    ) async throws -> Page<ImMessage> {
        try await msg.history(HistoryRequest(conversationId: conversationId, beforeSeq: beforeSeq, limit: limit))
    }

    /// Pulls an explicit range. Moves no cursor — this is the raw endpoint, and the gap-repair loop
    /// has its own path through it.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.sync(_:)`, which also reports `hasMore`.
    public func sync(
        _ conversationId: String,
        from fromSeq: Int64,
        to toSeq: Int64,
        ascending: Bool = true
    ) async throws -> [ImMessage] {
        let span = max(toSeq - fromSeq + 1, 1)

        return try await msg.sync(SyncMessagesRequest(
            conversationId: conversationId,
            fromSeq: fromSeq,
            toSeq: toSeq,
            limit: Int(min(span, 500)),
            ascending: ascending
        )).messages
    }

    /// Recalls a message. The recall is itself an event: peers get `evt.messageUpdate`, not a
    /// deletion, so a UI can replace the bubble in place instead of leaving a hole in the list.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.recall(_:)`.
    public func recall(_ messageId: Int64, in conversationId: String, reason: String? = nil) async throws {
        try await msg.recall(RecallMessageRequest(
            conversationId: conversationId,
            messageId: messageId,
            reason: reason
        ))
    }

    /// Adds or removes an emoji reaction.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.react(_:)`.
    public func react(
        _ emoji: String,
        to messageId: Int64,
        in conversationId: String,
        add: Bool = true
    ) async throws {
        try await msg.react(ReactRequest(
            conversationId: conversationId,
            messageId: messageId,
            emoji: emoji,
            add: add
        ))
    }

    /// Reports typing state. Online-only and never persisted, so a failure here is not worth
    /// showing anyone — but it still throws, because swallowing it would hide a dead socket.
    ///
    /// > Deprecated for 2.0. Prefer `im.msg.typing(_:)`, whose name matches the endpoint.
    public func setTyping(_ typing: Bool = true, in conversationId: String) async throws {
        try await msg.typing(TypingRequest(conversationId: conversationId, typing: typing))
    }

    // MARK: - Conversations

    /// The conversation list, incrementally.
    ///
    /// - Parameter updatedAfter: the largest `updatedAt` you have already seen. Pass `0` for the
    ///   first page and the remembered value afterwards; the server then sends only what moved,
    ///   which on a cold launch is the difference between one round trip and forty.
    ///
    /// > Deprecated for 2.0. Prefer `im.conv.list(_:)`.
    public func conversations(
        updatedAfter: Int64 = 0,
        cursor: String? = nil,
        limit: Int = 50
    ) async throws -> Page<ConversationView> {
        try await conv.list(ListConversationsRequest(updatedAfter: updatedAfter, cursor: cursor, limit: limit))
    }

    /// Moves the read cursor.
    ///
    /// Unread counts are derived server-side from `maxSeq - readSeq`, so this is not a counter that
    /// can drift: read on one device and every other device's badge clears too. Unrelated to
    /// ``commit(_:seq:)``, which is about durability rather than about what the user has read.
    ///
    /// > Deprecated for 2.0. Prefer `im.conv.read(_:readSeq:)`.
    public func markRead(_ conversationId: String, upTo readSeq: Int64) async throws {
        try await conv.read(conversationId, readSeq: readSeq)
    }

    /// The badge number.
    ///
    /// > Deprecated for 2.0. Prefer `im.conv.unreadTotal()`, which returns the wire's `Int64`.
    public func totalUnread() async throws -> Int {
        Int(try await conv.unreadTotal())
    }

    // MARK: - Escape hatch

    /// Calls any endpoint in the catalogue, typed by the caller.
    ///
    /// A newer server can add endpoints faster than SDK releases type them, so this is a supported
    /// route rather than a workaround — it is how you ship on Friday against an endpoint the next SDK
    /// release will type:
    ///
    /// ```swift
    /// // An endpoint a newer server ships before this SDK types it (the name is illustrative):
    /// try await im.invoke("feature.newCall", body: [
    ///     "id": .string(id),
    /// ] as [String: JSONValue], as: EmptyBody.self)
    /// ```
    ///
    /// `EmptyBody` is the answer type for an endpoint that acknowledges without a payload, which is
    /// most write endpoints. Give each body field the JSON type the server's request DTO declares —
    /// the gateway binds field by field without converting, so a mismatch is refused with `1000`.
    /// The `msg.*` endpoints declare message ids as `string`: `.string(String(messageId))`.
    ///
    /// It shares one code path with every typed method, so timeouts, cancellation and error mapping
    /// behave identically. It never participates in cursor logic: `invoke("msg.sync", …)` returns
    /// messages and moves nothing.
    public func invoke<Response: Decodable & Sendable>(
        _ target: String,
        body: some Encodable & Sendable,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        try await connection.request(target, body: body, as: type)
    }

    /// ``invoke(_:body:as:)`` for an endpoint that takes no arguments.
    public func invoke<Response: Decodable & Sendable>(
        _ target: String,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        try await connection.request(target, as: type)
    }

    // MARK: - Pumps

    private func start() {
        guard !isStarted else { return }
        isStarted = true

        // Subscriptions are taken here, before the socket opens, because an unsubscribed push is
        // dropped rather than buffered.
        let incoming = connection.events(for: .message)
        let states = connection.states()

        // A log request arrives inside evt.system rather than on a target of its own, so a client
        // built before this feature existed receives an action it does not recognise and ignores
        // it. A new target would instead be silently dropped by every existing build, and there
        // would be no way to tell that apart from a device that was offline (ADR-003).
        // 走 evt.system 里的一个 action 而不是新事件名：旧版本收到不认识的 action 会忽略它，那是对的。
        let system = connection.events(for: .system)

        pumps.append(Task { [deviceLogs] in
            for await frame in system {
                await deviceLogs.onSystemEvent(frame.body?.data)
            }
        })

        pumps.append(Task { [workContinuation, messageHub] in
            await ImClient.pumpMessages(incoming, into: workContinuation, unpersistedTo: messageHub)
        })

        pumps.append(Task { [workContinuation] in
            await ImClient.pumpStates(states, into: workContinuation, notifying: self)
        })

        pumps.append(Task { [work] in
            await ImClient.pumpWork(work, into: self)
        })
    }

    /// The serial lane's only consumer.
    ///
    /// It holds the client for as long as it runs, which is why ``disconnect()`` is not optional:
    /// the task and the actor keep each other alive exactly like a strong delegate cycle, and
    /// nothing else will break it.
    private static func pumpWork(_ work: AsyncStream<Work>, into client: ImClient) async {
        for await item in work {
            switch item {
            case .incoming(let message):
                await client.deliver(message)
            case .resume:
                await client.resume()
            case .sent(let conversationId, let seq):
                await client.recordSent(conversationId, seq: seq)
            case .retryRepair(let conversationId, let retryId):
                await client.runRepairRetry(conversationId, retryId: retryId)
            }
        }
    }

    /// Decodes pushes and queues them. `static`, so the loop runs on the cooperative pool instead
    /// of occupying the actor for every frame — and so a slow repair cannot block decoding.
    ///
    /// **A `seq` 0 message skips the lane** and goes straight to `hub`. It was never persisted (a
    /// chat-room broadcast, an online-only tip), so it has no position to order against, no cursor to
    /// move and nothing to repair — and queued behind another conversation's repair it would only
    /// arrive late, the one thing a live room cannot afford. The lane's consumer would deliver it the
    /// same way (``deliver(_:)`` emits a seq 0 untouched); the difference is only that it no longer
    /// waits for its turn. The other four SDKs hand it over at the same point.
    ///
    /// seq 0 的消息不进串行队列：它没有位置、不动游标、无可补洞，排在别的会话补洞后面只会迟到。
    private static func pumpMessages(
        _ frames: AsyncStream<ImFrame>,
        into work: AsyncStream<Work>.Continuation,
        unpersistedTo hub: Broadcaster<ImMessage>
    ) async {
        for await frame in frames {
            guard let message: ImMessage = frame.decodedData() else { continue }

            if message.seq == 0 {
                hub.yield(message)
                continue
            }

            work.yield(.incoming(message))
        }
    }

    /// Every transition into `open` — the first connect and every reconnect after it — schedules a
    /// resume behind whatever messages are already queued, and re-registers the push token.
    ///
    /// Push registration deliberately does *not* go on the work lane: it touches no cursor, and
    /// putting a round trip in front of the resume would delay every missed message by it.
    ///
    /// Every transition *out of* `open` drops the pending same-connection repair retries (CONTRACT
    /// §5.10): the socket they were for is gone, and the next run takes the conversations over.
    private static func pumpStates(
        _ states: AsyncStream<ConnectionState>,
        into work: AsyncStream<Work>.Continuation,
        notifying client: ImClient
    ) async {
        for await state in states {
            if state == .open {
                work.yield(.resume)
                await client.socketDidOpen()
            } else {
                await client.socketLeftOpen()
            }
        }
    }

    private func socketLeftOpen() {
        dropRepairRetries()
    }

    private func socketDidOpen() {
        // Least urgent of the post-connect work and deliberately unconditional: unlike push
        // registration there is no token to guard on, and a device with nothing waiting gets one
        // cheap round trip that returns an empty list.
        // 连接后最不紧急的一件，且无条件执行：没有 token 之类的前提，
        // 没有待办的设备只是多一次返回空列表的往返。
        Task { [deviceLogs] in
            await deviceLogs.check()
        }

        guard pushToken != nil else { return }

        Task { [weak self] in
            await self?.registerPushIfNeeded()
        }
    }

    // MARK: - Ordering and gap repair

    /// Decides what to do with one arriving message. Runs on the serial work lane, so the `await`
    /// inside a repair cannot let a later message overtake an earlier one.
    private func deliver(_ message: ImMessage) async {
        // seq 0 means the message was never persisted — a chat-room broadcast, an online-only tip.
        // Deliver it straight through and never let it move a cursor.
        if message.seq == 0 {
            emit(message)
            return
        }

        if await advanceTo(message.conversationId, seq: message.seq) {
            emit(message)
        }
    }

    /// Records a seq this device produced, so the server's echo is not mistaken for a gap.
    ///
    /// Goes through the work lane and ``advanceTo(_:seq:)`` exactly like a pushed message (CONTRACT
    /// §5.5): an acknowledgement above `deliveredSeq + 1` means other people's messages landed below
    /// ours, and they are repaired and handed over **before** the cursor moves. Advancing first, as
    /// this did until 2026-12-20, made the next live message look contiguous and left the hole for a
    /// reconnect that might be hours away. First sight is adopted at `seq − 1` here too.
    ///
    /// It does **not** commit: the application has not stored the message yet. `send` does not wait
    /// for this — the server has accepted the message, and making the caller's send wait behind a
    /// repair would turn a hole into a slow send. A commit of the sent seq that arrives first is held
    /// until the mark reaches it (§5.2(4)).
    private func recordSent(_ conversationId: String, seq: Int64) async {
        guard seq > 0 else { return }
        _ = await advanceTo(conversationId, seq: seq)
    }

    /// Brings a conversation up to a seq learned live — a pushed message, or the acknowledgement of
    /// this device's own send — and says whether that seq is new. One implementation for both, so the
    /// two cannot drift (CONTRACT §5.5, §5.7):
    ///
    /// - **First sight** (no snapshot entry, nothing received by this process): adopt at `seq − 1` and
    ///   flush that write **before** anything is handed over (rule B). Without the entry the next cold
    ///   start adopts a newer `maxSeq` and drops whatever landed while the process was away. Not done
    ///   while the store is unusable (§5.8) — then the seq simply starts the mark.
    /// - **Known, and above `deliveredSeq + 1`**: repair the hole first, deliver it, then advance.
    ///   "Known" is not "`deliveredSeq > 0`": a conversation adopted at 0 whose first live seq is 3
    ///   owes 1 and 2.
    ///
    /// 实时首见：先按 seq−1 采纳并刷盘，再交出；已知会话跳号（推送的消息或自己发送的回执都一样）：先补下面的洞，再推进。
    private func advanceTo(_ conversationId: String, seq: Int64) async -> Bool {
        if !knows(conversationId), cursorsUsable {
            adopt(conversationId, at: seq - 1)
            await flushCursors()
        }

        let deliveredSoFar = delivered[conversationId] ?? 0

        // Already seen. Duplicates are routine after a reconnect replay and must be silent.
        if seq <= deliveredSoFar {
            return false
        }

        if knows(conversationId), seq > deliveredSoFar + 1 {
            // A gap. Repair it *before* delivering this message, so the application never sees a
            // conversation jump forward and then fill in behind it. Whatever the outcome, this message
            // is handed over: a failed repair is retried on this connection (§5.10), and the mark —
            // not `deliveredSeq` — keeps the hole owed (§5.2(2)).
            _ = await repair(conversationId, from: deliveredSoFar + 1, to: seq - 1)

            // The repair may have skipped past this message (an oversized gap moves the cursor to the
            // far end), in which case it is now a duplicate.
            if seq <= (delivered[conversationId] ?? 0) {
                return false
            }
        }

        markDelivered(conversationId, seq: seq)
        return true
    }

    /// Pulls `[fromSeq, toSeq]` and delivers it in order, paging until the server says it is done.
    ///
    /// Both the live-gap path and the resume path come through here, which is what makes them
    /// behave identically — including declining an oversized span and telling the application about
    /// it. `MessageService.SyncAsync` clamps `limit` to 500 and computes `hasMore` on the raw window
    /// *before* per-user hidden messages are filtered out, so `messages` can be shorter than
    /// `limit` — even empty — while `hasMore` is true. Loop on `hasMore`, never on `messages.count`.
    ///
    /// Says what it came to (``RepairOutcome``) rather than swallowing a failure: the resume run
    /// needs it to decide whether `conversationCursor` may move (§5.6 steps 8–9), and ``repair(_:from:to:)``
    /// to decide whether to retry on this connection (§5.10).
    private func repairRange(_ conversationId: String, from fromSeq: Int64, to toSeq: Int64) async -> RepairOutcome {
        guard toSeq - fromSeq + 1 > 0 else { return .settled }

        guard toSeq - fromSeq + 1 <= options.maxAutoRepairSeq else {
            // Too far behind to backfill message by message. Replaying fifty thousand messages into
            // a UI helps nobody, and doing it on a phone on cellular helps less.
            await decline(conversationId, from: fromSeq, to: toSeq)
            return .settled
        }

        var cursor = fromSeq
        var pages = 0

        while cursor <= toSeq {
            pages += 1

            guard pages <= options.maxRepairPages else {
                // A server that always reports `hasMore` must not be able to spin a client forever.
                // Falling through to the oversized behaviour keeps the cursor honest and tells the
                // application that this stretch needs a reload.
                await decline(conversationId, from: cursor, to: toSeq)
                return .settled
            }

            // The server clamps to 500 whatever we ask, so asking for more is asking for silence.
            let limit = min(toSeq - cursor + 1, 500)

            let result: SyncMessagesResult
            do {
                result = try await connection.request("msg.sync", body: SyncMessagesRequest(
                    conversationId: conversationId,
                    fromSeq: cursor,
                    toSeq: toSeq,
                    limit: Int(limit),
                    ascending: true
                ))
            } catch {
                // Leave the gap rather than stalling the conversation — but say what kind of failure
                // it was. Pages already handed over stay handed over; the mark kept them contiguous.
                return await classifyRepairFailure(conversationId, from: cursor, to: toSeq, error: error)
            }

            var pageHighest: Int64 = 0

            for message in result.messages.sorted(by: { $0.seq < $1.seq })
            where message.seq >= cursor && message.seq <= toSeq {
                pageHighest = max(pageHighest, message.seq)

                // The duplicate test is the contiguous received mark, never `delivered`, for every
                // conversation — committed or not (CONTRACT §5.2(2), rule A). The live path can push
                // `delivered` past a hole whose own repair failed; judging against it would drop the
                // hole as "already seen" and then step the mark over it. Every returned seq above the
                // mark is handed over — those above the hole a second time, which is at-least-once.
                // With no record at all, nothing returned is a duplicate.
                // 判重一律按「连续已收到」（mark），而不是 delivered。
                let fresh: Bool
                if let mark = receivedBase(conversationId) {
                    fresh = message.seq > mark
                } else {
                    fresh = true
                }
                guard fresh else { continue }

                markDelivered(conversationId, seq: message.seq)
                emit(message)
            }

            guard result.hasMore else {
                // The server answered the whole window: seqs in it that did not come back are hidden
                // from this user, not missing, so the contiguous received mark may step over them.
                markRangeReceived(conversationId, from: cursor, through: toSeq)
                return .settled
            }

            if result.messages.isEmpty {
                // Every row of the page was hidden from this user, and there is more. The server sets
                // `hasMore` only when the raw window held `limit` rows, ascending from `cursor` with
                // unique seqs — so every seq in `[cursor, cursor + limit − 1]` that exists was in it
                // and is hidden: nothing there is owed, and the next page starts right after it
                // (CONTRACT §5.9). Jumping to `maxSeq + 1` instead, as this did until 2026-12-20,
                // skipped the rest of the range for good whenever `maxAutoRepairSeq` was above 500.
                // 整页隐藏且 hasMore：[cursor, cursor+limit−1] 里存在的都被隐藏，从 cursor+limit 续翻。
                markRangeReceived(conversationId, from: cursor, through: cursor + limit - 1)
                cursor += limit
                continue
            }

            guard pageHighest >= cursor else {
                // No forward progress: `hasMore`, but nothing in the window — the page only repeated
                // what came before. Same treatment as the page cap.
                await decline(conversationId, from: cursor, to: toSeq)
                return .settled
            }

            markRangeReceived(conversationId, from: cursor, through: pageHighest)
            cursor = pageHighest + 1
        }

        // `hasMore` on a page that already reached `toSeq`: the window has been read to its end.
        return .settled
    }

    /// The three-way split of a failed `msg.sync` (CONTRACT §5.6 step 9, §5.10, §7.3–7.4).
    ///
    /// - a held code (``repairHeldCodes``) → `held`: not settled, not retried here. Checked first:
    ///   `1201`, `2101` and `2102` are terminal for a business call, but the application comes back and
    ///   the messages are still on the server.
    /// - `isRetryable`, or no business code at all (the socket write threw, a reply that would not
    ///   decode) → `retry`.
    /// - anything else is terminal → exactly the oversized treatment: both cursors and the mark to
    ///   `toSeq`, commit, `conversationNeedsReload` → `settled`. Otherwise one conversation the user
    ///   was removed from would hold `conversationCursor` back for ever.
    ///
    /// held 码：不 settle、不在本连接重试；可重试或无业务码（传输失败）：重试；其余终局码：按超限处理并 settle。
    private func classifyRepairFailure(
        _ conversationId: String,
        from fromSeq: Int64,
        to toSeq: Int64,
        error: any Error
    ) async -> RepairOutcome {
        lastRepairError[conversationId] = error
        let range = "\(conversationId) [\(fromSeq), \(toSeq)]"

        guard let failure = error as? ImError else {
            await log.write("warn", "repair \(range) failed (\(error)); retrying on this connection")
            return .retry
        }

        if Self.repairHeldCodes.contains(failure.code.rawValue) {
            await log.write("warn", "repair \(range) refused with \(failure.code); left for the next conn.sync run")
            return .held
        }

        if failure.isRetryable {
            await log.write("warn", "repair \(range) failed with \(failure.code); retrying on this connection")
            return .retry
        }

        await log.write("warn", "repair \(range) refused with terminal \(failure.code); skipped as oversized")
        await decline(conversationId, from: fromSeq, to: toSeq)
        return .settled
    }

    /// ``repairRange(_:from:to:)``, plus the same-connection retry when it failed retryably (CONTRACT
    /// §5.10). Every repair goes through here — live gap, own-send acknowledgement, resume run — so
    /// the three cannot differ in what happens after a failure. Called from the work lane.
    private func repair(_ conversationId: String, from fromSeq: Int64, to toSeq: Int64) async -> RepairOutcome {
        let epoch = await connection.sessionGeneration
        let outcome = await repairRange(conversationId, from: fromSeq, to: toSeq)
        if outcome == .retry {
            await scheduleRepairRetry(conversationId, toSeq: toSeq, epoch: epoch)
        }
        return outcome
    }

    /// Whether `epoch` is still the open socket.
    private func isOpen(epoch: UInt64) async -> Bool {
        let generation = await connection.sessionGeneration
        guard generation == epoch else { return false }
        let state = await connection.currentState
        return state == .open
    }

    /// Arms (or widens) the conversation's retry. One entry per conversation: a second failure while
    /// one is pending only raises its `toSeq`, so two failed repairs cost one retry request, and the
    /// schedule is not pushed back by the second failure.
    private func scheduleRepairRetry(_ conversationId: String, toSeq: Int64, epoch: UInt64) async {
        // A repair that failed because its socket went away belongs to that socket. The next run takes
        // over; a retry armed now would fire on a connection that never saw the failure.
        guard await isOpen(epoch: epoch) else { return }
        // Read after the hop: ``disconnect()`` may have run while this was suspended.
        guard !repairRetriesStopped else { return }

        if var existing = repairRetries[conversationId], existing.epoch == epoch {
            existing.toSeq = max(existing.toSeq, toSeq)
            repairRetries[conversationId] = existing
            return
        }
        repairRetries[conversationId]?.handle?.cancel()

        nextRepairRetryId &+= 1
        var entry = RepairRetry(
            id: nextRepairRetryId,
            attempt: 1,
            toSeq: toSeq,
            epoch: epoch,
            handle: nil,
            lastError: lastRepairError[conversationId],
            reportedCeiling: false
        )
        armRepairRetry(conversationId, &entry)
        repairRetries[conversationId] = entry
    }

    private func armRepairRetry(_ conversationId: String, _ entry: inout RepairRetry) {
        // No cap on attempts (§5.10): the retry ends when it settles or the socket goes. But once the
        // backoff reaches its 30 s ceiling the application hears about it — once per entry, not every
        // 30 s — because "this conversation cannot be repaired" is otherwise invisible to it.
        // 不设次数上限；退避到达 30 秒上限时报一次（每轮重试一次）。
        if !entry.reportedCeiling,
           ImRepairRetry.baseMilliseconds(forAttempt: entry.attempt) >= ImRepairRetry.maximumMilliseconds {
            entry.reportedCeiling = true
            let cause: ImError
            if let known = entry.lastError as? ImError {
                cause = known
            } else {
                cause = ImError(
                    code: .internalError,
                    message: entry.lastError.map { "\($0)" } ?? "gap repair failed",
                    target: "msg.sync"
                )
            }
            sessionHub.yield(.gapRepairStillFailing(
                conversationId: conversationId,
                toSeq: entry.toSeq,
                attempts: entry.attempt,
                lastError: cause
            ))
        }

        let timers = options.repairTimers
        let delay = ImRepairRetry.delay(forAttempt: entry.attempt, unit: timers.unitRandom())
        let retryId = entry.id
        entry.handle = timers.schedule(after: delay) { [workContinuation] in
            workContinuation.yield(.retryRepair(conversationId: conversationId, retryId: retryId))
        }
    }

    /// The retry itself, on the work lane (so never concurrently with another repair). The range is
    /// taken **now**: `[mark + 1, max(deliveredSeq, toSeq)]` — a live message that moved
    /// `deliveredSeq` meanwhile widens it, and the `toSeq` term reaches a hole a resume run failed on,
    /// which lies entirely above the just-reset `deliveredSeq`.
    private func runRepairRetry(_ conversationId: String, retryId: UInt64) async {
        guard var entry = repairRetries[conversationId], entry.id == retryId else { return }
        entry.handle = nil
        repairRetries[conversationId] = entry

        guard await isLiveRetry(conversationId, retryId: retryId, epoch: entry.epoch) else { return }

        guard let mark = receivedBase(conversationId) else {
            repairRetries[conversationId] = nil
            return
        }

        let fromSeq = mark + 1
        let toSeq = max(delivered[conversationId] ?? 0, entry.toSeq)

        // Called directly, not through `repair`, so a failure here is not registered twice.
        let outcome: RepairOutcome
        if toSeq < fromSeq {
            // Empty: something else (a live repair, a wider window) closed the hole meanwhile.
            outcome = .settled
        } else {
            outcome = await repairRange(conversationId, from: fromSeq, to: toSeq)
        }

        // Dropped while the request was out (socket closed, logout): the next run owns it now.
        guard await isLiveRetry(conversationId, retryId: retryId, epoch: entry.epoch) else { return }

        if outcome == .retry, var current = repairRetries[conversationId] {
            current.lastError = lastRepairError[conversationId]
            current.attempt += 1
            armRepairRetry(conversationId, &current)
            repairRetries[conversationId] = current
            return
        }

        // Settled, or held for re-authentication / re-enabling: either way not retried on this socket.
        repairRetries[conversationId] = nil
        lastRepairError[conversationId] = nil
    }

    /// The entry is still the conversation's, and its socket is still the open one.
    private func isLiveRetry(_ conversationId: String, retryId: UInt64, epoch: UInt64) async -> Bool {
        guard repairRetries[conversationId]?.id == retryId else { return false }
        let open = await isOpen(epoch: epoch)
        // Re-read after the hop: a drop may have run while this was suspended.
        return open && repairRetries[conversationId]?.id == retryId
    }

    /// Cancels every pending retry and its timer. On leaving `open`, on ``disconnect()`` and on
    /// ``logout()``.
    private func dropRepairRetries() {
        for entry in repairRetries.values {
            entry.handle?.cancel()
        }
        repairRetries.removeAll()
        lastRepairError.removeAll()
    }

    /// Gives up on a span, and says so.
    ///
    /// Both halves are mandatory. Skipping the cursor advance makes every later message look like a
    /// gap and re-request a range we have already declined; skipping the event leaves a hole in the
    /// UI that nothing will ever mention. A hole nobody is told about is the same defect as a hole
    /// nobody repairs.
    ///
    /// 两半都不能省：不推进游标，之后每条消息都会被当成缺口而反复重拉已经拒绝过的区间；
    /// 不发事件，界面上就留下一段永远没人提起的空白。
    private func decline(_ conversationId: String, from fromSeq: Int64, to toSeq: Int64) async {
        if toSeq > (delivered[conversationId] ?? 0) {
            delivered[conversationId] = toSeq
        }

        // A declined span is handed to the application as "reload", not as a hole to resume from.
        received[conversationId] = max(toSeq, received[conversationId] ?? 0)

        if cursorsUsable, toSeq > (committed[conversationId] ?? 0) {
            committed[conversationId] = toSeq
            saveIsPending = true
        }

        // A commit held above the hole that has just been stepped over lands now (§5.2(4)).
        applyPendingCommit(conversationId)
        await flushCursors()

        sessionHub.yield(.conversationNeedsReload(
            conversationId: conversationId,
            fromSeq: fromSeq,
            toSeq: toSeq
        ))
    }

    /// Runs after every connect and every reconnect: asks the server what changed while we were
    /// away, and repairs each conversation whose `seq` has moved past ours.
    ///
    /// It deliberately does not replay everything. A client that has been offline for a week is
    /// behind by more messages than it can usefully receive at once, and the server knows better
    /// than the client which conversations actually moved.
    ///
    /// The paging is not optional. `conn.sync` returns at most 200 conversations per page and the
    /// list is sorted by `updatedAt` **descending**, so a client that reads page 1, takes the
    /// newest timestamp from it and stops has pushed `conversationCursor` past every conversation
    /// on pages 2…N — and `ListUserConversationsAsync` filters on `UpdatedAt > updatedAfter`, so the
    /// server will never return them again. Re-reading a page is free; skipping one is permanent.
    ///
    /// And a run moves `conversationCursor` only when **every repair it started settled** (rule C,
    /// §5.6 steps 8–9): one conversation whose repair failed keeps it where it was, so the next run
    /// lists that conversation again even if it has gone quiet. A same-connection retry that later
    /// succeeds does not move it either — the run is over, and the next one re-reads for free.
    private func resume() async {
        // §5.2(2), rule A: `deliveredSeq := max(committedSeq, mark)` for every conversation — the
        // reason redelivery reaches the application at all, and not back to `committedSeq`, or what
        // was handed over is handed over again.
        resetDeliveredToBaseline()

        // Whatever a commit left pending goes out before we report `convSeqs`.
        await flushCursors()

        var cursor: String? = nil
        var newestUpdatedAt = conversationCursor
        var completedRun = false
        var everyRepairSettled = true
        var page = 0

        while page < options.maxResumePages {
            page += 1

            let result: ResumeResult
            do {
                result = try await connection.request("conn.sync", body: ResumeRequest(
                    convSeqs: committed,
                    conversationCursor: conversationCursor,
                    cursor: cursor,
                    limit: 200
                ))
            } catch {
                // Interrupted. `conversationCursor` must not move at all: a partial run that
                // advanced it would hide every conversation it never reached.
                return
            }

            var adoptedSomething = false
            var maxSeqOnPage: [String: Int64] = [:]

            for view in result.conversations {
                newestUpdatedAt = max(newestUpdatedAt, view.updatedAt)
                maxSeqOnPage[view.conversationId] = view.maxSeq

                // First sight of a conversation: adopt its cursor rather than replaying its whole
                // history into a UI that has never shown it. Never while the store is unreadable —
                // a failed load and a fresh install are indistinguishable here, and that is exactly
                // the confusion adoption must not resolve by guessing.
                //
                // "First sight" is no entry **and** nothing received by this process (§5.5). A
                // conversation shown but never committed is known: adopting it here would take the
                // newest `maxSeq` and silently drop everything that landed while the socket was down.
                if cursorsUsable, !knows(view.conversationId) {
                    adopt(view.conversationId, at: view.maxSeq)
                    adoptedSomething = true
                }
            }

            // Adoption is a commit, and unlike an ordinary one its write is flushed *here* — before
            // the next page is requested. If an adoption write is lost, the next cold start sees no
            // entry, adopts a newer `maxSeq`, and silently drops everything in between: the
            // original bug, re-created by the optimisation.
            if adoptedSomething {
                await flushCursors()
            }

            // Sorted only so the order is reproducible: a dictionary's iteration order is not, and
            // a test that asserts what was requested should not have to sort the evidence.
            for (conversationId, toSeq) in maxSeqOnPage.sorted(by: { $0.key < $1.key }) {
                // With the store unreadable the client has no trustworthy floor for a conversation
                // it holds no entry for, and inventing one would either replay a whole history or
                // skip part of it. Leave it alone until the application commits a real cursor and
                // calls ``resync()``.
                guard cursorsUsable || committed[conversationId] != nil else { continue }

                // A known conversation's range is ours to compute, from the baseline (§5.6 steps 3–4,
                // rule A): `ConnController.Sync` diffs against `convSeqs` — `committedSeq` — and only
                // for a position above zero, so its `gapsFrom` is absent for a never-committed
                // conversation and too low for one this process has received past its commit (a
                // replay of what was already handed over). For the same conversation the
                // self-computed start wins, even when its range is empty.
                // 已知会话一律自算起点 baseline+1；空区间也算数，免得服务端那个更低的 gapsFrom 顶上来。
                let fromSeq: Int64
                if knows(conversationId) {
                    fromSeq = baselineSeq(conversationId) + 1
                } else if let reported = result.gapsFrom[conversationId] {
                    fromSeq = reported
                } else {
                    continue
                }
                guard toSeq >= fromSeq else { continue }

                let outcome = await repair(conversationId, from: fromSeq, to: toSeq)
                if outcome != .settled {
                    everyRepairSettled = false
                }
            }

            if !result.hasMore {
                completedRun = true
                break
            }

            guard let next = result.nextCursor, !next.isEmpty else {
                // `hasMore` with nothing to page on. Nothing useful left to do, and emphatically
                // not a completed run.
                break
            }

            cursor = next
        }

        // Only a run that reached `hasMore == false`, and in which every repair settled, may move the
        // conversation cursor (§5.6 steps 8–9).
        guard cursorsUsable, completedRun, everyRepairSettled, newestUpdatedAt > conversationCursor else { return }

        conversationCursor = newestUpdatedAt
        saveIsPending = true
        await flushCursors()
    }

    /// §5.2(2), rule A: `deliveredSeq := max(committedSeq, mark)` for **every** conversation.
    ///
    /// The baseline is the mark and not `committedSeq` for a committed conversation too: going back
    /// to the commit would hand over again, on every reconnect, everything shown but not yet
    /// committed. Going back to the mark (never past a hole) costs nothing in safety: what lies below
    /// it was handed over, and only `commit` decides what a cold start replays.
    ///
    /// 所有会话的重连基线都是 max(committedSeq, mark)：同一进程内交给过应用的不因重连再交一次。
    private func resetDeliveredToBaseline() {
        delivered.removeAll()
        for conversationId in Set(committed.keys).union(received.keys) {
            delivered[conversationId] = baselineSeq(conversationId)
        }
    }

    // MARK: - The received mark (CONTRACT §5.2)

    /// Not first sight (§5.5): the loaded snapshot has an entry for it, or this process has received
    /// something in it.
    private func knows(_ conversationId: String) -> Bool {
        committed[conversationId] != nil || received[conversationId] != nil
    }

    /// Where a reconnect resumes this conversation from, for **every** conversation:
    /// `max(committedSeq, mark)` (rule A). A cold start has no mark beyond the snapshot entry, so
    /// there it is `committedSeq` and everything uncommitted is replayed.
    private func baselineSeq(_ conversationId: String) -> Int64 {
        max(committed[conversationId] ?? 0, receivedBase(conversationId) ?? 0)
    }

    /// Where the contiguous mark currently stands: its own value, else the committed entry (an entry
    /// of 0 included — an adoption at zero means everything from 1 is owed), else nothing. Optional
    /// on purpose: "no record" must not read as "a record of 0".
    private func receivedBase(_ conversationId: String) -> Int64? {
        if let own = received[conversationId] { return own }
        return committed[conversationId]
    }

    /// First sight: take a position rather than replaying a history the UI has never shown. Both
    /// cursors and the mark move there; the caller flushes — the write is never debounced (§5.5).
    private func adopt(_ conversationId: String, at position: Int64) {
        let seq = max(position, 0)
        committed[conversationId] = seq
        delivered[conversationId] = seq
        // Everything up to the adopted position counts as received: it is the contiguous base.
        received[conversationId] = max(seq, received[conversationId] ?? 0)
        applyPendingCommit(conversationId)
        saveIsPending = true
    }

    /// Records that the application has been handed this seq. Memory only; never persisted.
    private func markDelivered(_ conversationId: String, seq: Int64) {
        guard seq > 0 else { return }
        if seq > (delivered[conversationId] ?? 0) {
            delivered[conversationId] = seq
        }
        noteReceived(conversationId, seq: seq)
    }

    /// Moves the mark for one seq handed to the application. Contiguous only: a seq past a hole does
    /// not move it — taking the maximum would step over the hole, and the next reconnect would resume
    /// from beyond a message nobody received.
    private func noteReceived(_ conversationId: String, seq: Int64) {
        guard seq > 0 else { return }
        guard let base = receivedBase(conversationId) else {
            // First seq for a conversation this process holds no position in (only reachable while
            // the store is unusable, so there was no live first-sight adoption): the mark starts here.
            received[conversationId] = seq
            applyPendingCommit(conversationId)
            return
        }
        if seq == base + 1 {
            received[conversationId] = seq
            applyPendingCommit(conversationId)
        }
    }

    /// A `msg.sync` answer covered `[fromSeq, throughSeq]`. Seqs in it that did not come back are
    /// hidden from this user, not holes, so the mark may step over them — but only when the range
    /// starts at or below the mark's next seq; a range above a real hole leaves the mark alone.
    private func markRangeReceived(_ conversationId: String, from fromSeq: Int64, through throughSeq: Int64) {
        guard throughSeq > 0, throughSeq >= fromSeq, let base = receivedBase(conversationId) else { return }
        if fromSeq <= base + 1, throughSeq > base {
            received[conversationId] = throughSeq
            // Everything up to the new mark was handed over or is hidden from this user, so the
            // delivered position is at least there — keeps `mark <= deliveredSeq`, and with it the
            // commit the mark now allows within `committedSeq <= deliveredSeq` (invariants 1 and 4).
            if throughSeq > (delivered[conversationId] ?? 0) {
                delivered[conversationId] = throughSeq
            }
            applyPendingCommit(conversationId)
        }
    }

    /// The mark moved: a held commit it now covers lands, whole (§5.2(4)).
    private func applyPendingCommit(_ conversationId: String) {
        guard let pending = pendingCommits[conversationId],
              let mark = receivedBase(conversationId),
              pending <= mark
        else { return }

        pendingCommits[conversationId] = nil
        guard pending > (committed[conversationId] ?? 0) else { return }
        committed[conversationId] = pending
        scheduleSave()
    }

    private func emit(_ message: ImMessage) {
        messageHub.yield(message)
    }

    // MARK: - Internal hooks

    /// Called by ``ImMsgNamespace`` after a successful send. Our own message occupies a seq like
    /// any other, and recording it keeps the echo the server pushes back from looking like a gap.
    nonisolated func noteSent(_ result: SendMessageResult) {
        workContinuation.yield(.sent(conversationId: result.conversationId, seq: result.seq))
    }

    /// Called by ``ImPushNamespace`` so a direct `im.push.register(_:)` still teaches the client
    /// what to re-send on the next connect.
    func notePushRegistered(_ request: RegisterPushTokenRequest) async {
        pushToken = CachedPushToken(
            provider: request.provider,
            token: request.token,
            language: request.language
        )
        pushEverRegistered = true
        pushRegisteredFor = PushRegistrationMark(
            session: await connection.sessionGeneration,
            token: request.token
        )
    }

    func notePushUnregistered() {
        pushToken = nil
        pushEverRegistered = false
        pushRegisteredFor = nil
    }
}
