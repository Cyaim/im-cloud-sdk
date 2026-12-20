import {
  ConnApi,
  ConvApi,
  DeskApi,
  DiagApi,
  FriendApi,
  GroupApi,
  KeysApi,
  MediaApi,
  ModerationApi,
  MsgApi,
  PushApi,
  RoomApi,
  UserApi,
} from './api.js';
import {
  ImConnection,
  type ConnectionOptions,
  type ConnectionState,
  type ImRequestOptions,
} from './connection.js';
import { REPAIR_RETRY_MAX_MS, repairRetryBase, repairRetryDelay } from './backoff.js';
import { ImCursorScope, ImCursors, type ImCursorSnapshot, type ImCursorStore } from './cursors.js';
import { readDeskEvent, type DeskEvent } from './desk.js';
import { ImDeviceLogs } from './devicelogs.js';
import { ImLog, inMemoryLogStore, type ImLogStore } from './logs.js';
import { readRoomEvent, type RoomEvent } from './room.js';
import { readStreamEvent, type StreamEvent } from './stream.js';
import type {
  ConversationView,
  ImMessage,
  SendMessageResult,
  SyncMessagesResult,
} from './models.js';
import {
  ImError,
  ImErrorCode,
  type ImFrame,
  type PagedResult,
  PushTarget,
  asId,
  asLong,
  isRetryableCode,
} from './protocol.js';

/**
 * The timer pair the same-connection repair retry runs on (CONTRACT §5.10). **Internal**: not on
 * `ImClientOptions` and not exported from the package — the other four SDKs drive the same retry with
 * their platform's virtual time, and an integrator able to swap it could switch the retry off. Tests
 * attach a fake clock with {@link withRepairTimers}.
 *
 * 同连接补洞重试用的定时器。内部接口：不在 ImClientOptions 上、包入口不导出；测试经 withRepairTimers 注入假时钟。
 */
export interface ImTimers {
  setTimeout(callback: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

const defaultTimers: ImTimers = {
  setTimeout(callback, ms) {
    const handle = setTimeout(callback, ms);
    // A pending retry is not a reason for a host process to stay alive: the socket it retries on is.
    (handle as { unref?: () => void }).unref?.();
    return handle;
  },
  clearTimeout(handle) {
    clearTimeout(handle as ReturnType<typeof setTimeout>);
  },
};

const repairTimers = new WeakMap<ImClientOptions, ImTimers>();

/**
 * Test seam: the client built from `options` runs its repair retry on `timers`. Lives in this module
 * only — `index.ts` does not export it, and the package `exports` map exposes nothing else.
 */
export function withRepairTimers(options: ImClientOptions, timers: ImTimers): ImClientOptions {
  repairTimers.set(options, timers);
  return options;
}

/**
 * Refusals that neither settle a repair nor are retried on the same connection (CONTRACT §7.3,
 * "held for the SDK's own repair"): `1100`–`1102` (a fresh token cures them), `1201` AppDisabled,
 * `2101` AppSuspended and `2102` AppDeleted (an operator, a payment or a restore within the
 * protection period brings the application back, and its messages are still on the server). Settling
 * on any of them would step the cursors over those messages for good. Numeric on purpose: the shared
 * error table names `2101`/`2102` in no client SDK yet, and the parity guard requires a code two SDKs
 * name to be named by all five.
 *
 * 补洞的 held 码（契约 §7.3 一处定义）：1100–1102、1201、2101、2102——既不 settle、也不在本连接重试。
 */
const REPAIR_HELD_CODES: ReadonlySet<number> = new Set([1100, 1101, 1102, 1201, 2101, 2102]);

/**
 * What a repair came to — three outcomes, not two (CONTRACT §5.6 step 9, §5.10):
 *
 * - `settled` — the server answered the window in full, the range was declined as oversized, or the
 *   server refused it with a terminal code (handled exactly as oversized). Nothing is owed.
 * - `retry` — a retryable code (`1000`/`1003`/`1004`/`1005`) or a transport failure. Not settled;
 *   retried on this connection with backoff.
 * - `held` — a code in {@link REPAIR_HELD_CODES}. Not settled and **not** retried on this connection:
 *   the next `conn.sync` run takes it over.
 *
 * 补洞三种结果：settled（答完整 / 超限放弃 / 终局错误码按超限处理）、retry（可重试或传输失败，同连接退避重试）、
 * held（1100–1102、1201、2101、2102：既不算 settled，也不在本连接重试，交给下一轮）。
 */
type RepairOutcome = 'settled' | 'retry' | 'held';

/** One conversation's pending same-connection retry. */
interface RepairRetry {
  /** 1-based number of the retry this entry will run next. */
  attempt: number;
  /** Highest `toSeq` of the failed repairs folded into this entry. */
  toSeq: number;
  /** The connection it belongs to; a retry never outlives its socket. */
  epoch: number;
  /** Pending timer, or `null` while the retry waits in (or runs on) the conversation's queue. */
  handle: unknown;
  /** The most recent failure, for the one report at the backoff ceiling. */
  lastError: unknown;
  /** Whether this entry has reported reaching the 30 s ceiling — once per entry, not every 30 s. */
  reportedCeiling: boolean;
}

export interface ImClientOptions extends ConnectionOptions {
  /**
   * The signed-in user.
   *
   * Required because the cursor store is scoped `(endpoint host, appId, userId)`: without the user
   * id, account switching on a shared device hands one user the other's cursors, which is silent
   * cross-account data loss wearing the costume of a fast login (CONTRACT §5.3). The token already
   * names this user; the SDK does not parse tokens.
   */
  userId: string;

  /**
   * Where cursors live between runs. **Required, deliberately.**
   *
   * There is no implicit default. Defaulting to no persistence is what produced the cold-start
   * data-loss bug; defaulting to *some* persistence would mean guessing where an app may write, and
   * a wrong guess about that is worse than a compile error. `ImCursorStore.inMemory()` is the
   * explicit way to say "I accept re-downloading", and it says so in the console once.
   */
  cursorStore: ImCursorStore;

  /**
   * Largest gap the client repairs message-by-message. Beyond it the cursor still advances and
   * `conversationNeedsReload` fires, so the application reloads that conversation from history
   * instead — replaying fifty thousand messages to catch up helps nobody.
   *
   * Above 500 this does not buy a bigger `msg.sync` call, because 500 is the server's ceiling. It
   * buys more iterations of the repair loop, which is fine and intended.
   */
  maxAutoRepairSeq?: number;

  /** How long an ordinary commit may sit unwritten, in ms. Floor 0. Adoption ignores it. */
  cursorFlushIntervalMs?: number;

  /** Conversations per `conn.sync` page. The server clamps to 1…500; anything else becomes 200. */
  syncPageLimit?: number;

  /**
   * Where the SDK's own runtime log lives between runs. **Optional, and the default is honest.**
   *
   * Supplying one is what makes "pull a log from that handset" answer questions about anything
   * before the current process — a crash, a night the app was closed, the reconnect storm at 3am.
   * Supplying none keeps a bounded ring in memory, which answers "what is happening now" completely
   * and "what happened when it crashed" not at all; the console shows which of the two a support
   * engineer is looking at, because a three-minute log and a seven-day log are otherwise identical.
   *
   * The SDK does not pick a location for you — see `ADR-003`, and {@link ImCursorStore} for the
   * same rule applied to cursors. On Android that would be app-private storage, on iOS `Documents`
   * or `Library/Caches` (whose backup behaviour differs, and "do chat logs reach iCloud" is a
   * question you answer to a regulator), on the web IndexedDB you may be obliged to clear on logout
   * and cannot clear if you do not know it exists.
   *
   * SDK 不替你选写入位置：那个选择的后果由你承担。不提供也是一个完整的选择——
   * 内存环形缓冲只覆盖本次进程，而控制台会把这个区别显示出来。
   */
  logStore?: ImLogStore;
}

export type MessageListener = (message: ImMessage) => void;
export type EventListener<T = unknown> = (payload: T) => void;

/**
 * A conversation the SDK deliberately did not backfill: the span was wider than
 * `maxAutoRepairSeq`, the cursor has been moved to the far end, and the application should reload
 * this conversation from `msg.history`.
 *
 * Both halves of that are mandatory. Advancing the cursor without the event leaves a hole in the
 * UI that nothing will ever mention; raising the event without advancing makes every later message
 * look like a gap and re-request a range that has already been declined.
 */
export type ConversationReloadListener = (conversationId: string) => void;

/** Repair loops are bounded so a server bug cannot spin a client forever. */
const MAX_REPAIR_ITERATIONS = 64;

/** Same idea for the resume run: 200 conversations a page, so this is 20,000 conversations. */
const MAX_SYNC_PAGES = 100;

/** `MessageService.SyncAsync` clamps to this, so asking for more is asking for silence. */
const SERVER_SYNC_CEILING = 500;

/**
 * The client applications actually use.
 *
 * Beyond wrapping commands, this owns the two things every correct IM client must do and most
 * hand-rolled ones do not:
 *
 * 1. **Gap repair.** It notices when an arriving `seq` skips a number and pulls the missing range
 *    before delivering the message that revealed it, so the application never sees a conversation
 *    jump forward and then fill in behind it.
 * 2. **Cursors that survive the process.** `deliveredSeq` in memory, `committedSeq` in the store
 *    you supplied. The second is what makes a cold start ask for the messages that arrived while
 *    the app was closed instead of quietly adopting the server's position and losing them —
 *    see `cursors.ts` and CONTRACT §5.
 *
 * Delivery is therefore **at-least-once**. Reconnects, repairs and an uncommitted crash all
 * redeliver. **Be idempotent on `messageId`.**
 *
 * 除了包装命令，它做两件多数自研客户端没做的事：跳号补洞，以及跨进程存活的游标。
 * 投递语义是至少一次——重连、补洞、未提交就崩溃都会重复投递，应用必须按 messageId 幂等。
 */
export class ImClient {
  private readonly connection: ImConnection;
  private readonly cursors: ImCursors;

  private readonly messageListeners = new Set<MessageListener>();
  private readonly reloadListeners = new Set<ConversationReloadListener>();
  private readonly errorListeners = new Set<(error: ImError) => void>();

  /**
   * One promise chain per conversation.
   *
   * This is what makes "for a given conversation, messages reach the application in seq order and
   * never concurrently" true rather than aspirational: a live message that arrives during a repair
   * waits behind it instead of overtaking it, and two repairs for one conversation cannot run at
   * once. Different conversations still proceed in parallel.
   */
  private readonly chains = new Map<string, Promise<void>>();

  private readonly maxAutoRepair: number;
  private readonly syncPageLimit: number;

  /**
   * Failed repairs waiting to be retried on this connection, one per conversation (CONTRACT §5.10).
   * Cleared whenever the connection leaves `open`: the next run's reset and listing take over, and a
   * timer from an old socket firing on a new one would race that run's own repair.
   */
  private readonly repairRetries = new Map<string, RepairRetry>();
  /** The last `msg.sync` failure per conversation, for the retry's one report at the ceiling. */
  private readonly lastRepairError = new Map<string, unknown>();
  private readonly timers: ImTimers;

  /** Bumped on every `open`; a retry belongs to the connection it was scheduled on. */
  private connectionEpoch = 0;

  private prepared: Promise<void> | null = null;
  private resumeGeneration = 0;
  private pushWarned = false;
  private suspendHooked = false;

  private readonly deviceLogs: ImDeviceLogs;

  readonly conn: ConnApi;
  readonly msg: MsgApi;
  readonly conv: ConvApi;
  readonly user: UserApi;
  readonly friend: FriendApi;
  readonly group: GroupApi;
  readonly media: MediaApi;
  readonly push: PushApi;
  readonly moderation: ModerationApi;

  /**
   * `desk.*` — the customer-service desk (T4), typed because a customer asked for it.
   *
   * The first tier-4 namespace on this client (`room` is the second, `keys` the third). It is here
   * rather than behind `invoke()` because the desk is a product built on this platform rather than an
   * optional endpoint group: a visitor widget and an agent workbench are both ordinary applications of this SDK, and
   * neither should have to hand-write nine request shapes to be one.
   */
  readonly desk: DeskApi;

  /**
   * `room.*` — chat rooms (T4), typed whole: join, quit, send, onlineCount, memberList, mute, kick.
   *
   * Room messages carry `seq: 0` and reach `onMessage` without ever touching gap repair or a cursor;
   * room events arrive through {@link ImClient.onRoomEvent}. Membership belongs to the connection, so
   * rejoin after a reconnect — the SDK does not do it for you.
   */
  readonly room: RoomApi;

  /**
   * `keys.*` — the end-to-end encryption key directory (T4), typed whole: publish, upload, remaining,
   * claim, devices, revoke, safetyNumber.
   *
   * **The SDK performs no cryptography**: key material is opaque strings passed through unchanged, and
   * generating, signing and verifying are the application's. `claim` consumes one of the peer's
   * one-time keys, so it is never retried for you. Callable whether or not the app's `e2ee.enabled`
   * is set.
   * SDK 不做加密运算，密钥材料原样透传；claim 会消耗对方一把一次性密钥，SDK 不替你重试。与 e2ee.enabled 无关。
   */
  readonly keys: KeysApi;

  readonly diag: DiagApi;

  /**
   * The SDK's own runtime log. Written by the SDK, read when the server asks for it.
   *
   * Exposed so an application can add its own lines — the ones that explain what the *user* was
   * doing when it went wrong, which the SDK cannot see and which are usually the half that makes a
   * log worth reading.
   * 公开出来是为了让应用写自己的行：SDK 看不见用户当时在做什么，而那往往是让日志值得读的那一半。
   */
  readonly log: ImLog;

  constructor(private readonly options: ImClientOptions) {
    this.connection = new ImConnection(options);
    this.maxAutoRepair = options.maxAutoRepairSeq ?? 500;
    this.syncPageLimit = options.syncPageLimit ?? 200;
    this.timers = repairTimers.get(options) ?? defaultTimers;

    this.cursors = new ImCursors(options.cursorStore, {
      scope: ImCursorScope.of(options.endpoint, options.appId, options.userId),
      flushIntervalMs: options.cursorFlushIntervalMs,
      onError: (error) => this.raise(error),
    });

    const io = {
      request: <T>(target: string, body?: unknown, requestOptions?: ImRequestOptions) =>
        this.connection.request<T>(target, body, requestOptions),
    };

    this.conn = new ConnApi(io);
    this.msg = new MsgApi(io, (result) => this.rememberOwnSend(result), () => this.newClientMsgId());
    this.conv = new ConvApi(io);
    this.user = new UserApi(io);
    this.friend = new FriendApi(io);
    this.group = new GroupApi(io);
    this.media = new MediaApi(io);
    this.push = new PushApi(io, () => this.connection.currentState === 'open');
    this.moderation = new ModerationApi(io);
    this.desk = new DeskApi(io);
    this.room = new RoomApi(io, () => this.newClientMsgId());
    this.keys = new KeysApi(io);
    this.diag = new DiagApi(io);

    // Defaulted rather than required, unlike the cursor store, and the asymmetry is deliberate:
    // losing cursors loses a user's messages, while losing logs loses a diagnostic. Requiring a
    // store here would make every integration answer a question about a feature most of them will
    // never use, and the honest default says out loud what it costs (ADR-003).
    // 与游标存储不同，这里有默认值，而这个不对称是刻意的：丢游标丢的是用户的消息，
    // 丢日志丢的是一次排障。在这里设成必填，等于让每一次接入回答一个多数人永远用不上的问题。
    this.log = new ImLog(options.logStore ?? inMemoryLogStore());
    this.deviceLogs = new ImDeviceLogs(
      {
        requests: () => this.diag.logRequests(),
        answer: (answer) => this.diag.logUploaded(answer),
      },
      this.log,
    );

    this.connection.on(PushTarget.Message, (frame) => this.handleMessage(frame));

    // A log request arrives inside evt.system rather than on a target of its own, so a client built
    // before this feature existed receives an action it does not recognise and ignores it. A new
    // target would instead be silently dropped by every existing build, and there would be no way
    // to tell that apart from a device that was offline (ADR-003).
    // 日志请求走 evt.system 里的一个 action 而不是新事件名：
    // 本功能出现之前构建的客户端会收到一个不认识的 action 并忽略它，那是正确行为。
    this.connection.on(PushTarget.System, (frame) => {
      void this.deviceLogs.onSystemEvent(frame.body?.data, options.deviceId);
    });

    this.connection.onState((state) => {
      // Every transition, into the log. "Was it even connected at the time" is the first question
      // asked about every report that starts with "the message never arrived", and it is the one
      // question a server-side log cannot answer: a socket this client never opened leaves no
      // trace on the other side.
      // 每一次状态迁移都记：以「消息没到」开头的每一份反馈，第一个问题都是「它当时连上了吗」——
      // 而这恰恰是服务端日志答不了的：一条这个客户端从未打开的连接，在那一侧不留痕迹。
      this.log.info(`connection ${state}`);

      if (state === 'open') {
        this.connectionEpoch++;
        void this.onConnected();
      } else {
        // The socket a pending retry was for is gone. The next run resets to the baseline and lists
        // the conversation again (conversationCursor did not move — §5.6 step 9), so it takes over.
        this.dropRepairRetries();
      }
    });
  }

  get state(): ConnectionState {
    return this.connection.currentState;
  }

  onState(listener: (state: ConnectionState) => void): () => void {
    return this.connection.onState(listener);
  }

  /** Fires for every message, in seq order per conversation, gaps already repaired. */
  onMessage(listener: MessageListener): () => void {
    this.messageListeners.add(listener);
    return () => this.messageListeners.delete(listener);
  }

  /** Subscribes to any other server event by target name. */
  onEvent<T>(target: string, listener: EventListener<T>): () => void {
    return this.connection.on(target, (frame) => listener(frame.body?.data as T));
  }

  /**
   * Subscribes to `evt.desk`, decoded.
   *
   * A thin wrapper over {@link ImClient.onEvent} and not an endpoint, so it lives here rather than
   * on `im.desk` — a method on a namespace names a target, and `desk.onEvent` is not one. What it
   * adds is the decode: the listener gets a {@link DeskEvent} narrowed on `event`, and a frame this
   * build cannot make sense of is dropped here instead of reaching the application as an `any` that
   * looks fine until a field is missing.
   *
   * Frames arrive on this target for **agents**, not for customers. A customer's half of the desk
   * comes through `onMessage` as the 1801-1807 notices — see `readDeskNotification`.
   */
  onDeskEvent(listener: (event: DeskEvent) => void): () => void {
    return this.connection.on(PushTarget.Desk, (frame) => {
      const event = readDeskEvent(frame.body?.data);
      if (event) listener(event);
    });
  }

  /**
   * Subscribes to the chat-room events on `evt.system` — `room.muted`, `room.kicked`,
   * `room.destroyed`, and any `room.*` a newer server adds — decoded.
   *
   * An additional listener on that target, not a replacement: `evt.system` also carries the device
   * log request, which the client answers on its own subscription, so this one keeps only `room.*`
   * and leaves every other frame alone. Lives here rather than on `im.room` for the reason
   * {@link onDeskEvent} does — a method on a namespace names a target, and `room.onEvent` is not one.
   * 只是 evt.system 上多挂的一个监听者：那条通道还承载设备日志请求，由客户端自己的订阅处理，这里只认 room.*。
   */
  onRoomEvent(listener: (event: RoomEvent) => void): () => void {
    return this.connection.on(PushTarget.System, (frame) => {
      const event = readRoomEvent(frame.body?.data);
      if (event) listener(event);
    });
  }

  /**
   * Subscribes to `evt.stream` — the frames of a streaming reply (`msg.streamBegin` … `streamComplete`
   * / `streamAbort`), decoded and classified by {@link StreamEvent.phase}. Feed them to a
   * `StreamAssembler` to get the text so far.
   *
   * **These frames are not messages and never become one here.** They carry no seq, are never stored
   * or resent, and touch no cursor and no gap repair; a dropped fragment is simply missing. The
   * finished message is delivered separately through {@link onMessage} — with a real seq, through the
   * ordinary cursor and gap-repair path, to the producer's own connection as well — in either order
   * relative to the terminal frame; pair them on `messageId`. Lives here rather than on `im.msg` for
   * the reason {@link onDeskEvent} does: a method on a namespace names a target.
   * 这些帧不是消息、也不会在这里变成消息：没有 seq、不落库、不重发，不碰游标与补洞。
   * 最终消息另经 onMessage 到达（带真实 seq、走正常的游标与补洞，生产者自己的连接也会收到），
   * 与终帧先后不定，按 messageId 配对。
   */
  onStreamEvent(listener: (event: StreamEvent) => void): () => void {
    return this.connection.on(PushTarget.Stream, (frame) => {
      const event = readStreamEvent(frame.body?.data);
      if (event) listener(event);
    });
  }

  /** A conversation the SDK declined to backfill. Reload it from `msg.history`. */
  onConversationNeedsReload(listener: ConversationReloadListener): () => void {
    this.reloadListeners.add(listener);
    return () => this.reloadListeners.delete(listener);
  }

  /**
   * SDK-level failures that have no caller to reject: a cursor store that will not load or save, a
   * resume run that could not finish. These are surfaced rather than logged, because every one of
   * them changes what the application should do next.
   */
  onError(listener: (error: ImError) => void): () => void {
    this.errorListeners.add(listener);
    return () => this.errorListeners.delete(listener);
  }

  // ------------------------------------------------------------------- lifecycle

  /** Idempotent. Loads the cursor store on the first call, before the socket is opened. */
  async connect(): Promise<void> {
    await this.prepare();
    this.cursors.reopen();
    this.installSuspendHooks();
    await this.connection.connect();
  }

  /**
   * Closes the socket. **Does not unregister the push token** — a dead socket is precisely the
   * state offline push exists to serve. Use {@link logout} when the user is actually leaving.
   */
  disconnect(): void {
    this.removeSuspendHooks();
    this.dropRepairRetries();
    // Fire-and-forget, because `disconnect` is synchronous and always has been: a commit that is
    // still inside the debounce window must not die with the socket. Await `flushCursors()` first
    // if you need the write to have landed before you return.
    void this.cursors.flush();
    this.cursors.dispose();
    this.connection.close();
  }

  /**
   * The correct logout order: `push.unregister` on the live socket, **then** close it.
   *
   * After the socket closes the SDK has no authenticated channel and cannot remove the token at
   * all; the user then keeps getting notifications on a device they signed out of. If the
   * unregister fails — or the socket was already gone — only the tenant backend can clean it up,
   * with `DELETE /v1/users/{userId}/push-tokens/{deviceId}`.
   *
   * Cursors are flushed but not cleared: the cursor store and your message store have exactly one
   * lifetime, so clear both together or neither. Clearing messages while keeping cursors shows an
   * empty conversation that will never refill; the reverse costs a full re-download.
   */
  async logout(): Promise<void> {
    if (this.push.currentToken && this.connection.currentState === 'open') {
      try {
        await this.push.unregister();
      } catch (error) {
        this.raise(
          error instanceof ImError
            ? error
            : new ImError(ImErrorCode.InternalError, String(error), null, 'push.unregister'),
        );
      }
    }

    this.push.clearToken();
    await this.cursors.flush();
    this.disconnect();
  }

  // ---------------------------------------------------------------------- cursors

  /**
   * The application has durably stored everything up to `seq` in this conversation.
   *
   * Call it after your own write completes, not when the listener returns — a callback returning
   * means the message reached memory, which is exactly the state a crash loses. Monotonic: a lower
   * seq is ignored rather than an error, so re-deriving cursors from your own database on startup
   * is always safe.
   *
   * A commit never carries the stored cursor over a hole (CONTRACT §5.2(4)): one above what this
   * process received contiguously is held, and lands when the hole below it has been repaired. For a
   * conversation the SDK has no record of at all (no stored entry, nothing received — say, before the
   * first `connect()`), the commit establishes the position, and the next run repairs from above it.
   */
  commit(conversationId: string, seq: number): void {
    this.cursors.commit(conversationId, asLong(seq));
  }

  /**
   * Highest seq handed to this process. Memory only; resets on every connect to
   * `max(committedSeq, what this process received contiguously)` (CONTRACT §5.2(2)) — so a
   * reconnect does not hand over again what was already handed over, while a cold start replays
   * everything above `committedSeq`.
   */
  deliveredSeq(conversationId: string): number {
    return this.cursors.deliveredSeq(conversationId);
  }

  /** Highest seq the application has committed. This is what `convSeqs` reports. */
  committedSeq(conversationId: string): number {
    return this.cursors.committedSeq(conversationId);
  }

  /** What would be written to the store right now. A copy. */
  cursorSnapshot(): ImCursorSnapshot {
    return this.cursors.snapshot();
  }

  /**
   * How many conversations came back from the store.
   *
   * Zero after a clean load of an empty store is a fresh install; zero after a failed load is not,
   * and {@link cursorStoreFailed} is how to tell them apart. An application that persists messages
   * should check both on startup.
   */
  get restoredConversations(): number {
    return this.cursors.restoredConversations;
  }

  /** True when the store could not be read. The session then adopts nothing and persists nothing. */
  get cursorStoreFailed(): boolean {
    return this.cursors.loadFailed;
  }

  /**
   * True when the store held cursors belonging to a different `(host, appId, userId)` and the SDK
   * discarded them rather than replaying another account's position (CONTRACT §5.3).
   *
   * Worth surfacing: it means this account will re-download, and it means the store is shared
   * across logins when it should be keyed per account.
   */
  get cursorScopeRejected(): boolean {
    return this.cursors.foreignScopeRejected;
  }

  /** Writes pending commits now. The SDK does this before every `conn.sync` and on suspend. */
  flushCursors(): Promise<void> {
    return this.cursors.flush();
  }

  // ---------------------------------------------------------------- legacy aliases

  /**
   * @deprecated Use `im.msg.send(…)`. Kept because it is in every README and sample; removed in 2.0.
   */
  send(request: Parameters<MsgApi['send']>[0], options?: ImRequestOptions): Promise<SendMessageResult> {
    return this.msg.send(request, options);
  }

  /** @deprecated Use `im.msg.send({ …target, content: { text } })`. Removed in 2.0. */
  sendText(
    target: { receiverId?: string; groupId?: string; conversationId?: string },
    text: string,
  ): Promise<SendMessageResult> {
    return this.msg.send({ ...target, content: { text } });
  }

  /** @deprecated Use `im.msg.history(…)`. Removed in 2.0. */
  history(conversationId: string, beforeSeq?: number, limit = 20): Promise<PagedResult<ImMessage>> {
    return this.msg.history({ conversationId, beforeSeq, limit });
  }

  /** @deprecated Use `im.msg.recall(…)`. Removed in 2.0. */
  recall(conversationId: string, messageId: string, reason?: string): Promise<void> {
    return this.msg.recall({ conversationId, messageId, reason });
  }

  /** @deprecated Use `im.msg.react(…)`. Removed in 2.0. */
  react(conversationId: string, messageId: string, emoji: string, add = true): Promise<void> {
    return this.msg.react({ conversationId, messageId, emoji, add });
  }

  /** @deprecated Use `im.msg.typing(…)` — the endpoint is `msg.typing`. Removed in 2.0. */
  setTyping(conversationId: string, typing = true): Promise<void> {
    return this.msg.typing({ conversationId, typing });
  }

  /** @deprecated Use `im.conv.list(…)` — the endpoint is `conv.list`. Removed in 2.0. */
  conversations(updatedAfter = 0, cursor?: string, limit = 50): Promise<PagedResult<ConversationView>> {
    return this.conv.list({ updatedAfter, cursor, limit });
  }

  /** @deprecated Use `im.conv.read(…)` — the endpoint is `conv.read`. Removed in 2.0. */
  markRead(conversationId: string, readSeq: number): Promise<void> {
    return this.conv.read({ conversationId, readSeq });
  }

  /** @deprecated Use `im.conv.unreadTotal()` — the endpoint is `conv.unreadTotal`. Removed in 2.0. */
  totalUnread(): Promise<number> {
    return this.conv.unreadTotal();
  }

  /**
   * Escape hatch for any endpoint the typed surface does not cover yet — the difference between
   * "wait for the next SDK release" and "ship on Friday".
   *
   * It shares the typed methods' code path exactly, so timeouts, cancellation and error mapping
   * behave identically. It does **not** participate in cursor logic: `invoke('msg.sync', …)`
   * returns messages and moves nothing.
   *
   * ```ts
   * // an endpoint newer than this SDK, called by name:
   * const result = await im.invoke<{ ok: boolean }>('example.newThing', { id });
   * ```
   */
  invoke<T>(target: string, body?: unknown, options?: ImRequestOptions): Promise<T> {
    return this.connection.request<T>(target, body, options);
  }

  // --------------------------------------------------------------------- internals

  /**
   * Read the store — once, before the first socket is opened.
   *
   * There is no "tell the store its scope" step any more, and its absence is the point. The store
   * interface is exactly `load()` / `save()` (CONTRACT §5.3); the account identity travels inside
   * the snapshot, stamped by {@link ImCursors}, so the guarantee holds for a store that never
   * heard of scoping.
   */
  private prepare(): Promise<void> {
    this.prepared ??= this.cursors.load();
    return this.prepared;
  }

  private async onConnected(): Promise<void> {
    // Both, concurrently, and neither gates the other.
    //
    // Push registration runs unconditionally on *every* connect: the vendor may have replaced the
    // token while this process was frozen, and the server has no other way to learn that.
    // Re-registering an unchanged token costs no write server-side, so "every connect" is cheaper
    // than it looks (CONTRACT §6.2). But it must not run *before* the resume — a slow or
    // unanswered `push.register` would then delay gap repair by a whole request timeout, which
    // trades a notification problem for a missing-messages problem.
    this.log.info(`connected as ${this.options.userId} on ${this.options.deviceId}`);

    // Three, concurrently, and none gates the others. The log check is last in the list and least
    // urgent of the three: it must never delay gap repair, and its failure is logged rather than
    // raised — a device that cannot answer a log request is still a device that can chat.
    // 三件并发，互不阻塞：日志检查最不紧急，绝不能拖慢补洞，失败只记录不抛出——
    // 一台答不出日志请求的设备，仍然是一台能聊天的设备。
    await Promise.all([this.registerPushOnConnect(), this.resume(), this.deviceLogs.check()]);
  }

  private async registerPushOnConnect(): Promise<void> {
    if (await this.push.registerOnConnect()) return;
    if (this.pushWarned) return;

    this.pushWarned = true;
    this.log.warn('push token held but never registered; offline push will not reach this device');
    console.warn(
      '[im] a push token is held but has never registered successfully. Offline push will not ' +
        'reach this device, and a silently unregistered device looks exactly like a broken push ' +
        'provider. See sdk/CONTRACT.md §6.2.',
    );
  }

  private handleMessage(frame: ImFrame): void {
    const raw = frame.body?.data as ImMessage | undefined;
    if (!raw) return;

    const message = this.normalize(raw);

    // seq 0 means the message was never persisted — typing, presence, chat-room traffic. It
    // bypasses the cursor machinery entirely: it has no position, so it cannot be a duplicate, it
    // cannot reveal a gap, and letting one move a cursor would fabricate a gap for the next real
    // message. It skips the per-conversation chain too, so it is handed over the moment it arrives
    // and never waits behind a repair (room.test.ts pins both halves).
    // seq 为 0 的消息（输入状态、在线状态、聊天室）不进游标、不进补洞，也不排进会话队列——它没有位置可言。
    if (message.seq === 0) {
      this.emit(message);
      return;
    }

    void this.enqueue(message.conversationId, () => this.deliverLive(message));
  }

  /** The live path. Shares its repair with the resume path — see {@link repairRange}. */
  private async deliverLive(message: ImMessage): Promise<void> {
    if (await this.advanceTo(message.conversationId, message.seq)) {
      this.emit(message);
    }
  }

  /**
   * Brings a conversation up to a seq learned live — a pushed message, or the acknowledgement of
   * this device's own send — and says whether that seq is new. One implementation for both, so the
   * two cannot drift (CONTRACT §5.5, §5.7):
   *
   * - **First sight** (no snapshot entry, nothing received by this process): adopt at `seq − 1` and
   *   flush that write **before** anything is handed over (rule B). Without the entry the next cold
   *   start adopts a newer `maxSeq` and drops whatever landed while the process was away. Not done
   *   while the store is unusable (§5.8) — then the seq simply starts the mark.
   * - **Known, and above `deliveredSeq + 1`**: repair the hole first, deliver it, then advance. That
   *   holds for an own-send acknowledgement as much as for a pushed message: advancing first would
   *   make the next live message look contiguous, and nothing on this connection would ask for the
   *   hole. "Known" is not "`deliveredSeq > 0`" — a conversation adopted at 0 whose first live seq is
   *   3 owes 1 and 2.
   *
   * 实时首见：先按 seq−1 采纳并刷盘，再交出；已知会话跳号（推送的消息或自己发送的回执都一样）：先补下面的洞，再推进。
   */
  private async advanceTo(conversationId: string, seq: number): Promise<boolean> {
    if (!this.cursors.knows(conversationId) && !this.cursors.loadFailed) {
      await this.cursors.adopt(conversationId, seq - 1);
    }

    const delivered = this.cursors.deliveredSeq(conversationId);

    if (seq <= delivered) {
      // Already seen. Reconnect replay makes this routine and it must be silent.
      return false;
    }

    if (this.cursors.knows(conversationId) && seq > delivered + 1) {
      // Whatever the outcome, this message is handed over: a failed repair is retried on this
      // connection (§5.10) and the mark — not `deliveredSeq` — keeps the hole owed (§5.2(2)).
      await this.repair(conversationId, delivered + 1, seq - 1);

      // The repair may have skipped past this message (an oversized gap moves the cursor to the far
      // end), in which case it is now a duplicate.
      if (seq <= this.cursors.deliveredSeq(conversationId)) return false;
    }

    this.cursors.markDelivered(conversationId, seq);
    return true;
  }

  /**
   * Pulls `[fromSeq, toSeq]` and delivers it through the normal path, so gap detection, dedupe and
   * commit all behave identically to a live message.
   *
   * **One implementation, two callers** — the live path and the resume run. They were separate
   * before, which is how the live path came to accept an oversized jump silently while the resume
   * path did not: a hole nobody is told about is the same defect as a hole nobody repairs.
   *
   * Says what it came to ({@link RepairOutcome}) rather than swallowing a failure: the resume run
   * needs it to decide whether `conversationCursor` may move (§5.6 steps 8–9), and the caller
   * ({@link repair}) to decide whether to retry on this connection (§5.10).
   */
  private async repairRange(conversationId: string, fromSeq: number, toSeq: number): Promise<RepairOutcome> {
    const span = toSeq - fromSeq + 1;
    if (span <= 0) return 'settled';

    if (span > this.maxAutoRepair) {
      this.skipAndReload(conversationId, toSeq);
      return 'settled';
    }

    let cursor = fromSeq;

    for (let iteration = 0; cursor <= toSeq; iteration++) {
      if (iteration >= MAX_REPAIR_ITERATIONS) {
        // A server that never says `hasMore: false` must not spin a client forever. Falling through
        // to the oversized behaviour keeps the cursor honest and tells the application to reload.
        this.skipAndReload(conversationId, toSeq);
        return 'settled';
      }

      // The server clamps to 500 whatever we ask, so asking for more is asking for silence.
      const limit = Math.min(toSeq - cursor + 1, SERVER_SYNC_CEILING);
      let page: SyncMessagesResult;
      try {
        page = await this.msg.sync({
          conversationId,
          fromSeq: cursor,
          toSeq,
          limit,
          ascending: true,
        });
      } catch (error) {
        // Leave the gap rather than stalling the conversation — but say what kind of failure it was.
        // Pages already handed over stay handed over; the mark kept them contiguous or did not move.
        return this.classifyRepairFailure(conversationId, cursor, toSeq, error);
      }

      let highest = 0;
      for (const candidate of page.messages ?? []) {
        const repaired = this.normalize(candidate);
        if (repaired.seq > highest) highest = repaired.seq;
        // The duplicate test is the contiguous received mark, never `deliveredSeq`, for every
        // conversation — committed or not (CONTRACT §5.2(2), rule A). The live path can push
        // `deliveredSeq` past a hole whose own repair failed (12 handed over, 4..11 never fetched);
        // judging this window against it would drop 4..11 as "already seen", and the window mark
        // below would then step over them for good. Against the mark, everything above it is handed
        // over — the hole once, the seqs above the hole a second time (at-least-once) — so nothing
        // returned here is ever withheld outside the contiguous range, which is what makes stepping
        // over the window safe. With no record at all, nothing returned is a duplicate.
        // 判重一律按「连续已收到」（mark），而不是 deliveredSeq：后者可能已越过一个补洞失败的洞。
        const mark = this.cursors.markOf(conversationId);
        const fresh = mark === undefined || repaired.seq > mark;
        if (fresh) {
          this.cursors.markDelivered(conversationId, repaired.seq);
          this.emit(repaired);
        }
      }

      // `hasMore` is computed on the raw window before per-user hidden messages are filtered out,
      // so `messages` can be shorter than `limit` — even empty — while the range is not finished.
      // Loop on `hasMore`, never on `messages.length` (CONTRACT §5.9).
      if (!page.hasMore) {
        // The server answered the whole window: seqs in it that did not come back are hidden from
        // this user, not missing, so the contiguous received mark may step over them.
        this.cursors.markRangeReceived(conversationId, cursor, toSeq);
        return 'settled';
      }

      if (highest === 0) {
        // Every row of the page was hidden from this user, and there is more. The server sets
        // `hasMore` only when the raw window held `limit` rows (`Count >= limit`), ascending from
        // `cursor` with unique seqs — so every seq in `[cursor, cursor + limit - 1]` that exists was
        // in it and is hidden: nothing there is owed, and the next page starts right after it
        // (CONTRACT §5.9). Jumping to `page.maxSeq + 1` instead, as this did until 2026-12-20, ended
        // the loop and skipped the rest of the range for good (reachable with maxAutoRepairSeq > 500).
        // 整页隐藏且 hasMore：[cursor, cursor+limit−1] 里存在的都在原始窗口里、都被隐藏，从 cursor+limit 续翻。
        this.cursors.markRangeReceived(conversationId, cursor, cursor + limit - 1);
        cursor += limit;
        continue;
      }

      if (highest < cursor) {
        // No forward progress: `hasMore` is true but the page told us nothing new. Same treatment
        // as the iteration cap.
        this.skipAndReload(conversationId, toSeq);
        return 'settled';
      }

      this.cursors.markRangeReceived(conversationId, cursor, highest);
      cursor = highest + 1;
    }

    // `hasMore` on a page that already reached `toSeq`: the window has been read to its end.
    return 'settled';
  }

  /**
   * The three-way split of a failed `msg.sync` (CONTRACT §5.6 step 9, §5.10, §7.3–7.4).
   *
   * - {@link REPAIR_HELD_CODES} (`1100`–`1102`, `1201`, `2101`, `2102`) → `held`: not settled, not
   *   retried here. Checked first: `1201`, `2101` and `2102` are terminal for a business call, but the
   *   application comes back and the messages are still on the server.
   * - `isRetryable`, or no error code at all (the socket write threw) → `retry`.
   * - anything else is terminal → exactly the oversized treatment: both cursors and the mark to
   *   `toSeq`, commit, `conversationNeedsReload` → `settled`. Otherwise one conversation the user was
   *   removed from would hold `conversationCursor` back for ever.
   *
   * held 码（1100–1102、1201、2101、2102）：不 settle、不在本连接重试；可重试或无错误码（传输失败）：重试；其余终局码：按超限处理并 settle。
   */
  private classifyRepairFailure(
    conversationId: string,
    fromSeq: number,
    toSeq: number,
    error: unknown,
  ): RepairOutcome {
    const code = error instanceof ImError ? error.code : null;
    const range = `${conversationId} [${fromSeq}, ${toSeq}]`;

    this.lastRepairError.set(conversationId, error);

    if (code !== null && REPAIR_HELD_CODES.has(code)) {
      this.log.warn(`repair ${range} refused with ${code}; left for the next conn.sync run`);
      return 'held';
    }

    if (code === null || isRetryableCode(code)) {
      this.log.warn(`repair ${range} failed${code === null ? '' : ` with ${code}`}; retrying on this connection`);
      return 'retry';
    }

    this.log.warn(`repair ${range} refused with terminal ${code}; skipped as oversized`);
    this.skipAndReload(conversationId, toSeq);
    return 'settled';
  }

  /**
   * {@link repairRange}, plus the same-connection retry when it failed retryably (CONTRACT §5.10).
   * Every repair goes through here — live gap, own-send acknowledgement, resume run — so the three
   * cannot differ in what happens after a failure. Called from inside the conversation's queue.
   */
  private async repair(conversationId: string, fromSeq: number, toSeq: number): Promise<RepairOutcome> {
    const epoch = this.connectionEpoch;
    const outcome = await this.repairRange(conversationId, fromSeq, toSeq);
    if (outcome === 'retry') this.scheduleRepairRetry(conversationId, toSeq, epoch);
    return outcome;
  }

  /**
   * Arms (or widens) the conversation's retry. One entry per conversation: a second failure while
   * one is pending only raises its `toSeq`, so two failed repairs cost one retry request, and the
   * schedule is not pushed back by the second failure.
   */
  private scheduleRepairRetry(conversationId: string, toSeq: number, epoch: number): void {
    // A repair that failed because its socket went away belongs to that socket. The next run takes
    // over; a retry armed now would fire on a connection that never saw the failure.
    if (epoch !== this.connectionEpoch || this.connection.currentState !== 'open') return;

    const existing = this.repairRetries.get(conversationId);
    if (existing && existing.epoch === epoch) {
      existing.toSeq = Math.max(existing.toSeq, toSeq);
      return;
    }
    if (existing?.handle != null) this.timers.clearTimeout(existing.handle);

    const entry: RepairRetry = {
      attempt: 1,
      toSeq,
      epoch,
      handle: null,
      lastError: this.lastRepairError.get(conversationId),
      reportedCeiling: false,
    };
    this.repairRetries.set(conversationId, entry);
    this.armRepairRetry(conversationId, entry);
  }

  private armRepairRetry(conversationId: string, entry: RepairRetry): void {
    // No cap on attempts (§5.10): the retry ends when it settles or the socket goes. But once the
    // backoff reaches its 30 s ceiling the integrator hears about it — once per entry, not every
    // 30 s — because "this conversation cannot be repaired" is otherwise invisible to it.
    // 不设次数上限；退避到达 30 秒上限时经 onError 报一次（每个会话每轮重试一次）。
    if (!entry.reportedCeiling && repairRetryBase(entry.attempt) >= REPAIR_RETRY_MAX_MS) {
      entry.reportedCeiling = true;
      const cause = entry.lastError;
      const code = cause instanceof ImError ? cause.code : ImErrorCode.InternalError;
      const detail = cause instanceof Error ? cause.message : String(cause);
      this.raise(
        new ImError(
          code,
          `gap repair of ${conversationId} up to seq ${entry.toSeq} still failing after ${entry.attempt} ` +
            `attempts (${detail}); retrying every ${REPAIR_RETRY_MAX_MS / 1000} s on this connection`,
          null,
          'msg.sync',
        ),
      );
    }
    const delay = repairRetryDelay(entry.attempt, this.options.random ?? Math.random);
    entry.handle = this.timers.setTimeout(() => {
      entry.handle = null;
      void this.enqueue(conversationId, () => this.runRepairRetry(conversationId, entry));
    }, delay);
  }

  /**
   * The retry itself, on the conversation's queue (so never concurrently with another repair of it).
   * The range is taken **now**: `[mark + 1, max(deliveredSeq, toSeq)]` — a live message that moved
   * `deliveredSeq` meanwhile widens it, and the `toSeq` term reaches a hole a resume run failed on,
   * which lies entirely above the just-reset `deliveredSeq`.
   */
  private async runRepairRetry(conversationId: string, entry: RepairRetry): Promise<void> {
    if (!this.isLiveRetry(conversationId, entry)) return;

    const mark = this.cursors.markOf(conversationId);
    if (mark === undefined) {
      this.repairRetries.delete(conversationId);
      return;
    }

    const fromSeq = mark + 1;
    const toSeq = Math.max(this.cursors.deliveredSeq(conversationId), entry.toSeq);
    // Empty: something else (a live repair, a wider window) closed the hole meanwhile.
    const outcome = toSeq < fromSeq ? 'settled' : await this.repairRange(conversationId, fromSeq, toSeq);

    // Dropped while the request was out (socket closed, logout): the next run owns it now.
    if (!this.isLiveRetry(conversationId, entry)) return;

    if (outcome === 'retry' && this.connection.currentState === 'open') {
      entry.lastError = this.lastRepairError.get(conversationId);
      entry.attempt++;
      this.armRepairRetry(conversationId, entry);
      return;
    }

    // Settled, or held for re-authentication / re-enabling: either way not retried on this socket.
    this.repairRetries.delete(conversationId);
    this.lastRepairError.delete(conversationId);
  }

  private isLiveRetry(conversationId: string, entry: RepairRetry): boolean {
    return (
      this.repairRetries.get(conversationId) === entry &&
      entry.epoch === this.connectionEpoch &&
      this.connection.currentState === 'open'
    );
  }

  /** Cancels every pending retry and its timer. On leaving `open`, on `disconnect` and `logout`. */
  private dropRepairRetries(): void {
    for (const entry of this.repairRetries.values()) {
      if (entry.handle !== null) this.timers.clearTimeout(entry.handle);
      entry.handle = null;
    }
    this.repairRetries.clear();
    this.lastRepairError.clear();
  }

  /**
   * Too far behind to backfill. Move both cursors to the far end, commit, and say so.
   *
   * Both halves are mandatory; see {@link ConversationReloadListener}.
   */
  private skipAndReload(conversationId: string, toSeq: number): void {
    this.cursors.skipTo(conversationId, toSeq);

    for (const listener of this.reloadListeners) {
      try {
        listener(conversationId);
      } catch {
        /* a throwing listener must not stop the others */
      }
    }
  }

  /**
   * Runs after every connect and reconnect: asks the server what changed while we were away and
   * repairs each conversation whose seq has moved past ours.
   *
   * Three things here are easy to get wrong and each is its own silent loss:
   *
   * - **The reset.** `deliveredSeq := max(committedSeq, mark)` first, for every conversation, or
   *   the repair we are about to ask for is dropped as duplicate by the very cursor that was too far
   *   ahead — and not back to `committedSeq`, or what was handed over is handed over again.
   * - **Paging.** `conn.sync` returns at most 200 conversations per page. Stopping after one page
   *   means a user with more than 200 gets gaps reported only for the first of them.
   * - **When `conversationCursor` moves.** The list is sorted by `updatedAt` **descending**, so
   *   page 1 holds the newest timestamp. Taking the maximum from page 1 and stopping pushes the
   *   cursor past every conversation on pages 2…N, and the server filters `UpdatedAt >
   *   updatedAfter` — it will never return them again. So it moves only when a run completes.
   *   Re-reading a page is free; skipping one is permanent.
   */
  private async resume(): Promise<void> {
    // A failed store load is not a fresh install. Adopting here would destroy history sitting
    // intact in the application's own database, so the session does nothing to any cursor and the
    // application decides how to recover (CONTRACT §5.8).
    if (this.cursors.loadFailed) return;

    const generation = ++this.resumeGeneration;

    this.cursors.resetDeliveredToBaseline();
    // The flush before `conn.sync` is one of the three points a debounced write may not be late for.
    await this.cursors.flush();

    let cursor: string | null | undefined;
    let maxUpdatedAt = 0;
    let completed = false;
    // Rule C (§5.6 steps 8–9): one repair of this run that did not settle keeps `conversationCursor`
    // where it was, so the next run lists that conversation again even if it has gone quiet.
    let everyRepairSettled = true;

    try {
      for (let page = 0; page < MAX_SYNC_PAGES; page++) {
        const snapshot = this.cursors.snapshot();
        const result = await this.conn.sync({
          convSeqs: snapshot.convSeqs,
          conversationCursor: snapshot.conversationCursor,
          cursor,
          limit: this.syncPageLimit,
        });

        // A reconnect that started a newer run while this one was in flight wins; this one must not
        // report a `conversationCursor` derived from a page the newer run has already passed.
        if (generation !== this.resumeGeneration) return;

        const maxSeqs = new Map<string, number>();
        const adoptions: Promise<void>[] = [];
        const repairs = new Map<string, number>();

        for (const conversation of result.conversations ?? []) {
          const conversationId = conversation.conversationId;
          const maxSeq = asLong(conversation.maxSeq);
          maxSeqs.set(conversationId, maxSeq);
          maxUpdatedAt = Math.max(maxUpdatedAt, asLong(conversation.updatedAt));

          // First sight: adopt rather than replaying a whole history into a UI that has never
          // shown it. Adoption is a commit, and its write is flushed before the next page is
          // requested — a lost adoption write recreates the original bug on the next cold start.
          if (!this.cursors.knows(conversationId)) {
            adoptions.push(this.cursors.adopt(conversationId, maxSeq));
          } else {
            // Known: the range is ours to compute, from the baseline (CONTRACT §5.6 step 3, rule A).
            // `ConnController.Sync` diffs against `convSeqs` — `committedSeq` — and only for a
            // position above zero, so its `gapsFrom` is absent for a never-committed conversation
            // ("neither adopted nor repaired") and too low for one this process has received past
            // its commit (a replay of what was already handed over). Recorded even when it is
            // empty, so that a `gapsFrom` entry below the baseline cannot win in step 4.
            // 已知会话一律自算起点 baseline+1；空区间也记下，免得服务端那个更低的 gapsFrom 顶上来。
            repairs.set(conversationId, this.cursors.baselineSeq(conversationId) + 1);
          }
        }

        await Promise.all(adoptions);

        // Step 4: merge with the server's `gapsFrom`; for the same conversation the self-computed
        // `fromSeq` wins. What is left is a conversation this page listed in `gapsFrom` but that we
        // neither knew nor adopted here — not expected, and harmless to honour.
        for (const [conversationId, from] of Object.entries(result.gapsFrom ?? {})) {
          if (!repairs.has(conversationId)) repairs.set(conversationId, asLong(from));
        }

        for (const [conversationId, from] of repairs) {
          const toSeq = maxSeqs.get(conversationId) ?? 0;
          if (toSeq - from + 1 <= 0) continue; // step 4: nothing owed
          // Not settled unless the repair says so — a step that threw inside the queue counts as failed.
          let outcome = 'retry' as RepairOutcome;
          await this.enqueue(conversationId, async () => {
            outcome = await this.repair(conversationId, from, toSeq);
          });
          if (outcome !== 'settled') everyRepairSettled = false;
        }

        if (!result.hasMore) {
          completed = true;
          break;
        }

        if (!result.nextCursor) {
          // `hasMore` with nothing to page on. Treat the run as interrupted rather than complete:
          // advancing the cursor here would skip whatever is on the pages we cannot ask for.
          this.raise(
            new ImError(
              ImErrorCode.InternalError,
              'conn.sync reported hasMore with no nextCursor; leaving conversationCursor untouched',
              null,
              'conn.sync',
            ),
          );
          break;
        }

        cursor = result.nextCursor;
      }
    } catch (error) {
      // Resume is best-effort on the wire, but never on the cursor: an interrupted run leaves
      // `conversationCursor` exactly where it was, so the next attempt re-reads the same pages.
      //
      // A run cut short by the socket going away is not worth reporting — it is the ordinary shape
      // of a reconnect and of a clean shutdown, and the run that follows the reconnect repeats it.
      // A failure while the socket is still up is a real answer from the server and is surfaced.
      if (this.connection.currentState === 'open') {
        this.raise(
          error instanceof ImError
            ? error
            : new ImError(ImErrorCode.InternalError, String(error), null, 'conn.sync'),
        );
      }
    }

    // A same-connection retry that later succeeds does not move it either: the run is over, and the
    // next one re-reads the same pages for free (K10).
    if (completed && everyRepairSettled && generation === this.resumeGeneration) {
      this.cursors.completeRun(maxUpdatedAt);
    }
  }

  /**
   * Serialises everything that touches one conversation's cursors.
   *
   * Different conversations run in parallel; the same one never does. That is what keeps seq order
   * true across a repair and stops two repairs for one conversation racing each other.
   */
  private enqueue(conversationId: string, work: () => Promise<void>): Promise<void> {
    const previous = this.chains.get(conversationId) ?? Promise.resolve();
    const next = previous.then(work, work).catch(() => {
      /* a failed step must not poison the chain for every later message */
    });

    this.chains.set(conversationId, next);
    void next.then(() => {
      if (this.chains.get(conversationId) === next) this.chains.delete(conversationId);
    });

    return next;
  }

  /**
   * Our own send advances `deliveredSeq` so the server's echo of it is recognised as a duplicate.
   * It does **not** commit: the application has not stored it yet, and only the application knows
   * when it has.
   *
   * It goes through the conversation's queue and {@link advanceTo}, exactly like a pushed message
   * (CONTRACT §5.5): an acknowledgement above `deliveredSeq + 1` means other people's messages
   * landed below ours, and they are repaired and handed over **before** the cursor moves. Advancing
   * first, as this did until 2026-12-20, made the next live message look contiguous and left the
   * hole for a reconnect that might be hours away. First sight is adopted at `seq − 1` here too.
   *
   * `send()` does not wait for this (as in Kotlin): the server has accepted the message, and making
   * the caller's send wait behind a repair of the conversation would turn a hole into a slow send. A
   * `commit` of the sent seq that arrives first is held until the mark reaches it (§5.2(4)).
   */
  private rememberOwnSend(result: SendMessageResult): void {
    if (result.seq > 0 && result.conversationId) {
      const { conversationId, seq } = result;
      void this.enqueue(conversationId, async () => {
        await this.advanceTo(conversationId, seq);
      });
    }
  }

  /**
   * Repairs the numbers the JSON policy allows to arrive as strings.
   *
   * `NumberHandling.AllowReadingFromString` is set server-side and `JSON.parse` has no schema, so
   * `seq` can legitimately be `"1234"`. Comparisons coerce and hide it; `seq + 1` does not, and
   * produces a repair request for a range that does not exist. Fixed once, here, on the way in.
   */
  private normalize(message: ImMessage): ImMessage {
    message.seq = asLong(message.seq);
    message.messageId = asId(message.messageId);
    message.sendTime = asLong(message.sendTime);
    message.createTime = asLong(message.createTime);
    return message;
  }

  private emit(message: ImMessage): void {
    for (const listener of this.messageListeners) {
      try {
        listener(message);
      } catch {
        // A throwing listener must not stop the others, stop the pump, or lose a cursor. One
        // application bug in one handler cannot be allowed to stop delivery for every conversation.
      }
    }
  }

  private raise(error: ImError): void {
    // Logged whether or not anybody is listening. An application with no error listener is exactly
    // the one whose problems get reported as "it just does not work", and this is the only record
    // that will exist when somebody finally asks.
    // 无论有没有人监听都记下来：没有装错误监听器的应用，正是那种把问题报成「它就是不好使」的应用，
    // 而当终于有人来问的时候，这是唯一存在的记录。
    this.log.error(`${error.target ?? 'sdk'}: ${error.message}`);

    if (this.errorListeners.size === 0) {
      console.warn(`[im] ${error.target ?? 'sdk'}: ${error.message}`);
      return;
    }

    for (const listener of this.errorListeners) {
      try {
        listener(error);
      } catch {
        /* ignore */
      }
    }
  }

  /**
   * Flush on the platform's background signal.
   *
   * A phone backgrounding an app is the most likely moment for the process to be killed without
   * warning, and it is exactly when a debounced commit is still in the air. `visibilitychange` and
   * `pagehide` are the two the browser actually delivers before a tab is discarded.
   */
  private installSuspendHooks(): void {
    if (this.suspendHooked || typeof document === 'undefined' || typeof document.addEventListener !== 'function') {
      return;
    }

    this.suspendHooked = true;
    document.addEventListener('visibilitychange', this.onSuspend);
    globalThis.addEventListener?.('pagehide', this.onSuspend);
  }

  private removeSuspendHooks(): void {
    if (!this.suspendHooked) return;

    this.suspendHooked = false;
    document.removeEventListener('visibilitychange', this.onSuspend);
    globalThis.removeEventListener?.('pagehide', this.onSuspend);
  }

  private readonly onSuspend = (): void => {
    if (typeof document !== 'undefined' && document.visibilityState === 'visible') return;
    void this.cursors.flush();
  };

  private newClientMsgId(): string {
    const random = Math.random().toString(36).slice(2, 10);
    return `${Date.now().toString(36)}-${random}`;
  }
}
