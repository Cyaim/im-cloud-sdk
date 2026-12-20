using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Cyaim.Im.Json;
using Cyaim.Im.Threading;

namespace Cyaim.Im
{
    /// <summary>
    /// The client a game actually uses: connect, send, and receive messages that are in order and
    /// have no holes in them.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Beyond wrapping endpoints, this owns the one thing every correct IM client must do and most
    /// hand-rolled ones do not: it tracks where each conversation stands, notices when an arriving
    /// message skips a number, and pulls the missing range before delivering. WebSocket delivery is
    /// at-most-once and unordered across a reconnect; contiguous <c>seq</c> plus this repair loop is
    /// what turns that into a correct, ordered conversation.
    /// </para>
    /// <para>
    /// <b>Two cursors, not one.</b> <c>deliveredSeq</c> is the highest seq handed to the game in
    /// this process; it lives in memory and drives gap detection and duplicate suppression.
    /// <c>committedSeq</c> is the highest seq the game has told the SDK it has <i>durably stored</i>
    /// through <see cref="Commit"/>; it is written to <see cref="ImClientOptions.CursorStore"/> and
    /// it — never the delivered one — is what gets reported to the server on resume. The SDK will
    /// not advance <c>committedSeq</c> from the mere fact that a handler returned: a callback
    /// returning means the message reached memory, which is exactly the state a crash loses, and
    /// inferring durability from it is how you get a cursor that is confidently wrong.
    /// </para>
    /// <para>
    /// Delivery is therefore <b>at-least-once</b>. Be idempotent on
    /// <see cref="ImMessage.MessageId"/>. See <c>sdk/CONTRACT.md</c> §5 for the whole model,
    /// including the silent data-loss bug this design exists to close.
    /// </para>
    /// <para>
    /// Each conversation has its own command queue. That is not decoration: a repair is a network
    /// round trip, and letting the next arriving message overtake an in-flight repair would deliver
    /// the very out-of-order jump the repair exists to prevent, while running repairs inline across
    /// conversations would stall every other chat behind one slow <c>msg.sync</c>. Per-conversation
    /// serialisation is exactly the granularity the <c>seq</c> invariant is defined at.
    /// </para>
    /// <para>
    /// <b>Threading.</b> Every event here is raised on the dispatcher thread — the Unity main
    /// thread — so a handler may touch <c>GameObject</c>s freely. That is the whole reason the
    /// dispatcher exists: the first thing anyone writes in a message handler is
    /// <c>Instantiate(chatBubble)</c>, and doing that from a socket thread crashes the player.
    /// Internally the same guarantee comes for free, because a <see cref="Task"/> from
    /// <see cref="ImConnection"/> is completed on the dispatcher thread, so every <c>await</c> below
    /// resumes there and the cursors need no locking.
    /// </para>
    /// <para>
    /// 客户端必须做、而多数自研客户端没做的事：按会话记录游标，发现跳号就先补拉再投递。
    /// 两个游标缺一不可：内存里的 deliveredSeq 用来查漏和去重，落盘的 committedSeq 才是上报给
    /// 服务端的位置。把 deliveredSeq 当成落盘位置上报，正是冷启动静默丢消息的根因。
    /// </para>
    /// </remarks>
    /// <example>
    /// <code>
    /// var im = new ImClient(new ImClientOptions
    /// {
    ///     Endpoint = "wss://im.example.com",
    ///     AppId = "your-app-id",
    ///     UserId = "alice",
    ///     Token = tokenFromYourBackend,
    ///     DeviceId = ImDevice.GetOrCreateDeviceId(),
    ///     TokenProvider = ct => FetchTokenFromYourBackend(ct),
    ///     CursorStore = ImCursorStore.PersistentDataPath(),
    /// });
    ///
    /// im.MessageReceived += m =&gt;
    /// {
    ///     ChatDatabase.Insert(m);                 // durable first
    ///     im.Commit(m.ConversationId, m.Seq);     // then, and only then, commit
    ///     ChatView.Append(m);
    /// };
    ///
    /// await im.ConnectAsync();
    /// await im.Msg.SendAsync(new ImSendRequest { Recipient = ImRecipient.User("bob"), Content = … });
    /// </code>
    /// </example>
    public sealed class ImClient : IDisposable
    {
        /// <summary>
        /// Messages per <c>msg.sync</c> call during a repair. The server clamps to this whatever the
        /// client asks for, so asking for more only produces a silently short page.
        /// </summary>
        internal const int ServerSyncPageLimit = 500;

        private readonly ImConnection _connection;
        private readonly IImDispatcher _dispatcher;
        private readonly IDisposable _messageSubscription;
        private readonly IDisposable _systemSubscription;
        private readonly ImDeviceLogs _deviceLogs;
        private readonly Dictionary<string, Inbox> _inboxes = new Dictionary<string, Inbox>(StringComparer.Ordinal);
        private readonly long _maxAutoRepair;
        private readonly int _maxRepairPages;
        private readonly Random _random = new Random(Environment.TickCount ^ Guid.NewGuid().GetHashCode());

        private readonly IImCursorStore _store;
        private readonly ImCursorScope _scope;
        private readonly TimeSpan _flushInterval;

        /// <summary>Committed cursors, mirrored to the store. Touched on the dispatcher thread only.</summary>
        private readonly ImCursorSnapshot _snapshot;

        /// <summary>What the store handed back at construction, kept frozen for diagnostics.</summary>
        private readonly ImCursorSnapshot _restored;

        /// <summary>False after a failed load: adopt nothing, persist nothing. See §5.8.</summary>
        private bool _cursorsUsable = true;

        private ImCursorStoreException _loadFailure;

        /// <summary>Set when the store handed back another account's cursors. See §5.3.</summary>
        private bool _cursorScopeRejected;

        private bool _loadFailureReported;
        private bool _snapshotDirty;
        private IDisposable _flushTimer;

        /// <summary>Consecutive failed store writes, for the write retry's backoff (§5.5).</summary>
        private int _failedWrites;

        /// <summary>
        /// Set by <see cref="Disconnect"/>, <see cref="LogoutAsync"/> and <see cref="Dispose"/>: a
        /// closed instance retries no failed write (§5.5), because its late write would overwrite what
        /// a newer client on the same store has written since. Cleared by <see cref="ConnectAsync"/>.
        /// Dispatcher thread only.
        /// </summary>
        private bool _writesClosed;

        /// <summary>
        /// Bumped on every <c>Open</c>. A same-connection repair retry belongs to the connection it was
        /// scheduled on and never fires on the next one (§5.10). Dispatcher thread only.
        /// </summary>
        private int _connectionEpoch;

        /// <summary>
        /// Bumped by every resume run, so a run left over from a socket that has since died cannot
        /// advance a cursor on behalf of the socket that replaced it.
        /// </summary>
        private int _resumeGeneration;

        private bool _disposed;

        /// <summary>Creates a client. Nothing connects until <see cref="ConnectAsync"/>.</summary>
        /// <param name="options">
        /// Endpoint, credentials and policies. <see cref="ImClientOptions.CursorStore"/> is
        /// required; see its documentation for why it has no default.
        /// </param>
        public ImClient(ImClientOptions options)
        {
            if (options == null)
            {
                throw new ArgumentNullException("options");
            }

            _maxAutoRepair = options.MaxAutoRepairSeq > 0
                ? options.MaxAutoRepairSeq
                : ImClientOptions.DefaultMaxAutoRepairSeq;
            _maxRepairPages = options.MaxRepairPages > 0 ? options.MaxRepairPages : 64;
            _flushInterval = options.CursorFlushInterval >= TimeSpan.Zero
                ? options.CursorFlushInterval
                : ImClientOptions.DefaultCursorFlushInterval;

            _store = options.CursorStore;
            _scope = ImCursorScope.Of(options.Endpoint, options.AppId, options.UserId);

            // Not asked of the store: the SDK recognises its own in-memory store by type, so a
            // store a game wrote cannot announce itself volatile and switch this warning off. The
            // warning is the only thing standing between a misconfigured build and a support ticket
            // about missing history.
            if (_store is ImMemoryCursorStore)
            {
                ImLog.Warn(
                    "cursors are not being persisted (ImCursorStore.InMemory). Every cold start will " +
                    "adopt the server's position, so messages that arrive while this app is closed " +
                    "are never delivered. See sdk/CONTRACT.md §5.3.");
            }

            _snapshot = LoadSnapshot();
            _restored = _snapshot.Clone();
            SeedInboxes(_snapshot);

            _connection = new ImConnection(options);
            _dispatcher = _connection.Dispatcher;

            Conn = new ImConnApi(this);
            Msg = new ImMsgApi(this);
            Conv = new ImConvApi(this);
            User = new ImUserApi(this);
            Friend = new ImFriendApi(this);
            Group = new ImGroupApi(this);
            Media = new ImMediaApi(this);
            Push = new ImPushApi(this);
            Moderation = new ImModerationApi(this);
            Diag = new ImDiagApi(this);
            Desk = new ImDeskApi(this);
            Room = new ImRoomApi(this);
            Keys = new ImKeysApi(this);

            // Defaulted rather than required, unlike the cursor store: losing cursors loses a
            // player's messages, while losing logs loses a diagnostic (ADR-003).
            // 与游标存储不同这里有默认值：丢游标丢的是玩家的消息，丢日志丢的是一次排障。
            Log = new ImLogRecorder(
                options.LogStore ?? ImLogStore.InMemory(),
                message => ImLog.Info(message));

            _deviceLogs = new ImDeviceLogs(Diag, Log, options.DeviceId);

            _messageSubscription = _connection.On(ImPushTarget.Message, HandleMessageFrame);

            // A log request arrives inside evt.system rather than on a target of its own, so a
            // client built before this feature existed receives an action it does not recognise and
            // ignores it. A new target would instead be silently dropped by every existing build,
            // and there would be no way to tell that apart from a device that was offline (ADR-003).
            // 走 evt.system 里的一个 action 而不是新事件名：旧版本收到不认识的 action 会忽略它。
            _systemSubscription = _connection.On(ImPushTarget.System, HandleSystemFrame);
            _connection.StateChanged += HandleStateChanged;
            _connection.Kicked += HandleKicked;

            // A game killed in the background loses whatever the debounce was still holding, and on
            // mobile that is the common case rather than the rare one.
            ImMainThreadDispatcher.ApplicationSuspending += HandleApplicationSuspending;
        }

        // ------------------------------------------------------------------ namespaces

        /// <summary><c>conn.*</c> — heartbeat, reauth, resume.</summary>
        public ImConnApi Conn { get; private set; }

        /// <summary><c>msg.*</c> — send, sync, history, recall, edit, forward, react, receipts.</summary>
        public ImMsgApi Msg { get; private set; }

        /// <summary><c>conv.*</c> — the conversation list and the per-user state on it.</summary>
        public ImConvApi Conv { get; private set; }

        /// <summary><c>user.*</c> — profiles and presence.</summary>
        public ImUserApi User { get; private set; }

        /// <summary><c>friend.*</c> — contacts, requests, blocking.</summary>
        public ImFriendApi Friend { get; private set; }

        /// <summary><c>group.*</c> — groups and their rosters.</summary>
        public ImGroupApi Group { get; private set; }

        /// <summary><c>media.*</c> — upload tickets and signed download URLs.</summary>
        public ImMediaApi Media { get; private set; }

        /// <summary><c>push.*</c> — offline notification registration and the tap that follows.</summary>
        public ImPushApi Push { get; private set; }

        /// <summary><c>moderation.*</c> — reporting a user or one of their messages.</summary>
        public ImModerationApi Moderation { get; private set; }

        /// <summary><c>diag.*</c> — this device's half of troubleshooting. Driven by the client.</summary>
        public ImDiagApi Diag { get; private set; }

        /// <summary>
        /// <c>desk.*</c> — the customer-service desk (T4): a player asking for a person and rating
        /// them, an agent taking, transferring and closing sessions. The conversation itself is an
        /// ordinary chat; see <see cref="ImDeskApi"/>.
        /// </summary>
        public ImDeskApi Desk { get; private set; }

        /// <summary>
        /// <c>room.*</c> — chat rooms (T4): join, quit, send, the head count, a member sample, mute and
        /// kick. A room message arrives on <see cref="MessageReceived"/> with <c>Seq</c> 0 and never
        /// touches a cursor or the gap repair; see <see cref="ImRoomApi"/>.
        /// </summary>
        public ImRoomApi Room { get; private set; }

        /// <summary>
        /// <c>keys.*</c> — the end-to-end encryption key directory (T4). The SDK moves opaque public-key
        /// strings and performs no cryptography; <c>keys.claim</c> consumes a one-time prekey. See
        /// <see cref="ImKeysApi"/>.
        /// </summary>
        public ImKeysApi Keys { get; private set; }

        /// <summary>
        /// The SDK's own runtime log: written here, read when the server asks this device for it.
        /// </summary>
        /// <remarks>
        /// Exposed so a game can add its own lines — the ones that explain what the <i>player</i> was
        /// doing when it went wrong, which the SDK cannot see and which are usually the half that
        /// makes a log worth reading.
        /// 公开出来是为了让游戏写自己的行：SDK 看不见玩家当时在做什么，而那往往是让日志值得读的那一半。
        /// </remarks>
        public ImLogRecorder Log { get; private set; }

        // ------------------------------------------------------------------ properties

        /// <summary>
        /// The socket underneath. Use it for the things this class does not wrap: another push
        /// target, a raw frame, a fresh token after a kick.
        /// </summary>
        public ImConnection Connection
        {
            get { return _connection; }
        }

        /// <summary>Current connection state. Readable from any thread.</summary>
        public ImConnectionState State
        {
            get { return _connection.State; }
        }

        /// <summary>
        /// The loop every callback here runs on. Post to it to move your own work onto the same
        /// serialised timeline — useful in a headless build driving a <c>ManualDispatcher</c>.
        /// </summary>
        public IImDispatcher Dispatcher
        {
            get { return _dispatcher; }
        }

        /// <summary>
        /// False when the cursor store could not be read, or when it does not persist at all. While
        /// this is false the SDK adopts nothing and writes nothing.
        /// </summary>
        /// <remarks>
        /// Worth surfacing somewhere a tester can see. A build whose cursors are not persisting
        /// behaves perfectly until the app is closed, and then loses every message that arrived
        /// while it was — which is not a bug anyone finds by using the app for five minutes.
        /// </remarks>
        public bool CursorsPersisted
        {
            get { return _cursorsUsable && !(_store is ImMemoryCursorStore); }
        }

        /// <summary>
        /// What <see cref="ImClientOptions.CursorStore"/> returned at construction, frozen.
        /// </summary>
        /// <remarks>
        /// Empty after a failed load, and empty on a genuinely fresh install — the two are told
        /// apart by <see cref="CursorStoreFailed"/>, never by this being empty. Useful on a test
        /// build to answer "did this launch actually restore anything", which is otherwise
        /// invisible until the day it matters.
        /// </remarks>
        public ImCursorSnapshot RestoredCursors
        {
            get { return _restored.Clone(); }
        }

        /// <summary>The committed cursors as they stand now, as an independent copy.</summary>
        public ImCursorSnapshot CurrentCursors
        {
            get { return _snapshot.Clone(); }
        }

        /// <summary>
        /// True when the store held cursors for a different <c>(host, appId, userId)</c> and the SDK
        /// discarded them rather than replaying another account's position into this one
        /// (<c>sdk/CONTRACT.md</c> §5.3).
        /// </summary>
        /// <remarks>
        /// Worth surfacing on a diagnostics screen: it means this account re-downloads, and it means
        /// the store is shared across logins where it should be keyed per account with
        /// <see cref="ImCursorScope.StorageKey"/>.
        /// </remarks>
        public bool CursorScopeRejected
        {
            get { return _cursorScopeRejected; }
        }

        // ------------------------------------------------------------------ events

        /// <summary>Connection lifecycle, on the main thread. Drive your "connecting…" banner from it.</summary>
        public event Action<ImConnectionState> StateChanged;

        /// <summary>
        /// Every message, in <c>seq</c> order per conversation, with gaps already repaired.
        /// </summary>
        /// <remarks>
        /// Includes messages this device sent, once the server has assigned them a seq, so a single
        /// render path handles both. Subscribe before <see cref="ConnectAsync"/>. Store the message
        /// durably and then call <see cref="Commit"/>: delivery is at-least-once, so be idempotent
        /// on <see cref="ImMessage.MessageId"/>, and a message that is never committed is delivered
        /// again after the next reconnect.
        /// <para>
        /// The exception is a message with <c>Seq</c> 0 — chat-room traffic (<c>ConversationId</c>
        /// <c>r_&lt;roomId&gt;</c>, see <see cref="ImRoomApi"/>) and other online-only signals. It is
        /// delivered the moment it arrives, never repaired, never replayed, and moves no cursor; there is
        /// nothing to commit for it.
        /// Seq 为 0 的消息（聊天室等）到达即交付，不补洞、不重放、不动游标，也无需 Commit。
        /// </para>
        /// </remarks>
        public event Action<ImMessage> MessageReceived;

        /// <summary>
        /// The server closed this session deliberately. When <see cref="ImKick.IsTerminal"/> is set,
        /// the SDK has stopped and the player needs to be told — send them back to your login
        /// screen rather than leaving a spinner up forever.
        /// </summary>
        public event Action<ImKick> Kicked;

        /// <summary>
        /// A conversation fell further behind than <see cref="ImClientOptions.MaxAutoRepairSeq"/>
        /// and was skipped forward instead of backfilled.
        /// </summary>
        /// <remarks>
        /// The cursor is correct and new messages keep arriving normally, but the ones in between
        /// were never delivered. Reload the conversation from
        /// <see cref="ImMsgApi.HistoryAsync"/> — when the player opens it is soon enough. Raised on
        /// both paths that can skip a range: the resume run and a live message that jumped.
        /// </remarks>
        public event Action<string> ConversationNeedsReload;

        /// <summary>Former name of <see cref="ConversationNeedsReload"/>.</summary>
        [Obsolete("Renamed to ConversationNeedsReload to match sdk/CONTRACT.md §5.6. Removed in 2.0.")]
        public event Action<string> ConversationStale;

        /// <summary>
        /// The cursor store could not be read, so the SDK is running without one.
        /// </summary>
        /// <remarks>
        /// <para>
        /// Raised once, on the first connect. This is deliberately not a silent log line: a failed
        /// load and a fresh install are indistinguishable to the adoption branch, and adopting on a
        /// failed load destroys history that is sitting intact in your own database. So the SDK
        /// adopts nothing and persists nothing for the rest of the session.
        /// </para>
        /// <para>
        /// The correct response is to re-derive cursors from your own store and hand them back with
        /// <see cref="Commit"/> — which is monotonic precisely so that this works. The alternative
        /// is to accept a re-download.
        /// </para>
        /// </remarks>
        public event Action<ImCursorStoreException> CursorStoreFailed;

        /// <summary>
        /// A write to the cursor store failed. Raised on every failure.
        /// </summary>
        /// <remarks>
        /// The snapshot stays pending and the SDK writes it again on its own — after
        /// <see cref="ImClientOptions.CursorFlushInterval"/> (1 s when that is zero), doubling per
        /// consecutive failure to 30 s — until a write succeeds, or until this client is disconnected,
        /// logged out or disposed (<c>sdk/CONTRACT.md</c> §5.5). A store that has silently stopped
        /// saving looks exactly like a working one until the next cold start, and a lost adoption entry
        /// is a stretch of messages that cold start will skip.
        /// 游标写失败：保持待写、自己按退避重写（断开 / 登出后不再重试），每次失败都报出来。
        /// </remarks>
        public event Action<ImCursorStoreException> CursorStoreSaveFailed;

        /// <summary>
        /// A gap repair has been failing on this connection long enough for its retry to reach the
        /// 30 s ceiling (<c>sdk/CONTRACT.md</c> §5.10). Raised once per retry, not every 30 s.
        /// </summary>
        /// <remarks>
        /// The SDK keeps retrying while the socket stays open, and the next <c>conn.sync</c> run takes
        /// the conversation over after a reconnect; this is so that "this conversation cannot be
        /// repaired" is not invisible.
        /// 同连接补洞重试的退避到达 30 秒上限：报一次（每轮重试一次），之后照常重试。
        /// </remarks>
        public event Action<ImGapRepairFailure> GapRepairStillFailing;

        // ------------------------------------------------------------------ lifecycle

        /// <summary>
        /// Subscribes to a server push, decoded to its payload
        /// (<c>evt.typing</c>, <c>evt.read</c>, <c>evt.group</c>, …). Dispose to unsubscribe.
        /// </summary>
        /// <remarks>
        /// Do not subscribe to <see cref="ImPushTarget.Message"/> here: those frames arrive before
        /// gap repair, so a handler on them sees exactly the out-of-order jumps this SDK exists to
        /// hide. Use <see cref="MessageReceived"/>.
        /// </remarks>
        public IDisposable On(string target, Action<JsonValue> handler)
        {
            if (handler == null)
            {
                throw new ArgumentNullException("handler");
            }

            return _connection.On(target, delegate(ImFrame frame) { handler(frame.Data); });
        }

        /// <summary>
        /// Subscribes to <c>evt.desk</c>, decoded: what happened to a desk session, or to this
        /// agent's workbench. Dispose to unsubscribe.
        /// </summary>
        /// <remarks>
        /// Not an endpoint, so it lives here rather than on <see cref="Desk"/>. Frames arrive for
        /// agents; a player's half of the desk is the 1801–1807 notices in
        /// <see cref="MessageReceived"/>, which <see cref="ImDeskNotification.Read"/> tells apart
        /// from chat. A frame whose <c>event</c> this build does not know is dropped here rather
        /// than delivered half-built.
        /// 坐席侧的 evt.desk。event 不认识的帧在这里丢掉，而不是半成品地交给应用。
        /// </remarks>
        public IDisposable OnDeskEvent(Action<ImDeskEvent> handler)
        {
            if (handler == null)
            {
                throw new ArgumentNullException("handler");
            }

            return On(ImPushTarget.Desk, delegate(JsonValue data)
            {
                var deskEvent = ImPayload.Read<ImDeskEvent>(data);
                if (deskEvent.IsKnown)
                {
                    handler(deskEvent);
                }
            });
        }

        /// <summary>
        /// Subscribes to the <c>room.*</c> events inside <c>evt.system</c>, decoded: a mute set or
        /// lifted, a member kicked, a room destroyed. Dispose to unsubscribe.
        /// </summary>
        /// <remarks>
        /// Not an endpoint, so it lives here rather than on <see cref="Room"/>. It is a second reader
        /// of <c>evt.system</c> beside the device-log runner, and takes only the events whose name
        /// starts with <c>room.</c> — the device-log request and anything else on that target go on to
        /// their own handlers untouched. A <c>room.*</c> name this build does not know is delivered
        /// with its raw <see cref="ImRoomEvent.Body"/> rather than dropped. Room <i>messages</i> are not
        /// here: they are ordinary <see cref="MessageReceived"/> messages with <c>Seq</c> 0.
        /// evt.system 的第二个读者，只取 room.* 事件；设备日志请求等其余事件照旧交给各自的处理器。
        /// </remarks>
        public IDisposable OnRoomEvent(Action<ImRoomEvent> handler)
        {
            if (handler == null)
            {
                throw new ArgumentNullException("handler");
            }

            return On(ImPushTarget.System, delegate(JsonValue data)
            {
                var roomEvent = ImRoomEvent.FromSystemData(data);
                if (roomEvent != null)
                {
                    handler(roomEvent);
                }
            });
        }

        /// <summary>
        /// Subscribes to <c>evt.stream</c>, decoded: the opening, the pieces and the terminal frame of
        /// every streaming reply in this user's conversations. Dispose to unsubscribe.
        /// </summary>
        /// <remarks>
        /// <para>
        /// Not an endpoint, so it lives here rather than on <see cref="Msg"/>. <c>evt.stream</c> is its own
        /// push target, and nothing on it is a message: a frame has no seq, is never stored and is never
        /// resent, so it bypasses <see cref="MessageReceived"/>, the cursors and the gap repair entirely,
        /// and there is nothing to commit. The completed stream arrives separately, as an ordinary
        /// message on <see cref="MessageReceived"/> — repaired, cursored and committed like any other —
        /// before or after its terminal frame. Feed the frames to an <see cref="ImStreamAssembler"/> to
        /// get the text to draw. A frame without a stream id is dropped here rather than delivered
        /// half-built.
        /// </para>
        /// <para>
        /// evt.stream 是独立的推送目标，上面没有消息：没有 seq、不落库、不重发，所以完全绕开 MessageReceived、游标与补洞，
        /// 也无需 Commit。收尾后的那条普通消息另走 MessageReceived，可能早于也可能晚于终帧。
        /// </para>
        /// </remarks>
        public IDisposable OnStreamEvent(Action<ImStreamEvent> handler)
        {
            if (handler == null)
            {
                throw new ArgumentNullException("handler");
            }

            return On(ImPushTarget.Stream, delegate(JsonValue data)
            {
                var streamEvent = ImStreamEvent.FromData(data);
                if (streamEvent != null)
                {
                    handler(streamEvent);
                }
            });
        }

        /// <summary>Subscribes to a server push as a whole frame, for the id, status and traceId.</summary>
        public IDisposable OnFrame(string target, Action<ImFrame> handler)
        {
            return _connection.On(target, handler);
        }

        /// <summary>Opens the connection and completes once it is usable.</summary>
        public Task ConnectAsync(CancellationToken cancellationToken = default(CancellationToken))
        {
            // Connecting the same instance again re-enables write retries (§5.5). Posted, so it
            // lands after a Disconnect posted before it, never before.
            _dispatcher.Post(delegate { _writesClosed = false; });
            return _connection.ConnectAsync(cancellationToken);
        }

        /// <summary>
        /// Closes the connection and stops reconnecting. Committed cursors are flushed first and
        /// kept, so connecting again resumes from where this device left off.
        /// </summary>
        /// <remarks>
        /// This deliberately does <b>not</b> unregister for offline push — a dead socket is exactly
        /// the state push exists to serve. Signing a user out is
        /// <see cref="LogoutAsync"/>.
        /// </remarks>
        public void Disconnect()
        {
            _dispatcher.Post(delegate
            {
                DropRepairRetries();

                // The write this makes is attempted, and a failure of it raised, but a closed
                // instance retries nothing (§5.5): its late write would put an older snapshot over
                // whatever a newer client on the same store — a re-login — has written since.
                _writesClosed = true;
                FlushCursorsNow();
            });
            _connection.Close();
        }

        /// <summary>
        /// Signs the user out: unregisters this device for offline push, then closes the socket.
        /// </summary>
        /// <remarks>
        /// <para>
        /// The order is the whole point. After the socket closes there is no authenticated channel
        /// and the token cannot be removed at all, so a logout that disconnects first leaves the
        /// handset receiving the next user's notifications until the tenant backend cleans it up
        /// with <c>DELETE /v1/users/{userId}/push-tokens/{deviceId}</c>.
        /// </para>
        /// <para>
        /// A failed unregister does not stop the disconnect: a logout a network error can refuse is
        /// worse than a stale token. This does not clear the cursor store — cursors and your local
        /// messages share one lifetime, so clear both together or neither.
        /// </para>
        /// </remarks>
        public async Task LogoutAsync(CancellationToken cancellationToken = default(CancellationToken))
        {
            await Push.UnregisterQuietlyAsync(cancellationToken).ConfigureAwait(false);
            Disconnect();
        }

        /// <summary>Closes everything and releases the connection. Not reusable.</summary>
        /// <remarks>
        /// <b>Call it on the main thread</b> (the dispatcher thread — in Unity, from <c>OnDestroy</c>
        /// or <c>OnApplicationQuit</c>, not from a worker task). Its last cursor write runs on the
        /// calling thread; from any other thread it can overlap a write the dispatcher is making at
        /// the same moment, and the older snapshot may land last. 请在主线程（调度器线程）调用：
        /// 最后一次游标写在调用线程上执行，从别的线程调用可能与调度器上正在进行的写交叠，旧快照后落地。
        /// </remarks>
        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;

            ImMainThreadDispatcher.ApplicationSuspending -= HandleApplicationSuspending;

            // Before the connection goes: Close() posts through the dispatcher, and a flush queued
            // behind it would run against a client nobody is holding any more.
            DropRepairRetries();
            if (!_writesClosed)
            {
                _writesClosed = true;
                FlushCursorsNow();
            }
            else if (_flushTimer != null)
            {
                // Already closed by Disconnect / LogoutAsync, whose write was the one attempt (§5.5).
                // Writing the same pending snapshot again here would be the retry a closed instance
                // must not make: it would put an older snapshot over a newer client's on the same store.
                _flushTimer.Dispose();
                _flushTimer = null;
            }

            _connection.StateChanged -= HandleStateChanged;
            _connection.Kicked -= HandleKicked;
            _messageSubscription.Dispose();
            _systemSubscription.Dispose();
            _connection.Dispose();

            MessageReceived = null;
            StateChanged = null;
            Kicked = null;
            ConversationNeedsReload = null;
#pragma warning disable 618
            ConversationStale = null;
#pragma warning restore 618
            CursorStoreFailed = null;
            CursorStoreSaveFailed = null;
            GapRepairStillFailing = null;
        }

        // ------------------------------------------------------------------ cursors

        /// <summary>
        /// Tells the SDK that everything up to <paramref name="seq"/> in this conversation is
        /// durably stored on this device.
        /// </summary>
        /// <remarks>
        /// <para>
        /// Call it <i>after</i> the write to your own store has returned, not when the handler was
        /// entered. This is the number reported to the server on the next resume, and it is what
        /// decides whether a message that arrives while the app is closed is ever delivered.
        /// </para>
        /// <para>
        /// Monotonic: a lower seq is ignored rather than treated as an error, so re-deriving cursors
        /// from your own store on startup — the recovery path after
        /// <see cref="CursorStoreFailed"/> — is safe to do in any order.
        /// </para>
        /// <para>
        /// Never past a hole (sdk/CONTRACT.md §5.2(4)): a commit above what this process has received
        /// without a gap is remembered and lands, whole, once the gap is repaired; until then the
        /// stored and reported value does not move. A commit for a conversation the SDK has no record
        /// of at all — before the first connect, say — establishes its position the way an adoption
        /// does, and the next run repairs from the seq after it.
        /// 提交不越过洞：高于连续已收到的先记下，洞补上后整笔落下；没有任何记录的会话，提交直接确立位置。
        /// </para>
        /// <para>
        /// A game with no store of its own can call this straight from the message handler. That is
        /// honest — "durable" then means "as durable as this game gets" — and it still beats the SDK
        /// inferring it, because the choice is visible in your code rather than hidden in ours.
        /// </para>
        /// </remarks>
        public void Commit(string conversationId, long seq)
        {
            if (string.IsNullOrEmpty(conversationId) || seq <= 0)
            {
                return;
            }

            _dispatcher.Post(delegate { CommitInternal(conversationId, seq); });
        }

        /// <summary>
        /// Writes any pending commits through to the store now.
        /// </summary>
        /// <remarks>
        /// The SDK flushes before every resume, when Unity reports the app is being suspended, and
        /// on <see cref="Disconnect"/> and <see cref="Dispose"/>. Call it yourself from a save point
        /// of your own if you have one; it is cheap and does nothing when nothing has changed.
        /// </remarks>
        public void FlushCursors()
        {
            _dispatcher.Post(delegate { FlushCursorsNow(); });
        }

        /// <summary>
        /// Highest <c>seq</c> delivered to this process for a conversation, or 0. This is the value
        /// to pass to <see cref="ImConvApi.ReadAsync(string,long,CancellationToken)"/> when the
        /// player has read to the bottom.
        /// </summary>
        /// <remarks>
        /// Not the same as <see cref="CommittedSeqOf"/>, and not what gets reported to the server.
        /// After a reconnect this is reset to <c>max(committed, what this process received without a
        /// hole)</c> for every conversation, so within one process a reconnect does not replay what
        /// was already handed over; a cold start has nothing received yet and replays everything
        /// above the committed seq (sdk/CONTRACT.md §5.2).
        /// 重连后回到 max(已提交, 本进程连续已收到)：同一进程内交出过的不因重连再交一次；冷启动从已提交处重放。
        /// </remarks>
        public long DeliveredSeqOf(string conversationId)
        {
            if (string.IsNullOrEmpty(conversationId))
            {
                return 0;
            }

            lock (_inboxes)
            {
                Inbox inbox;
                return _inboxes.TryGetValue(conversationId, out inbox) ? Interlocked.Read(ref inbox.Delivered) : 0;
            }
        }

        /// <summary>Highest <c>seq</c> this conversation has been <see cref="Commit"/>ted to, or 0.</summary>
        public long CommittedSeqOf(string conversationId)
        {
            if (string.IsNullOrEmpty(conversationId))
            {
                return 0;
            }

            lock (_inboxes)
            {
                Inbox inbox;
                return _inboxes.TryGetValue(conversationId, out inbox) ? Interlocked.Read(ref inbox.Committed) : 0;
            }
        }

        /// <summary>Former name of <see cref="DeliveredSeqOf"/>.</summary>
        [Obsolete("Renamed to DeliveredSeqOf; the SDK now tracks a committed cursor as well. Removed in 2.0.")]
        public long CursorOf(string conversationId)
        {
            return DeliveredSeqOf(conversationId);
        }

        // ------------------------------------------------------- frozen legacy surface

        /// <summary>Sends a message. Prefer <see cref="ImMsgApi.SendAsync"/>.</summary>
        [Obsolete("Use im.Msg.SendAsync. Kept because it appears in every published sample; removed in 2.0.")]
        public Task<ImSendResult> SendAsync(
            ImSendRequest request,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return SendMessageAsync(request, cancellationToken);
        }

        /// <summary>
        /// Shorthand for a plain text message. Prefer
        /// <see cref="ImMsgApi.SendAsync(ImSendRequest,CancellationToken)"/>.
        /// </summary>
        /// <remarks>
        /// The replacement is <c>Msg.SendAsync</c> and not a namespaced <c>SendTextAsync</c>:
        /// <c>msg.sendText</c> is not an endpoint, so no such method exists on the typed surface in
        /// any of the five SDKs. This deprecation message used to name one, which taught the wrong
        /// shape every time somebody followed it.
        /// </remarks>
        [Obsolete("Use im.Msg.SendAsync(new ImSendRequest { … }). Kept because it appears in every published sample; removed in 2.0.")]
        public Task<ImSendResult> SendTextAsync(
            ImRecipient recipient,
            string text,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            if (text == null)
            {
                throw new ArgumentNullException("text");
            }

            return Msg.SendAsync(
                new ImSendRequest
                {
                    Recipient = recipient,
                    ContentType = ImMessageContentType.Text,
                    Content = Json.JsonValue.NewObject().Set("text", text),
                },
                cancellationToken);
        }

        /// <summary>Pages backwards through history. Prefer <see cref="ImMsgApi.HistoryAsync"/>.</summary>
        [Obsolete("Use im.Msg.HistoryAsync. Kept because it appears in every published sample; removed in 2.0.")]
        public Task<ImPage<ImMessage>> HistoryAsync(
            string conversationId,
            long beforeSeq = 0,
            int limit = 20,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return Msg.HistoryAsync(
                new ImHistoryRequest
                {
                    ConversationId = conversationId,
                    BeforeSeq = beforeSeq > 0 ? beforeSeq : (long?)null,
                    Limit = limit,
                },
                cancellationToken);
        }

        /// <summary>Recalls a message. Prefer <see cref="ImMsgApi.RecallAsync"/>.</summary>
        [Obsolete("Use im.Msg.RecallAsync. Kept because it appears in every published sample; removed in 2.0.")]
        public Task RecallAsync(
            string conversationId,
            long messageId,
            string reason = null,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return Msg.RecallAsync(
                new ImRecallMessageRequest
                {
                    ConversationId = conversationId,

                    // The request carries the id as a string, because the gateway reads it as a
                    // number written as one. This overload takes a long, so the conversion happens
                    // here — and it did not, which is why this assembly did not compile at all.
                    // 请求体里是字符串（网关按「写成字符串的数字」来读），而这个重载收的是 long：
                    // 换算要在这里做——它原本没有做，这也正是整个程序集根本编译不过的原因。
                    MessageId = messageId.ToString(CultureInfo.InvariantCulture),
                    Reason = reason,
                },
                cancellationToken);
        }

        /// <summary>Adds or removes a reaction. Prefer <see cref="ImMsgApi.ReactAsync"/>.</summary>
        [Obsolete("Use im.Msg.ReactAsync. Kept because it appears in every published sample; removed in 2.0.")]
        public Task ReactAsync(
            string conversationId,
            long messageId,
            string emoji,
            bool add = true,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return Msg.ReactAsync(
                new ImReactRequest
                {
                    ConversationId = conversationId,
                    MessageId = messageId.ToString(CultureInfo.InvariantCulture),
                    Emoji = emoji,
                    Add = add,
                },
                cancellationToken);
        }

        /// <summary>Reports typing. Prefer <see cref="ImMsgApi.TypingAsync"/>.</summary>
        [Obsolete("Use im.Msg.TypingAsync — the endpoint is msg.typing. Removed in 2.0.")]
        public Task SetTypingAsync(
            string conversationId,
            bool typing = true,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return Msg.TypingAsync(
                new ImTypingRequest { ConversationId = conversationId, Typing = typing },
                cancellationToken);
        }

        /// <summary>The conversation list. Prefer <see cref="ImConvApi.ListAsync"/>.</summary>
        [Obsolete("Use im.Conv.ListAsync — the endpoint is conv.list. Removed in 2.0.")]
        public Task<ImPage<ImConversationView>> ConversationsAsync(
            long updatedAfter = 0,
            string cursor = null,
            int limit = 50,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return Conv.ListAsync(
                new ImListConversationsRequest { UpdatedAfter = updatedAfter, Cursor = cursor, Limit = limit },
                cancellationToken);
        }

        /// <summary>Moves the read cursor. Prefer <see cref="ImConvApi.ReadAsync(string,long,CancellationToken)"/>.</summary>
        [Obsolete("Use im.Conv.ReadAsync — the endpoint is conv.read. Removed in 2.0.")]
        public Task MarkReadAsync(
            string conversationId,
            long readSeq,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return Conv.ReadAsync(conversationId, readSeq, cancellationToken);
        }

        /// <summary>Badge count. Prefer <see cref="ImConvApi.UnreadTotalAsync"/>, which returns a long.</summary>
        [Obsolete("Use im.Conv.UnreadTotalAsync — the endpoint is conv.unreadTotal. Removed in 2.0.")]
        public async Task<int> TotalUnreadAsync(CancellationToken cancellationToken = default(CancellationToken))
        {
            return (int)await Conv.UnreadTotalAsync(cancellationToken).ConfigureAwait(false);
        }

        // ------------------------------------------------------------------- invoke

        /// <summary>
        /// Escape hatch for any endpoint the typed surface does not cover — one a newer server added
        /// after this build, say.
        /// </summary>
        /// <remarks>
        /// It shares one code path with every typed method, so timeouts, cancellation and error
        /// mapping behave identically. It never touches a cursor: <c>InvokeAsync("msg.sync", …)</c>
        /// returns messages and moves nothing, because an escape hatch that quietly mutated sequence
        /// state would be unpredictable in exactly the situations it gets used in.
        /// </remarks>
        /// <example>
        /// <code>
        /// // An endpoint a newer server ships before this SDK types it (the name is illustrative):
        /// var reply = await im.InvokeAsync("feature.newCall", JsonValue.NewObject()
        ///     .Set("id", id));
        /// </code>
        /// </example>
        public Task<JsonValue> InvokeAsync(
            string target,
            JsonValue body = null,
            CancellationToken cancellationToken = default(CancellationToken))
        {
            return _connection.RequestAsync(target, body, cancellationToken);
        }

        /// <summary>Same, decoded to one of the SDK's payload types.</summary>
        /// <example>
        /// <code>
        /// var group = await im.InvokeAsync&lt;ImGroup&gt;("group.info",
        ///     JsonValue.NewObject().Set("groupId", groupId));
        /// </code>
        /// </example>
        public async Task<T> InvokeAsync<T>(
            string target,
            JsonValue body = null,
            CancellationToken cancellationToken = default(CancellationToken))
            where T : IImJsonPayload, new()
        {
            var data = await _connection.RequestAsync(target, body, cancellationToken).ConfigureAwait(false);
            return ImPayload.Read<T>(data);
        }

        /// <summary>Same, decoded to a list.</summary>
        public async Task<List<T>> InvokeListAsync<T>(
            string target,
            JsonValue body = null,
            CancellationToken cancellationToken = default(CancellationToken))
            where T : IImJsonPayload, new()
        {
            var data = await _connection.RequestAsync(target, body, cancellationToken).ConfigureAwait(false);
            return ImPayload.ReadList<T>(data);
        }

        /// <summary>Same, decoded to one page of a cursor-paginated list.</summary>
        public async Task<ImPage<T>> InvokePageAsync<T>(
            string target,
            JsonValue body = null,
            CancellationToken cancellationToken = default(CancellationToken))
            where T : IImJsonPayload, new()
        {
            var data = await _connection.RequestAsync(target, body, cancellationToken).ConfigureAwait(false);
            return ImPage<T>.FromJson(data, ImPayload.Read<T>);
        }

        // -------------------------------------------------------- internals: requests

        /// <summary>The one request path every typed method and <c>InvokeAsync</c> shares.</summary>
        internal Task<JsonValue> SendRequestAsync(
            string target,
            JsonValue body,
            CancellationToken cancellationToken)
        {
            return _connection.RequestAsync(target, body, cancellationToken);
        }

        /// <summary>Backs <see cref="ImMsgApi.SendAsync"/>, including the cursor bookkeeping.</summary>
        internal async Task<ImSendResult> SendMessageAsync(
            ImSendRequest request,
            CancellationToken cancellationToken)
        {
            if (request == null)
            {
                throw new ArgumentNullException("request");
            }

            if (request.Recipient.IsEmpty)
            {
                throw new ArgumentException(
                    "ImSendRequest.Recipient is required; build one with ImRecipient.User/Group/Conversation.",
                    "request");
            }

            var clientMsgId = !string.IsNullOrEmpty(request.ClientMsgId)
                ? request.ClientMsgId
                : NewClientMsgId();

            var body = request.ToJson(clientMsgId, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
            var data = await _connection.RequestAsync("msg.send", body, cancellationToken).ConfigureAwait(false);
            var result = ImSendResult.FromJson(data);

            // Our own message advances the delivered cursor, through the inbox rather than by
            // writing it here: if the server placed our send beyond the seq we had, something
            // arrived while we were sending and that hole is real. Adopting the number quietly
            // would hide it until the next reconnect. It does not advance the committed cursor —
            // the game has not stored the message yet, and this is not the place to guess.
            if (!string.IsNullOrEmpty(result.ConversationId) && result.Seq > 0)
            {
                Enqueue(result.ConversationId, InboxCommand.Reconcile(result.Seq));
            }

            return result;
        }

        /// <summary>
        /// Time prefix plus randomness: sortable in a log, and unique enough that two devices of the
        /// same user sending in the same millisecond cannot collide on the idempotency key.
        /// </summary>
        internal string NewClientMsgId()
        {
            var stamp = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds().ToString("x", CultureInfo.InvariantCulture);

            byte[] noise = new byte[6];
            lock (_random)
            {
                _random.NextBytes(noise);
            }

            var text = new StringBuilder(stamp.Length + 13);
            text.Append(stamp).Append('-');
            for (int i = 0; i < noise.Length; i++)
            {
                text.Append(noise[i].ToString("x2", CultureInfo.InvariantCulture));
            }

            return text.ToString();
        }

        // --------------------------------------------------------- internals: cursors

        private ImCursorSnapshot LoadSnapshot()
        {
            try
            {
                var loaded = _store.Load();
                if (loaded == null)
                {
                    return new ImCursorSnapshot();
                }

                // The account-switch guarantee, sdk/CONTRACT.md §5.3. The snapshot carries the
                // identity the SDK stamped on it, so a store that does nothing to keep two accounts
                // apart still cannot hand one player the other's position. The worst a shared store
                // can do is cost the earlier account a re-download — loud, logged and recoverable;
                // inherited cursors are silent, permanent, and look exactly like a working client.
                // 快照自带身份：即使存储没有按账号隔离，也不会把上一个账号的游标交给下一个账号。
                if (!string.IsNullOrEmpty(loaded.Scope) &&
                    !string.Equals(loaded.Scope, _scope.Key, StringComparison.Ordinal))
                {
                    _cursorScopeRejected = true;
                    ImLog.Warn(
                        "the cursor store holds cursors for '" + loaded.Scope + "' but this session " +
                        "is '" + _scope.Key + "'; starting clean rather than replaying another " +
                        "account's position. Key the store per account with " +
                        "ImCursorScope.StorageKey. See sdk/CONTRACT.md §5.3.");
                    return new ImCursorSnapshot();
                }

                return loaded;
            }
            catch (Exception error)
            {
                // Not a fresh install. A fresh install has nothing stored; this has something the
                // store could not read, and treating the two the same is how adoption destroys
                // history that is sitting intact in the game's own database.
                _cursorsUsable = false;
                _loadFailure = new ImCursorStoreException(_scope, error);
                ImLog.Error(_loadFailure.Message, error);
                return new ImCursorSnapshot();
            }
        }

        private void SeedInboxes(ImCursorSnapshot snapshot)
        {
            foreach (var entry in snapshot.ConvSeqs)
            {
                var inbox = InboxFor(entry.Key);
                inbox.Delivered = entry.Value;
                inbox.Committed = entry.Value;
                inbox.NoteEntry();
            }
        }

        /// <summary>
        /// The game says it has durably stored everything up to <paramref name="seq"/> — never past
        /// the received mark (sdk/CONTRACT.md §5.2(4), rule E).
        /// </summary>
        /// <remarks>
        /// A commit above the mark is remembered and lands, whole, when the mark reaches it; until
        /// then the stored and reported value does not move at all — not even partway up to the mark.
        /// Without this: a repair fails, the messages above the hole are handed over and committed, the
        /// process dies before the hole is repaired, and the next cold start reports a position above
        /// the hole. Nothing can ask for it again. A commit does not move the delivered cursor, except
        /// where it establishes the position of a conversation with no record at all.
        /// 提交不越过洞：高于 mark 的提交先记下，mark 追上之后整笔落下；在那之前存储与上报的值一点都不动。
        /// </remarks>
        private void CommitInternal(string conversationId, long seq)
        {
            var inbox = InboxFor(conversationId);

            if (seq <= Interlocked.Read(ref inbox.Committed))
            {
                // Monotonic: a lower seq is ignored rather than an error, so an app re-deriving
                // cursors from its own store can call this in any order.
                return;
            }

            long mark;
            if (!inbox.TryGetMark(out mark))
            {
                // No record at all — no snapshot entry, nothing received by this process. There is no
                // mark for the commit to be above and no hole the SDK knows of, so it establishes the
                // position the way an adoption does (§5.2(4)). Holding it instead would let the resume
                // run treat the conversation as first sight, adopt the server's maxSeq over it, and
                // drop everything between for good.
                // 没有任何记录的会话：commit 直接确立位置（像一次采纳），不挂起。
                SetCommitted(conversationId, inbox, seq);

                // Invariant 1 from §5.2: committed never exceeds delivered.
                if (seq > Interlocked.Read(ref inbox.Delivered))
                {
                    Interlocked.Exchange(ref inbox.Delivered, seq);
                }

                inbox.PendingCommit = 0;
                return;
            }

            if (seq > mark)
            {
                if (seq > inbox.PendingCommit)
                {
                    inbox.PendingCommit = seq;
                }

                return;
            }

            SetCommitted(conversationId, inbox, seq);
            if (seq >= inbox.PendingCommit)
            {
                inbox.PendingCommit = 0;
            }
        }

        private void SetCommitted(string conversationId, Inbox inbox, long seq)
        {
            Interlocked.Exchange(ref inbox.Committed, seq);
            inbox.NoteEntry();
            _snapshot.ConvSeqs[conversationId] = seq;
            MarkCursorsDirty();
        }

        /// <summary>The mark moved: a held commit it now covers lands, whole (§5.2(4)).</summary>
        private void ApplyPendingCommit(string conversationId, Inbox inbox)
        {
            var pending = inbox.PendingCommit;
            if (pending <= 0)
            {
                return;
            }

            long mark;
            if (!inbox.TryGetMark(out mark) || pending > mark)
            {
                return;
            }

            inbox.PendingCommit = 0;
            if (pending <= Interlocked.Read(ref inbox.Committed))
            {
                return;
            }

            SetCommitted(conversationId, inbox, pending);
        }

        /// <summary>A seq was handed to the game (or is this device's own send).</summary>
        private void MarkDelivered(string conversationId, Inbox inbox, long seq)
        {
            // Only ever forward: a repair can hand over a seq below the delivered cursor (a hole the
            // live path stepped past), and that must not pull the cursor back under messages already
            // handed over.
            if (seq > Interlocked.Read(ref inbox.Delivered))
            {
                Interlocked.Exchange(ref inbox.Delivered, seq);
            }

            if (inbox.NoteReceived(seq))
            {
                ApplyPendingCommit(conversationId, inbox);
            }
        }

        /// <summary>
        /// A <c>msg.sync</c> answer covered <c>[fromSeq, throughSeq]</c> completely. When the mark
        /// steps over it, the delivered cursor is at least there too — keeping
        /// <c>mark &lt;= delivered</c>, and with it the commit the mark now allows within
        /// <c>committed &lt;= delivered</c> (invariants 1 and 4).
        /// </summary>
        private void MarkRangeReceived(string conversationId, Inbox inbox, long fromSeq, long throughSeq)
        {
            if (!inbox.MarkRangeReceived(fromSeq, throughSeq))
            {
                return;
            }

            if (throughSeq > Interlocked.Read(ref inbox.Delivered))
            {
                Interlocked.Exchange(ref inbox.Delivered, throughSeq);
            }

            ApplyPendingCommit(conversationId, inbox);
        }

        /// <summary>
        /// Records an adoption and writes it through immediately.
        /// </summary>
        /// <remarks>
        /// The synchronous write is not an optimisation choice, it is the correctness one. If an
        /// adoption write is lost, the next cold start sees no entry for the conversation, adopts a
        /// <i>newer</i> <c>maxSeq</c>, and silently drops everything in between — the original bug,
        /// re-created by the debounce that was meant to be harmless. Ordinary commits may be
        /// coalesced because losing one costs a duplicate delivery; losing this one costs data.
        /// </remarks>
        private void AdoptFirstSight(string conversationId, long maxSeq)
        {
            if (!_cursorsUsable)
            {
                return;
            }

            var seq = Math.Max(0, maxSeq);
            var inbox = InboxFor(conversationId);
            Interlocked.Exchange(ref inbox.Delivered, seq);
            Interlocked.Exchange(ref inbox.Committed, seq);

            // Everything up to the adopted position counts as received: it is the contiguous base
            // from here. An adoption at 0 leaves a mark of 0 — "everything from 1 is owed" — which
            // is not the same as having no mark.
            inbox.RaiseMark(seq);
            inbox.NoteEntry();

            _snapshot.ConvSeqs[conversationId] = seq;
            ApplyPendingCommit(conversationId, inbox);
            _snapshotDirty = true;
            FlushCursorsNow();
        }

        private void MarkCursorsDirty()
        {
            if (!_cursorsUsable)
            {
                return;
            }

            _snapshotDirty = true;

            if (_flushInterval <= TimeSpan.Zero)
            {
                FlushCursorsNow();
                return;
            }

            if (_flushTimer != null)
            {
                return;
            }

            _flushTimer = _dispatcher.Schedule(_flushInterval, delegate
            {
                _flushTimer = null;
                FlushCursorsNow();
            });
        }

        private void FlushCursorsNow()
        {
            if (_flushTimer != null)
            {
                _flushTimer.Dispose();
                _flushTimer = null;
            }

            if (!_snapshotDirty || !_cursorsUsable)
            {
                return;
            }

            _snapshotDirty = false;

            try
            {
                // Stamped on every write. This is what the next launch — or the next account on
                // this device — reads to decide whether these cursors are theirs.
                _snapshot.Scope = _scope.Key;
                _store.Save(_snapshot);
                _failedWrites = 0;
            }
            catch (Exception error)
            {
                // Leave it dirty, retry on a timer of its own, and say so — a store that silently
                // stopped saving looks exactly like one that is working until the next cold start.
                // "The next flush retries" is not enough: a live first-sight adoption (§5.5) may be
                // the only write for a long time, and a process killed before any other write
                // cold-starts with no entry, adopts a newer maxSeq, and loses what landed in between.
                // This does not clear _cursorsUsable — the next write may well succeed.
                // 写失败：保持待写、自己安排重试（不等下一次无关的写），并照样报出。
                _snapshotDirty = true;
                _failedWrites++;
                ImLog.Warn("could not persist cursors for " + _scope, error);
                ScheduleWriteRetry();
                ImSafeEvent.Raise(
                    CursorStoreSaveFailed,
                    new ImCursorStoreException(
                        _scope,
                        "cursor store save failed for " + _scope + ": " + error.Message +
                        "; the SDK keeps the snapshot pending and writes it again (sdk/CONTRACT.md §5.5)",
                        error));
            }
        }

        /// <summary>Longest wait between two attempts to write a snapshot the store refused.</summary>
        private static readonly TimeSpan WriteRetryCeiling = TimeSpan.FromSeconds(30);

        /// <summary>
        /// After a failed write: try again after the flush interval (1 s when that is zero), doubling
        /// per consecutive failure to 30 s, until a write succeeds (§5.5). Shares the debounce timer —
        /// a pending one already covers it. A closed instance schedules nothing: the decision is taken
        /// here, at the moment of scheduling, not only when the instance is closed.
        /// </summary>
        private void ScheduleWriteRetry()
        {
            if (!_cursorsUsable || _writesClosed || _flushTimer != null)
            {
                return;
            }

            var baseDelay = _flushInterval > TimeSpan.Zero ? _flushInterval : TimeSpan.FromSeconds(1);
            var doublings = Math.Max(Math.Min(_failedWrites - 1, 16), 0);
            var delay = TimeSpan.FromMilliseconds(Math.Min(
                WriteRetryCeiling.TotalMilliseconds,
                baseDelay.TotalMilliseconds * Math.Pow(2, doublings)));

            _flushTimer = _dispatcher.Schedule(delay, delegate
            {
                _flushTimer = null;
                FlushCursorsNow();
            });
        }

        private Dictionary<string, long> CommittedMap()
        {
            var map = new Dictionary<string, long>(_snapshot.ConvSeqs.Count, StringComparer.Ordinal);
            foreach (var entry in _snapshot.ConvSeqs)
            {
                if (entry.Value > 0)
                {
                    map[entry.Key] = entry.Value;
                }
            }

            return map;
        }

        private void HandleApplicationSuspending()
        {
            // Straight through rather than posted: Unity is about to stop calling Update, so a
            // dispatcher post here may never run. Everything this touches is main-thread state and
            // OnApplicationPause is a main-thread callback.
            FlushCursorsNow();
        }

        // -------------------------------------------------------- internals: delivery

        private void HandleStateChanged(ImConnectionState state)
        {
            ImSafeEvent.Raise(StateChanged, state);

            if (!_loadFailureReported && _loadFailure != null)
            {
                // Surfaced here rather than from the constructor, where nobody has subscribed yet.
                // A connection-state moment is also the honest place for it: this is a session-wide
                // degradation, not a one-call failure.
                _loadFailureReported = true;
                ImSafeEvent.Raise(CursorStoreFailed, _loadFailure);
            }

            if (state != ImConnectionState.Open)
            {
                // The socket a pending repair retry was for is gone. The next run resets to the
                // baseline and lists the conversation again (the conversation cursor did not move —
                // §5.6 step 9), so it takes over.
                DropRepairRetries();
            }

            if (state == ImConnectionState.Open)
            {
                _connectionEpoch++;

                // Fire and forget: resume is best-effort by design, and every failure inside it is
                // handled there. Blocking the state callback on a network round trip would stall
                // the frame this runs on.
                var ignored = ResumeAsync();

                // §6.2 rule 1: re-register the push token on every connect, because the vendor may
                // have replaced it while the process was frozen and the server has no other way to
                // find out. An unchanged token costs no write; the server debounces it.
                Push.RegisterOnConnect();

                // Least urgent of the post-connect work: a device that cannot answer a log request
                // is still a device that can chat, and nothing here may delay gap repair.
                // 连接后最不紧急的一件：答不出日志请求的设备仍然是能聊天的设备。
                var alsoIgnored = _deviceLogs.CheckAsync();
            }
        }

        private void HandleKicked(ImKick kick)
        {
            ImSafeEvent.Raise(Kicked, kick);
        }

        /// <summary>
        /// Routes an <c>evt.system</c> frame to the device-log runner, and ignores everything else.
        /// </summary>
        /// <remarks>
        /// Fire and forget for the same reason the resume is: this runs on the frame the socket
        /// delivered on, and blocking it on an upload would stall the game.
        /// 与 resume 同理不等待：它跑在 socket 投递的那一帧上，卡在上传上会拖住游戏。
        /// </remarks>
        private void HandleSystemFrame(ImFrame frame)
        {
            var ignored = _deviceLogs.OnSystemEventAsync(frame.Data);
        }

        private void HandleMessageFrame(ImFrame frame)
        {
            var data = frame.Data;
            if (!data.IsObject)
            {
                return;
            }

            var message = ImMessage.FromJson(data);
            if (string.IsNullOrEmpty(message.ConversationId))
            {
                ImLog.Warn("dropped a message with no conversationId");
                return;
            }

            Enqueue(message.ConversationId, InboxCommand.Arrived(message));
        }

        private void Enqueue(string conversationId, InboxCommand command)
        {
            var inbox = InboxFor(conversationId);

            inbox.Commands.Enqueue(command);
            if (inbox.Draining)
            {
                // A repair is in flight for this conversation. Whatever just arrived waits behind
                // it, which is the whole point: delivering it now is the out-of-order jump.
                return;
            }

            var ignored = DrainAsync(conversationId, inbox);
        }

        private Inbox InboxFor(string conversationId)
        {
            lock (_inboxes)
            {
                Inbox inbox;
                if (!_inboxes.TryGetValue(conversationId, out inbox))
                {
                    inbox = new Inbox();
                    _inboxes[conversationId] = inbox;
                }

                return inbox;
            }
        }

        private async Task DrainAsync(string conversationId, Inbox inbox)
        {
            inbox.Draining = true;
            try
            {
                while (inbox.Commands.Count > 0)
                {
                    var command = inbox.Commands.Dequeue();
                    try
                    {
                        await ApplyAsync(conversationId, inbox, command).ConfigureAwait(false);
                    }
                    catch (Exception error)
                    {
                        // One malformed message must not take this conversation's queue down with
                        // it; the next arrival re-detects any gap it left behind. A repair that threw
                        // has not settled (§5.6 step 9).
                        ImLog.Warn("inbox command failed for " + conversationId, error);
                        if (command.Outcome != null)
                        {
                            command.Outcome.TrySetResult(RepairOutcome.Retry);
                        }
                    }
                }
            }
            finally
            {
                inbox.Draining = false;
            }
        }

        private async Task ApplyAsync(string conversationId, Inbox inbox, InboxCommand command)
        {
            switch (command.Kind)
            {
                case InboxCommandKind.Arrived:
                    await DeliverAsync(conversationId, inbox, command.Message).ConfigureAwait(false);
                    return;
                case InboxCommandKind.Repair:
                    var outcome = await RepairAsync(conversationId, inbox, command.FromSeq, command.ToSeq).ConfigureAwait(false);
                    if (command.Outcome != null)
                    {
                        command.Outcome.TrySetResult(outcome);
                    }

                    return;
                case InboxCommandKind.RetryRepair:
                    await RunRepairRetryAsync(conversationId, inbox, command.Retry).ConfigureAwait(false);
                    return;
                default:
                    // This device's own send: the same path as a pushed message, minus the handover.
                    await AdvanceToAsync(conversationId, inbox, command.FromSeq).ConfigureAwait(false);
                    return;
            }
        }

        private async Task DeliverAsync(string conversationId, Inbox inbox, ImMessage message)
        {
            // seq 0 means the message was never persisted (typing, presence, best-effort chat room
            // traffic): deliver it straight through and never let it move a cursor.
            if (message.Seq == 0)
            {
                Emit(message);
                return;
            }

            if (await AdvanceToAsync(conversationId, inbox, message.Seq).ConfigureAwait(false))
            {
                Emit(message);
            }
        }

        /// <summary>
        /// Brings a conversation up to a seq learned live — a pushed message, or the acknowledgement of
        /// this device's own send — and says whether that seq is new. One implementation for both, so
        /// the two cannot drift (sdk/CONTRACT.md §5.5, §5.7).
        /// </summary>
        /// <remarks>
        /// <para>
        /// <b>First sight</b> (no snapshot entry, nothing received by this process): adopt at
        /// <c>seq − 1</c> and write that through <b>before</b> anything is handed over (rule B).
        /// Without the entry the next cold start adopts a newer <c>maxSeq</c> and drops whatever landed
        /// while the game was closed. Not done while the store is unusable (§5.8) — then the seq simply
        /// starts the mark.
        /// </para>
        /// <para>
        /// <b>Known, and above <c>deliveredSeq + 1</c></b>: repair the hole first, deliver it, then
        /// advance — for an own-send acknowledgement as much as for a pushed message. "Known" is not
        /// "<c>deliveredSeq &gt; 0</c>": a conversation adopted at 0 whose first live seq is 3 owes 1
        /// and 2.
        /// </para>
        /// 实时首见：先按 seq−1 采纳并落盘，再交出；已知会话跳号（推送或自己发送的回执）：先补下面的洞，再推进。
        /// </remarks>
        private async Task<bool> AdvanceToAsync(string conversationId, Inbox inbox, long seq)
        {
            if (!inbox.Knows && _cursorsUsable)
            {
                AdoptFirstSight(conversationId, seq - 1);
            }

            var delivered = Interlocked.Read(ref inbox.Delivered);

            // Already seen. Duplicates are routine after a reconnect replay and must be silent.
            if (seq <= delivered)
            {
                return false;
            }

            if (inbox.Knows && seq > delivered + 1)
            {
                // A gap. Repair it before delivering this message, so the game never sees a
                // conversation jump forward and then fill in behind it. Whatever the outcome, this
                // message is handed over: a failed repair is retried on this connection (§5.10) and
                // the mark — not the delivered cursor — keeps the hole owed (§5.2(2)).
                await RepairAsync(conversationId, inbox, delivered + 1, seq - 1).ConfigureAwait(false);

                // The repair may have skipped past this message (an oversized gap moves the cursor to
                // the far end), in which case it is now a duplicate.
                if (seq <= Interlocked.Read(ref inbox.Delivered))
                {
                    return false;
                }
            }

            MarkDelivered(conversationId, inbox, seq);
            return true;
        }

        /// <summary>
        /// <see cref="RepairRangeAsync"/>, plus the same-connection retry when it failed retryably
        /// (sdk/CONTRACT.md §5.10). Every repair goes through here — live gap, own-send
        /// acknowledgement, resume run — so the three cannot differ in what happens after a failure.
        /// Runs on the conversation's own queue.
        /// </summary>
        private async Task<RepairOutcome> RepairAsync(string conversationId, Inbox inbox, long fromSeq, long toSeq)
        {
            var epoch = _connectionEpoch;
            var outcome = await RepairRangeAsync(conversationId, inbox, fromSeq, toSeq).ConfigureAwait(false);
            if (outcome == RepairOutcome.Retry)
            {
                ScheduleRepairRetry(conversationId, inbox, toSeq, epoch);
            }

            return outcome;
        }

        /// <summary>
        /// Fetches the inclusive range <c>[fromSeq, toSeq]</c> and delivers it in order, paging for
        /// as long as the server says there is more, and says what it came to.
        /// </summary>
        /// <remarks>
        /// <para>
        /// Paging is mandatory, not an optimisation. The server clamps <c>msg.sync</c> to 500
        /// messages, so a 900-seq range asked for in one call silently returns 500 and a client that
        /// ignores <c>hasMore</c> leaves the other 400 as a permanent hole — the exact failure the
        /// repair was for.
        /// </para>
        /// <para>
        /// The loop ends on <c>hasMore</c> and never on the message count.
        /// <c>hasMore</c> is computed on the raw window before messages hidden from this user are
        /// filtered out, so a page can come back short — even empty — with more still to come.
        /// </para>
        /// <para>
        /// Both entry points share this: a gap noticed on a live message and a gap the server
        /// reported on resume behave identically, including raising
        /// <see cref="ConversationNeedsReload"/> when the span is too large. A hole nobody is told
        /// about is the same defect as a hole nobody repairs.
        /// </para>
        /// <para>
        /// Three outcomes, not two (§5.6 step 9): settled (the window was answered in full, declined as
        /// oversized, or refused with a terminal code), retry (a retryable code or a transport
        /// failure), held (a code that a fresh token, an operator, a payment or a restore cures).
        /// 补洞三种结果：settled / retry / held。
        /// </para>
        /// </remarks>
        private async Task<RepairOutcome> RepairRangeAsync(string conversationId, Inbox inbox, long fromSeq, long toSeq)
        {
            var span = toSeq - fromSeq + 1;
            if (span <= 0)
            {
                return RepairOutcome.Settled;
            }

            if (span > _maxAutoRepair)
            {
                // Too far behind to backfill message by message. Accept the jump, keep the cursor
                // honest, and tell the game which conversation to reload from history.
                SkipForward(
                    conversationId,
                    inbox,
                    toSeq,
                    span.ToString(CultureInfo.InvariantCulture) + " messages behind");
                return RepairOutcome.Settled;
            }

            var cursor = fromSeq;

            for (int page = 0; cursor <= toSeq; page++)
            {
                if (page >= _maxRepairPages)
                {
                    // The loop cap is a guard against a server that reports hasMore forever; hitting
                    // it is a real hole, so it gets the same treatment an oversized gap does rather
                    // than being swallowed.
                    SkipForward(
                        conversationId,
                        inbox,
                        toSeq,
                        "repair did not finish within " + _maxRepairPages.ToString(CultureInfo.InvariantCulture) + " pages");
                    return RepairOutcome.Settled;
                }

                var limit = (int)Math.Min(toSeq - cursor + 1, ServerSyncPageLimit);
                var request = new ImSyncMessagesRequest
                {
                    ConversationId = conversationId,
                    FromSeq = cursor,
                    ToSeq = toSeq,
                    Limit = limit,
                    Ascending = true,
                };

                JsonValue data;
                try
                {
                    data = await _connection.RequestAsync("msg.sync", request.ToJson()).ConfigureAwait(false);
                }
                catch (Exception error)
                {
                    // Leave the gap rather than stalling the conversation — but say what kind of
                    // failure it was. Pages already handed over stay handed over; the mark kept them
                    // contiguous or did not move.
                    return ClassifyRepairFailure(conversationId, inbox, cursor, toSeq, error);
                }

                var result = ImSyncResult.FromJson(data);
                var messages = result.Messages;

                // Ascending was requested, but the ordering guarantee that matters is the one
                // enforced here: delivering a backfill out of order would recreate the very jump
                // the repair was for.
                messages.Sort(CompareBySeq);

                long highest = 0;
                for (int i = 0; i < messages.Count; i++)
                {
                    var message = messages[i];
                    if (message.Seq > highest)
                    {
                        highest = message.Seq;
                    }

                    // The duplicate test is the contiguous received mark, never the delivered cursor,
                    // for every conversation — committed or not (§5.2(2), rule A). The live path can
                    // push the delivered cursor past a hole whose own repair failed (12 handed over,
                    // 4..11 never fetched); judged against it, this window would drop 4..11 as
                    // "already seen" and the window mark below would then step over them for good.
                    // Against the mark, everything above it is handed over — the hole once, the seqs
                    // above it a second time (at-least-once). With no record at all, nothing returned
                    // is a duplicate.
                    // 判重一律按「连续已收到」（mark），而不是已送达：后者可能已越过一个补洞失败的洞。
                    long mark;
                    var fresh = !inbox.TryGetMark(out mark) || message.Seq > mark;
                    if (fresh)
                    {
                        MarkDelivered(conversationId, inbox, message.Seq);
                        Emit(message);
                    }
                }

                if (!result.HasMore)
                {
                    // The server answered the whole window: seqs in it that did not come back are
                    // hidden from this user, not missing, so the received mark may step over them.
                    MarkRangeReceived(conversationId, inbox, cursor, toSeq);
                    return RepairOutcome.Settled;
                }

                if (highest == 0)
                {
                    // Every row of the page was hidden from this user, and there is more. The server
                    // sets hasMore only when the raw window held `limit` rows, ascending from `cursor`
                    // with unique seqs — so every seq in [cursor, cursor + limit − 1] that exists was
                    // in it and is hidden: nothing there is owed, and the next page starts right after
                    // it (§5.9).
                    // 整页隐藏且 hasMore：[cursor, cursor+limit−1] 里存在的都被隐藏，从 cursor+limit 续翻。
                    MarkRangeReceived(conversationId, inbox, cursor, cursor + limit - 1);
                    cursor += limit;
                    continue;
                }

                if (highest < cursor)
                {
                    // No forward progress: hasMore, but the page told us nothing new. Same treatment
                    // as the page cap.
                    SkipForward(conversationId, inbox, toSeq, "repair made no progress past seq " +
                                                              cursor.ToString(CultureInfo.InvariantCulture));
                    return RepairOutcome.Settled;
                }

                MarkRangeReceived(conversationId, inbox, cursor, highest);
                cursor = highest + 1;
            }

            // hasMore on a page that already reached toSeq: the window has been read to its end.
            return RepairOutcome.Settled;
        }

        /// <summary>
        /// The three-way split of a failed <c>msg.sync</c> (sdk/CONTRACT.md §5.6 step 9, §5.10,
        /// §7.3–7.4).
        /// </summary>
        /// <remarks>
        /// Held codes (<c>1100</c>–<c>1102</c>, <c>1201</c>, <c>2101</c>, <c>2102</c>) are checked
        /// first: not settled, not retried here — <c>1201</c>, <c>2101</c> and <c>2102</c> are terminal
        /// for a business call, but the application comes back and the messages are still on the
        /// server. A retryable code, or a failure with no code at all (the transport), is retried.
        /// Anything else is terminal and handled exactly as an oversized range, so one conversation the
        /// user was removed from cannot hold the conversation cursor back for ever.
        /// held 码先判：不 settle、不在本连接重试；可重试或无错误码：重试；其余终局码：按超限处理并 settle。
        /// </remarks>
        private RepairOutcome ClassifyRepairFailure(string conversationId, Inbox inbox, long fromSeq, long toSeq, Exception error)
        {
            var failure = error as ImException;
            var range = conversationId + " [" + fromSeq.ToString(CultureInfo.InvariantCulture) + ".." +
                        toSeq.ToString(CultureInfo.InvariantCulture) + "]";

            inbox.LastRepairError = error;

            if (failure != null && IsRepairHeld(failure.Code))
            {
                ImLog.Warn("gap repair " + range + " refused with " +
                           failure.Code.ToString(CultureInfo.InvariantCulture) + "; left for the next conn.sync run");
                return RepairOutcome.Held;
            }

            if (failure == null || ImErrorCode.IsRetryable(failure.Code))
            {
                ImLog.Warn("gap repair " + range + " failed; retrying on this connection", error);
                return RepairOutcome.Retry;
            }

            ImLog.Warn("gap repair " + range + " refused with terminal " +
                       failure.Code.ToString(CultureInfo.InvariantCulture) + "; skipped as oversized");
            SkipForward(conversationId, inbox, toSeq, "repair refused with " + failure.Code.ToString(CultureInfo.InvariantCulture));
            return RepairOutcome.Settled;
        }

        /// <summary>
        /// Refusals that neither settle a repair nor are retried on the same connection
        /// (sdk/CONTRACT.md §7.3, "held for the SDK's own repair" — the only definition).
        /// 补洞的 held 码（契约 §7.3 一处定义）：1100–1102、1201、2101、2102。
        /// </summary>
        private static bool IsRepairHeld(int code)
        {
            return code == ImErrorCode.Unauthorized ||
                   code == ImErrorCode.TokenExpired ||
                   code == ImErrorCode.TokenInvalid ||
                   code == ImErrorCode.AppDisabled ||
                   code == ImErrorCode.AppSuspended ||
                   code == ImErrorCode.AppDeleted;
        }

        /// <summary>
        /// Arms (or widens) the conversation's retry. One entry per conversation: a second failure
        /// while one is pending only raises its <c>toSeq</c>, so two failed repairs cost one retry
        /// request, and the schedule is not pushed back by the second failure.
        /// </summary>
        private void ScheduleRepairRetry(string conversationId, Inbox inbox, long toSeq, int epoch)
        {
            // A repair that failed because its socket went away belongs to that socket. The next run
            // takes over; a retry armed now would fire on a connection that never saw the failure.
            if (epoch != _connectionEpoch || _connection.State != ImConnectionState.Open)
            {
                return;
            }

            var existing = inbox.Retry;
            if (existing != null && existing.Epoch == epoch)
            {
                existing.ToSeq = Math.Max(existing.ToSeq, toSeq);
                return;
            }

            if (existing != null && existing.Handle != null)
            {
                existing.Handle.Dispose();
            }

            var entry = new RepairRetry
            {
                Attempt = 1,
                ToSeq = toSeq,
                Epoch = epoch,
                LastError = inbox.LastRepairError,
            };
            inbox.Retry = entry;
            ArmRepairRetry(conversationId, inbox, entry);
        }

        private void ArmRepairRetry(string conversationId, Inbox inbox, RepairRetry entry)
        {
            // No cap on attempts (§5.10): the retry ends when it settles or the socket goes. But once
            // the backoff reaches its 30 s ceiling the game hears about it — once per entry, not every
            // 30 s — because "this conversation cannot be repaired" is otherwise invisible to it.
            // 不设次数上限；退避到达 30 秒上限时报一次（每个会话每轮重试一次）。
            if (!entry.ReportedCeiling && RepairRetryBackoff.BaseFor(entry.Attempt) >= RepairRetryBackoff.Ceiling)
            {
                entry.ReportedCeiling = true;
                var cause = entry.LastError as ImException;
                ImSafeEvent.Raise(GapRepairStillFailing, new ImGapRepairFailure(
                    conversationId,
                    entry.ToSeq,
                    entry.Attempt,
                    cause != null ? cause.Code : ImErrorCode.InternalError,
                    entry.LastError));
            }

            double sample;
            lock (_random)
            {
                sample = _random.NextDouble();
            }

            entry.Handle = _dispatcher.Schedule(RepairRetryBackoff.DelayFor(entry.Attempt, sample), delegate
            {
                entry.Handle = null;
                Enqueue(conversationId, InboxCommand.RetryRepairOf(entry));
            });
        }

        /// <summary>
        /// The retry itself, on the conversation's queue (so never concurrently with another repair of
        /// it). The range is taken <b>now</b>: <c>[mark + 1, max(deliveredSeq, toSeq)]</c> — a live
        /// message that moved the delivered cursor meanwhile widens it, and the <c>toSeq</c> term
        /// reaches a hole a resume run failed on, which lies entirely above the just-reset delivered
        /// cursor. Calls <see cref="RepairRangeAsync"/> directly, so a failure is not registered twice.
        /// </summary>
        private async Task RunRepairRetryAsync(string conversationId, Inbox inbox, RepairRetry entry)
        {
            if (!IsLiveRetry(inbox, entry))
            {
                return;
            }

            long mark;
            if (!inbox.TryGetMark(out mark))
            {
                inbox.Retry = null;
                return;
            }

            var fromSeq = mark + 1;
            var toSeq = Math.Max(Interlocked.Read(ref inbox.Delivered), entry.ToSeq);

            // Empty: something else (a live repair, a wider window) closed the hole meanwhile.
            var outcome = toSeq < fromSeq
                ? RepairOutcome.Settled
                : await RepairRangeAsync(conversationId, inbox, fromSeq, toSeq).ConfigureAwait(false);

            // Dropped while the request was out (socket closed, logout): the next run owns it now.
            if (!IsLiveRetry(inbox, entry))
            {
                return;
            }

            if (outcome == RepairOutcome.Retry)
            {
                entry.LastError = inbox.LastRepairError;
                entry.Attempt++;
                ArmRepairRetry(conversationId, inbox, entry);
                return;
            }

            // Settled, or held for a fresh token / re-enabling: either way not retried on this socket.
            inbox.Retry = null;
            inbox.LastRepairError = null;
        }

        private bool IsLiveRetry(Inbox inbox, RepairRetry entry)
        {
            return inbox.Retry == entry &&
                   entry.Epoch == _connectionEpoch &&
                   _connection.State == ImConnectionState.Open;
        }

        /// <summary>Cancels every pending retry and its timer. On leaving Open, on Disconnect and logout.</summary>
        private void DropRepairRetries()
        {
            lock (_inboxes)
            {
                foreach (var entry in _inboxes)
                {
                    var inbox = entry.Value;
                    if (inbox.Retry != null && inbox.Retry.Handle != null)
                    {
                        inbox.Retry.Handle.Dispose();
                        inbox.Retry.Handle = null;
                    }

                    inbox.Retry = null;
                    inbox.LastRepairError = null;
                }
            }
        }

        /// <summary>
        /// Moves both cursors and the mark to <paramref name="toSeq"/>, commits, and tells the game
        /// the range in between was skipped.
        /// </summary>
        /// <remarks>
        /// Both halves are mandatory. Skipping the cursor advance makes every later message look
        /// like a gap and re-request a range that has already been declined; skipping the event
        /// leaves a hole in the UI that nothing will ever mention.
        /// </remarks>
        private void SkipForward(string conversationId, Inbox inbox, long toSeq, string reason)
        {
            ImLog.Info("skipping " + conversationId + " forward to seq " +
                       toSeq.ToString(CultureInfo.InvariantCulture) + " (" + reason + ")");

            if (toSeq > Interlocked.Read(ref inbox.Delivered))
            {
                Interlocked.Exchange(ref inbox.Delivered, toSeq);
            }

            // A declined range is handed to the game as "reload", not as a hole to resume from.
            inbox.RaiseMark(toSeq);

            // The SDK commits here itself, which it otherwise never does, because there is nothing
            // for the game to store: these messages were never delivered and never will be. The mark
            // is at toSeq now, so the commit lands, and a held commit it covers lands with it.
            CommitInternal(conversationId, toSeq);
            ApplyPendingCommit(conversationId, inbox);

            RaiseNeedsReload(conversationId);
        }

        // ---------------------------------------------------------- internals: resume

        /// <summary>
        /// Runs after every (re)connect: asks the server what changed while we were away, adopts
        /// conversations this device has never seen, and repairs the rest.
        /// </summary>
        /// <remarks>
        /// <para>
        /// The server does the diffing. A device that has been offline for a week cannot usefully
        /// work out what it missed by pulling the whole conversation list and comparing, and a
        /// client that replays everything on every reconnect is a client that costs its tenant money
        /// every time a train goes through a tunnel.
        /// </para>
        /// <para>
        /// Two things here are easy to get wrong and are both silent when you do. <b>The run pages.</b>
        /// <c>conn.sync</c> returns at most 200 conversations at a time, and a user with more than
        /// that gets gaps reported only for the first page unless the client keeps asking.
        /// <b>The conversation cursor moves only when the run finishes.</b> The list is sorted by
        /// <c>updatedAt</c> descending, so page one holds the newest timestamp; a client that takes
        /// the maximum from page one and stops has pushed its cursor past every conversation on
        /// pages two onward, and the server filters on <c>updatedAt &gt; cursor</c> and will never
        /// return them again. Re-reading a page is free. Skipping one is permanent.
        /// </para>
        /// </remarks>
        private async Task ResumeAsync()
        {
            var generation = Interlocked.Increment(ref _resumeGeneration);

            try
            {
                // Everything committed since the last flush has to be on the wire in convSeqs, and
                // in the store, before the server is asked what we are missing.
                FlushCursorsNow();

                // §5.2 invariant 2. Without this the redelivered messages are dropped as duplicates
                // by the very cursor that was too far ahead, and the repair achieves nothing.
                ResetDeliveredToBaseline();

                string cursor = null;
                var runMaxUpdatedAt = _snapshot.ConversationCursor;
                var completed = false;

                // Rule C (§5.6 steps 8–9): one repair of this run that did not settle keeps the
                // conversation cursor where it was, so the next run lists that conversation again
                // even if it has gone quiet. Each repair reports through its conversation's queue.
                var outcomes = new List<Task<RepairOutcome>>();

                for (int page = 0; page < MaxResumePages; page++)
                {
                    var request = new ImResumeRequest
                    {
                        ConvSeqs = CommittedMap(),
                        ConversationCursor = _snapshot.ConversationCursor,
                        Cursor = cursor,
                        Limit = ImConnection.ResumePageSize,
                    };

                    var data = await _connection.RequestAsync("conn.sync", request.ToJson()).ConfigureAwait(false);

                    if (generation != Volatile.Read(ref _resumeGeneration))
                    {
                        // A newer connect superseded this run. Its cursor is the one that counts,
                        // and finishing this one would advance the conversation cursor on behalf of
                        // pages a dead socket read.
                        return;
                    }

                    var result = ImResumeResult.FromJson(data);
                    ApplyResumePage(result, ref runMaxUpdatedAt, outcomes);

                    if (!result.HasMore)
                    {
                        completed = true;
                        break;
                    }

                    if (string.IsNullOrEmpty(result.NextCursor))
                    {
                        // hasMore with no cursor is a server bug; stopping here without advancing
                        // the conversation cursor costs a re-read next time, which is the cheap
                        // half of the two ways to be wrong.
                        ImLog.Warn("conn.sync reported hasMore with no nextCursor; stopping the resume run");
                        break;
                    }

                    cursor = result.NextCursor;
                }

                if (!completed)
                {
                    return;
                }

                var outcomesOf = await Task.WhenAll(outcomes).ConfigureAwait(false);
                for (int i = 0; i < outcomesOf.Length; i++)
                {
                    if (outcomesOf[i] != RepairOutcome.Settled)
                    {
                        // Re-reading a page costs nothing; advancing past an unrepaired conversation
                        // means the server never lists it again while it stays quiet. A same-connection
                        // retry that later succeeds does not move it either: this run is over, and the
                        // next one re-reads the same pages for free.
                        return;
                    }
                }

                // A store that could not be read moves no cursor, not even in memory (§5.8): this run
                // adopted nothing it did not know, so moving past those conversations would stop the
                // next run listing them at all.
                if (_cursorsUsable &&
                    generation == Volatile.Read(ref _resumeGeneration) &&
                    runMaxUpdatedAt > _snapshot.ConversationCursor)
                {
                    _snapshot.ConversationCursor = runMaxUpdatedAt;
                    MarkCursorsDirty();
                }
            }
            catch (Exception error)
            {
                // Resume is best-effort. A failure here leaves every cursor untouched — including
                // the conversation cursor, which must not move for an interrupted run — so the next
                // arriving message detects its gap and repairs it the normal way.
                ImLog.Warn("resume after reconnect failed", error);
            }
        }

        /// <summary>Conversations pages one resume run may read before giving up.</summary>
        private const int MaxResumePages = 200;

        private void ApplyResumePage(ImResumeResult result, ref long runMaxUpdatedAt, List<Task<RepairOutcome>> outcomes)
        {
            var maxSeqById = new Dictionary<string, long>(StringComparer.Ordinal);
            var planned = new Dictionary<string, long>(StringComparer.Ordinal);

            for (int i = 0; i < result.Conversations.Count; i++)
            {
                var view = result.Conversations[i];
                if (string.IsNullOrEmpty(view.ConversationId))
                {
                    continue;
                }

                maxSeqById[view.ConversationId] = view.MaxSeq;

                if (view.UpdatedAt > runMaxUpdatedAt)
                {
                    runMaxUpdatedAt = view.UpdatedAt;
                }

                if (IsFirstSight(view.ConversationId))
                {
                    // Never seen here, so there is no history to replay into a UI that has never
                    // shown it. Adopt the server's position — and write it through synchronously,
                    // before the next page is asked for.
                    AdoptFirstSight(view.ConversationId, view.MaxSeq);
                    continue;
                }

                // Known: the range is ours to compute, from the baseline max(committed, mark)
                // (§5.6 step 3, rule A). The server diffs gapsFrom against convSeqs — the committed
                // seq — and only for a position above zero, so its entry is absent for a conversation
                // never committed and too low for one this process has received past its commit (a
                // replay of what was already handed over). Recorded even when the range is empty, so
                // that a gapsFrom entry below the baseline cannot win in step 4.
                // 已知会话一律自算起点 baseline+1；空区间也记下，免得服务端那个更低的 gapsFrom 顶上来。
                planned[view.ConversationId] = BaselineOf(view.ConversationId) + 1;
            }

            foreach (var gap in result.GapsFrom)
            {
                if (!planned.ContainsKey(gap.Key) && maxSeqById.ContainsKey(gap.Key))
                {
                    planned[gap.Key] = gap.Value;
                }
            }

            foreach (var repair in planned)
            {
                long toSeq;
                if (!maxSeqById.TryGetValue(repair.Key, out toSeq))
                {
                    continue;
                }

                if (toSeq - repair.Value + 1 <= 0)
                {
                    continue;
                }

                // Not settled unless the repair says so — a step that threw inside the queue counts
                // as failed (DrainAsync answers Retry for it).
                var outcome = new TaskCompletionSource<RepairOutcome>();
                outcomes.Add(outcome.Task);
                Enqueue(repair.Key, InboxCommand.Repair(repair.Value, toSeq, outcome));
            }
        }

        /// <summary>
        /// Where a reconnect resumes this conversation from: <c>max(committed, mark)</c> (§5.2(2)).
        /// </summary>
        private long BaselineOf(string conversationId)
        {
            lock (_inboxes)
            {
                Inbox inbox;
                return _inboxes.TryGetValue(conversationId, out inbox) ? inbox.BaselineSeq : 0;
            }
        }

        /// <summary>
        /// True when neither the restored snapshot nor this process has ever held a position for
        /// this conversation (§5.5).
        /// </summary>
        /// <remarks>
        /// The in-process half matters: a conversation delivered live on this socket but never
        /// committed has no snapshot entry, and treating it as first sight on the next reconnect
        /// would adopt the server's newest seq and drop everything the game had not stored yet.
        /// </remarks>
        private bool IsFirstSight(string conversationId)
        {
            lock (_inboxes)
            {
                Inbox inbox;
                return !_inboxes.TryGetValue(conversationId, out inbox) || !inbox.Knows;
            }
        }

        /// <summary>
        /// §5.2 invariant 2: <c>deliveredSeq := max(committedSeq, mark)</c> for <b>every</b>
        /// conversation, before the server is asked what we are missing (rule A).
        /// </summary>
        /// <remarks>
        /// Without it the repaired messages are dropped as duplicates by the very cursor that was too
        /// far ahead: the live path can carry the delivered cursor past a hole whose repair failed. The
        /// baseline is the mark and not the committed seq for a committed conversation too: going back
        /// to the commit would hand over again, on every reconnect, everything shown but not yet
        /// committed. Going back to the mark (never past a hole) costs nothing in safety: what lies
        /// below it was handed over, and only Commit decides what a cold start replays.
        /// 所有会话的重连基线都是 max(committedSeq, mark)：同一进程内交给过应用的不因重连再交一次。
        /// </remarks>
        private void ResetDeliveredToBaseline()
        {
            lock (_inboxes)
            {
                foreach (var entry in _inboxes)
                {
                    var inbox = entry.Value;
                    Interlocked.Exchange(ref inbox.Delivered, inbox.BaselineSeq);
                }
            }
        }

        // ----------------------------------------------------------- internals: plumbing

        private static int CompareBySeq(ImMessage left, ImMessage right)
        {
            return left.Seq.CompareTo(right.Seq);
        }

        private void Emit(ImMessage message)
        {
            ImSafeEvent.Raise(MessageReceived, message);
        }

        private void RaiseNeedsReload(string conversationId)
        {
            ImSafeEvent.Raise(ConversationNeedsReload, conversationId);
#pragma warning disable 618
            ImSafeEvent.Raise(ConversationStale, conversationId);
#pragma warning restore 618
        }

        private enum InboxCommandKind
        {
            Arrived = 0,
            Repair = 1,
            Reconcile = 2,
            RetryRepair = 3,
        }

        /// <summary>
        /// What a repair came to — three outcomes, not two (sdk/CONTRACT.md §5.6 step 9, §5.10).
        /// </summary>
        private enum RepairOutcome
        {
            /// <summary>Answered in full, declined as oversized, or refused with a terminal code.</summary>
            Settled = 0,

            /// <summary>A retryable code or a transport failure: retried on this connection with backoff.</summary>
            Retry = 1,

            /// <summary>A held code (§7.3): not settled and not retried on this connection.</summary>
            Held = 2,
        }

        private sealed class InboxCommand
        {
            internal InboxCommandKind Kind;
            internal ImMessage Message;
            internal long FromSeq;
            internal long ToSeq;

            /// <summary>Where a resume-run repair reports what it came to; null for every other command.</summary>
            internal TaskCompletionSource<RepairOutcome> Outcome;

            internal RepairRetry Retry;

            internal static InboxCommand Arrived(ImMessage message)
            {
                return new InboxCommand { Kind = InboxCommandKind.Arrived, Message = message };
            }

            internal static InboxCommand Repair(long fromSeq, long toSeq, TaskCompletionSource<RepairOutcome> outcome)
            {
                return new InboxCommand { Kind = InboxCommandKind.Repair, FromSeq = fromSeq, ToSeq = toSeq, Outcome = outcome };
            }

            internal static InboxCommand Reconcile(long seq)
            {
                return new InboxCommand { Kind = InboxCommandKind.Reconcile, FromSeq = seq };
            }

            internal static InboxCommand RetryRepairOf(RepairRetry retry)
            {
                return new InboxCommand { Kind = InboxCommandKind.RetryRepair, Retry = retry };
            }
        }

        /// <summary>One conversation's pending same-connection repair retry (§5.10). Dispatcher thread only.</summary>
        private sealed class RepairRetry
        {
            /// <summary>1-based number of the retry this entry will run next.</summary>
            internal int Attempt;

            /// <summary>Highest <c>toSeq</c> of the failed repairs folded into this entry.</summary>
            internal long ToSeq;

            /// <summary>The connection it belongs to; a retry never outlives its socket.</summary>
            internal int Epoch;

            /// <summary>Pending timer, or null while the retry waits in (or runs on) the conversation's queue.</summary>
            internal IDisposable Handle;

            /// <summary>The most recent failure, for the one report at the backoff ceiling.</summary>
            internal Exception LastError;

            /// <summary>Whether this entry has reported reaching the 30 s ceiling — once per entry.</summary>
            internal bool ReportedCeiling;
        }

        /// <summary>
        /// One conversation's delivery state: how far it has been delivered, how far it has been
        /// committed, and what is waiting.
        /// </summary>
        private sealed class Inbox
        {
            /// <summary>
            /// Highest seq handed to the game in this process. Fields rather than properties
            /// because <c>Interlocked.Read</c> needs one — a 64-bit read is not atomic on a 32-bit
            /// player, and the accessors are callable from any thread.
            /// </summary>
            internal long Delivered;

            /// <summary>Highest seq the game has said it stored. Mirrored into the cursor store.</summary>
            internal long Committed;

            internal readonly Queue<InboxCommand> Commands = new Queue<InboxCommand>();

            /// <summary>True while a command for this conversation is awaiting the network.</summary>
            internal bool Draining;

            /// <summary>
            /// A commit the game asked for that is still waiting for the mark (§5.2(4)); 0 if none.
            /// Dispatcher thread only.
            /// </summary>
            internal long PendingCommit;

            /// <summary>This conversation's pending same-connection repair retry, or null.</summary>
            internal RepairRetry Retry;

            /// <summary>The last <c>msg.sync</c> failure, for the retry's one report at the ceiling.</summary>
            internal Exception LastRepairError;

            /// <summary>"No received mark yet" — kept apart from a mark of 0 on purpose.</summary>
            private const long NoMark = -1;

            private readonly object _markLock = new object();

            /// <summary>
            /// The contiguous received mark (sdk/CONTRACT.md §5.2): the highest seq such that every
            /// seq up to it has been handed to the game by this process, or stepped over because a
            /// <c>msg.sync</c> window the server answered in full did not return it. Memory only:
            /// never written to the store, never reported in <c>convSeqs</c>, and — unlike
            /// <see cref="Delivered"/> — never cleared by the reconnect rewind.
            /// </summary>
            /// <remarks>
            /// It is what a conversation the game has been shown but has never committed resumes
            /// from, and what tells "we have never heard of this conversation" — where adoption is
            /// correct — apart from "we have heard of it and have not stored it yet", where adoption
            /// would be data loss. It is deliberately not the highest seq seen: that one is lifted
            /// over a hole by the first live message above it, and resuming from there loses the hole.
            /// 本进程已收到的连续高水位：只在内存，不写存储、不进 convSeqs，也不被重连的回退清掉。
            /// </remarks>
            private long _received = NoMark;

            /// <summary>
            /// True once the snapshot, an adoption or a commit has given this conversation a committed
            /// entry — an entry of 0 included. With no received mark, that entry is the mark's base.
            /// </summary>
            private bool _hasEntry;

            /// <summary>
            /// Not first sight (§5.5): the snapshot, an adoption or a commit gave it an entry, or this
            /// process has received something in it.
            /// </summary>
            internal bool Knows
            {
                get
                {
                    lock (_markLock)
                    {
                        return _hasEntry || _received != NoMark;
                    }
                }
            }

            /// <summary>
            /// The position a reconnect resumes this conversation from, for every conversation:
            /// <c>max(committed, mark)</c> (sdk/CONTRACT.md §5.2(2), rule A).
            /// </summary>
            internal long BaselineSeq
            {
                get
                {
                    long mark;
                    TryGetMark(out mark);
                    return Math.Max(Interlocked.Read(ref Committed), mark);
                }
            }

            /// <summary>
            /// Where the mark stands, or false when there is no record at all — "no record" and "a
            /// record of 0" are different answers (§5.2(2)) and are never collapsed into one default.
            /// </summary>
            internal bool TryGetMark(out long mark)
            {
                lock (_markLock)
                {
                    return TryGetMarkBase(out mark);
                }
            }

            /// <summary>Records that this conversation now has a committed entry.</summary>
            internal void NoteEntry()
            {
                lock (_markLock)
                {
                    _hasEntry = true;
                }
            }

            /// <summary>
            /// A seq was handed to the game (or is this device's own send). Moves the mark only
            /// contiguously; the first seq for a conversation with no base starts it.
            /// </summary>
            /// <returns>True when the mark moved.</returns>
            internal bool NoteReceived(long seq)
            {
                lock (_markLock)
                {
                    long mark;
                    if (!TryGetMarkBase(out mark))
                    {
                        // Nothing held for this conversation (only reachable when the store is
                        // unusable, so there was no live first-sight adoption): the first seq is where
                        // the mark starts. What came before it was never shown here.
                        _received = seq;
                        return true;
                    }

                    // Contiguous only. A seq past a hole does not move the mark — taking the
                    // maximum would step over the hole, and the next reconnect would resume from
                    // beyond a message nobody received.
                    if (seq == mark + 1)
                    {
                        _received = seq;
                        return true;
                    }

                    return false;
                }
            }

            /// <summary>
            /// A <c>msg.sync</c> answer covered <c>[fromSeq, throughSeq]</c> completely. Seqs inside
            /// it that did not come back are hidden from this user, not missing, so the mark may step
            /// over them — but only when the range starts at or below the mark's next seq.
            /// </summary>
            /// <returns>True when the mark moved.</returns>
            internal bool MarkRangeReceived(long fromSeq, long throughSeq)
            {
                if (throughSeq <= 0 || throughSeq < fromSeq)
                {
                    return false;
                }

                lock (_markLock)
                {
                    long mark;
                    if (!TryGetMarkBase(out mark))
                    {
                        return false;
                    }

                    if (fromSeq <= mark + 1 && throughSeq > mark)
                    {
                        _received = throughSeq;
                        return true;
                    }

                    return false;
                }
            }

            /// <summary>
            /// Lifts the mark to a position the SDK set itself — an adoption or a skip — which is the
            /// contiguous base from there on.
            /// </summary>
            internal void RaiseMark(long seq)
            {
                lock (_markLock)
                {
                    var current = _received == NoMark ? 0 : _received;
                    _received = Math.Max(Math.Max(0, seq), current);
                }
            }

            /// <summary>
            /// Where the mark stands: its own value, else the committed entry (an entry of 0 included
            /// — an adoption at 0 means "everything from 1 is owed"), else nothing. Never collapses
            /// "no record" and "a record of 0" into one default.
            /// </summary>
            private bool TryGetMarkBase(out long mark)
            {
                if (_received != NoMark)
                {
                    mark = _received;
                    return true;
                }

                if (_hasEntry)
                {
                    mark = Interlocked.Read(ref Committed);
                    return true;
                }

                mark = 0;
                return false;
            }
        }
    }

    /// <summary>
    /// The same-connection gap-repair retry schedule (sdk/CONTRACT.md §5.10) — a different schedule
    /// from the reconnect one, on purpose: the reconnect spreads a whole fleet across a node coming
    /// back up, while this retries one conversation's <c>msg.sync</c> on a socket that is still open.
    /// 1 s, doubling, base pinned at 30 s, ±20 % jitter around the base (a single wait at the ceiling
    /// is 24–36 s).
    /// 同连接补洞重试：1 秒起、每次翻倍、基数封顶 30 秒、围绕基数 ±20% 抖动——与重连的全抖动不是一套。
    /// </summary>
    internal static class RepairRetryBackoff
    {
        internal static readonly TimeSpan First = TimeSpan.FromSeconds(1);
        internal static readonly TimeSpan Ceiling = TimeSpan.FromSeconds(30);
        internal const double Jitter = 0.2;

        /// <summary>The un-jittered base for the 1-based <paramref name="attempt"/>-th retry: 1, 2, 4, 8, 16, then 30 s for good.</summary>
        internal static TimeSpan BaseFor(int attempt)
        {
            // Exponent clamped before it is used, so a conversation that fails for an hour cannot overflow it.
            var doublings = Math.Min(Math.Max(attempt - 1, 0), 5);
            var ms = Math.Min(Ceiling.TotalMilliseconds, First.TotalMilliseconds * Math.Pow(2, doublings));
            return TimeSpan.FromMilliseconds(ms);
        }

        /// <summary>The base ×[0.8, 1.2]; <paramref name="sample"/> is uniform in [0, 1).</summary>
        internal static TimeSpan DelayFor(int attempt, double sample)
        {
            return TimeSpan.FromMilliseconds(BaseFor(attempt).TotalMilliseconds * (1 - Jitter + 2 * Jitter * sample));
        }
    }

    /// <summary>
    /// Raised through <see cref="ImClient.GapRepairStillFailing"/>: a conversation's gap repair has
    /// failed long enough on this connection for its retry to reach the 30 s ceiling.
    /// </summary>
    public sealed class ImGapRepairFailure
    {
        internal ImGapRepairFailure(string conversationId, long toSeq, int attempts, int code, Exception lastError)
        {
            ConversationId = conversationId;
            ToSeq = toSeq;
            Attempts = attempts;
            Code = code;
            LastError = lastError;
        }

        /// <summary>The conversation whose hole is still open.</summary>
        public string ConversationId { get; private set; }

        /// <summary>The highest seq the retry is trying to reach.</summary>
        public long ToSeq { get; private set; }

        /// <summary>Failed attempts so far, the first repair included.</summary>
        public int Attempts { get; private set; }

        /// <summary>The last failure's error code, or <see cref="ImErrorCode.InternalError"/> when it had none (a transport failure).</summary>
        public int Code { get; private set; }

        /// <summary>The most recent failure.</summary>
        public Exception LastError { get; private set; }
    }
}
